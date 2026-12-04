# QE Guide: Testing Openstack Changes with s2i-openstack-containers

## Introduction

As Openstack QE Engineer, one of the most frequent tasks is validating fixes that
developers submit before they reach a release, or reproducing bugs that
only appear with a specific version of a dependency. The
`s2i-openstack-containers` project lets us build images of any OpenStack
service with arbitrary changes in minutes, without touching the lab
deployment.

This guide covers the five typical scenarios, from simplest to most
complex.

---

## 1. Changes in the base image (affect all projects)

**When**: a change in the `openstack-base` image that you want to test
before it lands upstream. Real example: adding glibc tuning environment
variables (`MALLOC_ARENA_MAX`, etc.).

The base image lives in `containers/base/Containerfile`. Changes are
made there directly:

```bash
cd ~/software/s2i-openstack-containers

# Edit containers/base/Containerfile (e.g., add an ENV)
vi containers/base/Containerfile

# Build the base with your own tag
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=my-test \
./build.sh build base

# Afterward, any service image built with
# BASE_IMAGE=quay.io/<your-quay-namespace>/openstack-base:my-test
# will inherit the change automatically
```

**Note**: the default base image is pulled from
`quay.io/openstack-s2i-containers/openstack-base:master-latest`. If you
build your own base, you must pass
`BASE_IMAGE=quay.io/<your-quay-namespace>/openstack-base:my-test` explicitly in
service builds.

---

## 2. Manual changes in a specific service image

**When**: you want to add or remove something from the watcher image
without touching the source code. Real example: installing debug tools
(gdb, valgrind, memray) or environment variables.

Services declare their dependencies in two files inside their image
directory:

- `containers/watcher/watcher-base/bindeps.txt` — RPM packages
  (installed via microdnf)
- `containers/watcher/watcher-base/pythondeps.txt` — pip packages

```bash
cd ~/software/s2i-openstack-containers

# Add debug tools
cat >> containers/watcher/watcher-base/bindeps.txt << 'EOF'
gdb
valgrind
EOF

cat >> containers/watcher/watcher-base/pythondeps.txt << 'EOF'
memray
py-spy
EOF

# Update the lockfiles for the modified service
tox -eupdate-lockfiles -- watcher

# Build with an identifiable tag
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=debug-tools \
./build.sh build watcher/watcher-base
```

The Containerfile for each service
(`containers/watcher/watcher-base/Containerfile`) can also be edited
directly for more specific changes (ENTRYPOINT, ENV variables,
additional layers).

---

## 3. Manual changes in watcher source code

**When**: you want to test your own fix or a local patch in watcher
before submitting it to Gerrit.

The `containers/watcher/src/watcher/` directory is where the watcher
source code lives during the build. However, `build.sh` removes the
auto-cloned checkout at the end of each build, so you need to do the
initial clone manually before you can edit it:

```bash
# Clone the watcher repo manually (only needed the first time)
cd ~/software/s2i-openstack-containers/containers/watcher/src/
git clone https://opendev.org/openstack/watcher
cd watcher
git checkout stable/2026.2

# Apply the change (edit files, cherry-pick, etc.)
vi watcher/decision_engine/strategy/strategies/workload_balance.py

# Go back to the s2i repo root and build
cd ~/software/s2i-openstack-containers
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=my-fix \
./build.sh build watcher/watcher-base

# Verify the change is inside the image
podman run --rm quay.io/<your-quay-namespace>/openstack-watcher-base:my-fix \
    grep -c "my_change" /usr/lib/python3.12/site-packages/watcher/...
```

**Important**: `build.sh` removes the checkout after the build when it
was auto-cloned. A checkout that you cloned manually is reused as-is
(not reset). If you want to start from scratch, delete
`containers/watcher/src/watcher/` before building.

---

## 4. Testing a review from another developer

**When**: a review arrives in Gerrit and you want to validate it in
the lab before giving your +1/+2.

> **Note**: the general workflow for building images from OpenDev
> changes is also documented in
> [testing-opendev-patches.md](testing-opendev-patches.md), which
> covers additional details such as pin resolution, image-mappings,
> and speculative CI. This section provides a QE-focused quick path;
> refer to that guide for the full picture.

```bash
cd ~/software/s2i-openstack-containers/containers/watcher/src/watcher

# Fetch the review from Gerrit
git fetch https://review.opendev.org/openstack/watcher \
    refs/changes/19/1017219/1

# Apply it on top of the checkout (cherry-pick or direct checkout)
git cherry-pick -x FETCH_HEAD

# Build the image with the patch applied
cd ~/software/s2i-openstack-containers
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=1017219 \
./build.sh build watcher/watcher-base

# Verify the patch is inside
podman run --rm quay.io/<your-quay-namespace>/openstack-watcher-base:1017219 \
    grep -c "with self.connection" \
    /usr/lib/python3.12/site-packages/watcher/common/nova_helper.py
```

**Tip**: tag the image with the review number so you can relate it
later. If the review has multiple patchsets, repeat the process with
`refs/changes/XX/YYYYY/N` for the patchset you want.

---

## 5. Changes in pip dependencies (openstacksdk and others)

This is the most powerful scenario and the one we use most in Watcher
QE. It allows testing changes in **any Python dependency** — not just
version changes, but patches in the dependency's source code.

### 5a. Changing the version of a dependency

To use a specific version (e.g., openstacksdk 4.25.0 which includes the
`lru_cache` fix):

```bash
# 1. Add the pinned version to the service's pythondeps.txt
echo "openstacksdk===4.25.0" >> \
    containers/watcher/watcher-base/pythondeps.txt

# 2. Update the lockfiles (checks for additional dependencies
#    or incompatibilities with other packages)
tox -eupdate-lockfiles -- watcher

# 3. Build
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=sdk-4.25 \
./build.sh build watcher/watcher-base
```

Using `pythondeps.txt` + `update-lockfiles` instead of editing
`requirements.lock` directly is the recommended approach: the
lockfile update validates that the version change doesn't introduce
conflicting dependencies or break other packages in the tree.

### 5b. Patching a dependency's source code (overrides)

**When**: the fix is not yet in a release (it's in review, or it's
your own local patch). The **overrides** mechanism lets you inject the
patched source code of any pip package.

The directory `containers/watcher/src/overrides/` is special: anything
you put there gets built as a wheel and installed **on top of** the
version pinned by the constraints. The steps:

```bash
# 1. Clone the dependency you want to patch
cd ~/software/s2i-openstack-containers/containers/watcher/src/overrides/
git clone https://review.opendev.org/openstack/openstacksdk
cd openstacksdk

# 2. Apply the patch you want to test
#    (cherry-pick from a review, or direct editing)
git fetch https://review.opendev.org/openstack/openstacksdk \
    refs/changes/93/1015593/current
git cherry-pick FETCH_HEAD

# 3. Build the image — the override is injected automatically
cd ~/software/s2i-openstack-containers
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=sdk-fixes \
./build.sh build watcher/watcher-base

# 4. Verify the patch is inside
podman run --rm quay.io/<your-quay-namespace>/openstack-watcher-base:sdk-fixes \
    grep -c "@classmethod" \
    /usr/lib/python3.12/site-packages/openstack/proxy.py
```

**How it works internally**: the watcher Containerfile looks for
sources in `/src/*/` and `/src/overrides/*/`. For each package in
`overrides/`, it removes its entry from the build constraints (so it
doesn't conflict), builds a wheel from the checkout, and installs it
by direct path — bypassing normal version resolution.

**Limitation**: overrides only work for packages installed via pip.
They cannot be used to change system libraries (RPMs).

### 5c. Multiple simultaneous overrides

You can have multiple packages in `overrides/` at once:

```
containers/watcher/src/overrides/
├── openstacksdk/     ← lru_cache patch
├── python-watcher/   ← hypothetical patch for another lib
└── futurist/         ← hypothetical patch for futurist
```

---

## 6. Building and pushing images to quay

### Building

The `build.sh` script at the repo root orchestrates everything:

```bash
# Environment variables that control the build:
STREAM=master                    # constraints branch to use
BASE_IMAGE=...                   # FROM image (default: upstream)
REGISTRY=quay.io                 # destination registry
NAMESPACE=<your-quay-namespace>                # your quay namespace
TAG=my-tag                       # image tag

# Syntax:
./build.sh build <project>[/<image>]

# Examples:
./build.sh build base                          # just the base
./build.sh build watcher/watcher-base          # just watcher
./build.sh build ceilometer/ceilometer-central # just ceilometer central
./build.sh build watcher                       # all watcher images
./build.sh build ceilometer                    # all ceilometer images
```

To see which images can be built:

```bash
./build.sh list
```

### Pushing to quay

```bash
# Same command, but "push" instead of "build"
./build.sh push watcher/watcher-base
```

This pushes the local image to the registry. You need to be logged in
to quay (`podman login quay.io`).

**Note**: if the quay repository doesn't exist, the push creates it
automatically. If you get authentication errors with non-existent
repositories, create them first from the quay web UI (New Repository).

### Complete example: build and push a test image

```bash
cd ~/software/s2i-openstack-containers

# Build
STREAM=master \
BASE_IMAGE=quay.io/openstack-s2i-containers/openstack-base:master-latest \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=test-1234 \
./build.sh build watcher/watcher-base

# Push
STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=test-1234 \
./build.sh push watcher/watcher-base
```

---

## 7. Deploying in RHOSO 19

Once the image is in quay, deploy it by patching the `OpenStackVersion`
CR of the cluster:

```bash
export KUBECONFIG=<path-to-your-lab-kubeconfig>

# Point watcher services to the new image
oc patch openstackversion openstack-controlplane -n openstack \
    --type merge \
    -p '{
        "spec": {
            "customContainerImages": {
                "watcherAPIImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:test-1234",
                "watcherApplierImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:test-1234",
                "watcherDecisionEngineImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:test-1234"
            }
        }
    }'
```

The operator handles the rollout automatically:
1. Runs `watcher-db-sync` with the new image (validation)
2. Updates the StatefulSets for the three services
3. Pods are recreated with the new image

```bash
# Verify the rollout
oc get pods -n openstack | grep watcher
oc get statefulsets -n openstack | grep watcher

# Verify the image inside the pod
oc exec -n openstack watcher-decision-engine-0 \
    -c watcher-decision-engine \
    -- cat /proc/1/cmdline
```

### Deploying a single service

If you only want to change the decision engine's image (e.g., for a
memory experiment):

```bash
oc patch openstackversion openstack-controlplane -n openstack \
    --type merge \
    -p '{
        "spec": {
            "customContainerImages": {
                "watcherDecisionEngineImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:my-tag"
            }
        }
    }'
```

### Reverting to the default image

To undo the patch and go back to upstream images:

```bash
oc patch openstackversion openstack-controlplane -n openstack \
    --type json \
    -p '[{"op":"remove","path":"/spec/customContainerImages/watcherAPIImage"},
         {"op":"remove","path":"/spec/customContainerImages/watcherApplierImage"},
         {"op":"remove","path":"/spec/customContainerImages/watcherDecisionEngineImage"}]'
```

---

## Tips and tricks

- **Descriptive tags**: use tags that identify the content
  (`sdk-4.25`, `1017219`, `malloc-vars`, `debug-tools`) — in a few
  weeks you won't remember what `test-3` contained.

- **Quick verification**: always verify your change is inside the
  image before deploying it. A `podman run --rm <image> <command>` is
  faster than deploying and discovering the cherry-pick didn't apply.

- **Debug image as ephemeral container**: if you have an image with
  debug tools (gdb, memray, py-spy), you can attach it to a running
  pod without redeploying:
  ```bash
  oc patch pod watcher-decision-engine-0 -n openstack \
      --subresource=ephemeralcontainers \
      --type json \
      -p '[{"op":"add","path":"/spec/ephemeralContainers","value":[{
          "name":"debug","image":"quay.io/<your-quay-namespace>/openstack-watcher-base:debug-tools",
          "command":["sleep","600"],
          "targetContainerName":"watcher-decision-engine",
          "securityContext":{"privileged":true}
      }]}]'
  ```

- **Permission classifier may block `git reset --hard` and
  `git commit --amend`**: if you need to rewrite history, use
  `git checkout -b <new-branch>` + `git restore --source=<ref>` + new
  commit instead of amend.

---

## Use cases

### Case 1: Isolating a single change

**Goal**: determine whether a specific change (e.g., an environment
variable, a config default) is sufficient to fix a problem on its own,
or whether other changes are also needed.

Build an image with **only the change under test** — remove any
overrides or patches that might confound the result:

```bash
cd ~/software/s2i-openstack-containers

# Temporarily remove any dependency overrides
mv containers/watcher/src/overrides /tmp/overrides-backup

# Build with only the change you want to test
STREAM=master \
BASE_IMAGE=quay.io/openstack-s2i-containers/openstack-base:master-latest \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=isolated-change \
./build.sh build watcher/watcher-base

# Push and deploy
STREAM=master REGISTRY=quay.io NAMESPACE=<your-quay-namespace> TAG=isolated-change \
    ./build.sh push watcher/watcher-base

oc patch openstackversion openstack-controlplane -n openstack \
    --type merge \
    -p '{"spec":{"customContainerImages":{
        "watcherAPIImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:isolated-change",
        "watcherApplierImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:isolated-change",
        "watcherDecisionEngineImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:isolated-change"
    }}}'

# Restore overrides for future builds
mv /tmp/overrides-backup containers/watcher/src/overrides
```

This is the standard approach for A/B testing: deploy the isolated
change, measure the behavior, then compare against a baseline or
against a combination of changes.

---

### Case 2: Validating a colleague's review

**Goal**: test a patch submitted by another developer before giving
review feedback.

```bash
# Cherry-pick the review onto the watcher checkout
cd ~/software/s2i-openstack-containers/containers/watcher/src/watcher
git fetch https://review.opendev.org/openstack/watcher \
    refs/changes/XX/YYYYYY/N    # replace with the actual review ref
git cherry-pick -x FETCH_HEAD

# Build the image — only the patch, no other changes
cd ~/software/s2i-openstack-containers
mv containers/watcher/src/overrides /tmp/overrides-backup

STREAM=master \
BASE_IMAGE=quay.io/openstack-s2i-containers/openstack-base:master-latest \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=review-YYYYY \
./build.sh build watcher/watcher-base

# Verify the patch is inside (adjust the grep to match the change)
podman run --rm quay.io/<your-quay-namespace>/openstack-watcher-base:review-YYYYY \
    grep -c "some_string_from_the_patch" \
    /usr/lib/python3.12/site-packages/watcher/some/file.py

# Push and deploy
STREAM=master REGISTRY=quay.io NAMESPACE=<your-quay-namespace> TAG=review-YYYYY \
    ./build.sh push watcher/watcher-base

oc patch openstackversion openstack-controlplane -n openstack \
    --type merge \
    -p '{"spec":{"customContainerImages":{
        "watcherAPIImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:review-YYYYY",
        "watcherApplierImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:review-YYYYY",
        "watcherDecisionEngineImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:review-YYYYY"
    }}}'

# Clean up: revert the cherry-pick and restore overrides
cd containers/watcher/src/watcher
git cherry-pick --abort 2>/dev/null; git reset --hard HEAD~1
cd ~/software/s2i-openstack-containers
mv /tmp/overrides-backup containers/watcher/src/overrides
```

---

### Case 3: Combining a review patch with a dependency fix

**Goal**: test whether a patch from a colleague works correctly when
combined with a fix in a dependency (e.g., openstacksdk).

```bash
# The watcher checkout already has the review patch applied
# The SDK overrides are already in place (see section 5b)

cd ~/software/s2i-openstack-containers
STREAM=master \
BASE_IMAGE=quay.io/openstack-s2i-containers/openstack-base:master-latest \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=review-plus-dep \
./build.sh build watcher/watcher-base

# Verify both changes are present
podman run --rm quay.io/<your-quay-namespace>/openstack-watcher-base:review-plus-dep sh -c '
echo -n "review patch: "; grep -c "some_marker" \
    /usr/lib/python3.12/site-packages/watcher/some/file.py
echo -n "dep fix: "; grep -c "some_other_marker" \
    /usr/lib/python3.12/site-packages/openstack/some/file.py'

# Push and deploy as usual
STREAM=master REGISTRY=quay.io NAMESPACE=<your-quay-namespace> TAG=review-plus-dep \
    ./build.sh push watcher/watcher-base

oc patch openstackversion openstack-controlplane -n openstack \
    --type merge \
    -p '{"spec":{"customContainerImages":{
        "watcherAPIImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:review-plus-dep",
        "watcherApplierImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:review-plus-dep",
        "watcherDecisionEngineImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:review-plus-dep"
    }}}'
```

This is useful when a bug has multiple contributing causes and you
need to verify that the combination of fixes resolves the issue.

---

### Case 4: Debug tools image for live investigation

**Goal**: have debugging tools (gdb, valgrind, memray, py-spy)
available inside a service pod for investigating issues live.

```bash
# Add tools to the service's dependency files
cat >> containers/watcher/watcher-base/bindeps.txt << 'EOF'
gdb
valgrind
binutils
procps-ng
EOF

cat >> containers/watcher/watcher-base/pythondeps.txt << 'EOF'
memray
py-spy
objgraph
pympler
EOF

STREAM=master \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=debug-tools \
./build.sh build watcher/watcher-base

# Deploy and use the tools from inside the pod
oc patch openstackversion openstack-controlplane -n openstack \
    --type merge \
    -p '{"spec":{"customContainerImages":{
        "watcherDecisionEngineImage": "quay.io/<your-quay-namespace>/openstack-watcher-base:debug-tools"
    }}}'

# Once deployed, inspect the running process:
oc exec -n openstack watcher-decision-engine-0 \
    -c watcher-decision-engine -- \
    gdb -batch -p 4 -ex 'call (void) malloc_stats()' -ex detach

# Or dump all thread stacks:
oc exec -n openstack watcher-decision-engine-0 \
    -c watcher-decision-engine -- \
    py-spy dump --pid 4
```

Useful for diagnosing memory leaks, thread issues, or deadlocks
without having to reproduce the problem locally.

---

### Case 5: Changing the Python version

**Goal**: test whether a different Python version changes the
behavior of a service (e.g., a memory profile, a performance
characteristic, or a compatibility issue).

```bash
# 1. Build a base with a different Python (standalone, not RPM)
mkdir -p /tmp/python-alt-base
cat > /tmp/python-alt-base/Containerfile << 'EOF'
FROM quay.io/openstack-s2i-containers/openstack-base:master-latest

USER root

ADD <url-of-python-build-standalone-tarball> /tmp/python.tar.gz

RUN python3 -c "import tarfile; tarfile.open('/tmp/python.tar.gz').extractall('/opt')" && \
    rm /tmp/python.tar.gz && \
    mv /opt/python /opt/python-alt && \
    ln -sf /opt/python-alt/bin/python3.X /usr/local/bin/python3 && \
    ln -sf /opt/python-alt/bin/pip3.X /usr/local/bin/pip3
EOF

buildah bud -t quay.io/<your-quay-namespace>/openstack-base:python-alt \
    -f /tmp/python-alt-base/Containerfile /tmp/python-alt-base

# 2. Build watcher on top of that base
STREAM=master \
BASE_IMAGE=quay.io/<your-quay-namespace>/openstack-base:python-alt \
REGISTRY=quay.io NAMESPACE=<your-quay-namespace> \
TAG=python-alt \
./build.sh build watcher/watcher-base

# Verify it runs the expected Python version
podman run --rm quay.io/<your-quay-namespace>/openstack-watcher-base:python-alt \
    python3 --version
```

The [python-build-standalone](https://github.com/astral-sh/python-
build-standalone) project provides self-contained CPython builds that
work on any glibc system without compilation.

---

### Case 6: Generating sustained load for stress testing

**Goal**: keep a service under continuous load to observe its behavior
over time (memory growth, fd leaks, thread accumulation), without
relying on tempest which requires a clean environment.

A simple load driver that cycles audits using a metrics-free strategy
(e.g., `zone_migration`) can be run from the tempest plugin's venv:

```bash
cd ~/software/watcher-tempest-plugin/run
OS_CLOUD=crc19 ./.venv/bin/python /path/to/load_driver.py
```

In parallel, monitor the service's memory:

```bash
while true; do
    oc exec -n openstack watcher-decision-engine-0 \
        -c watcher-decision-engine -- \
        awk '/VmRSS/{print strftime("%H:%M"), $2" kB"}' /proc/4/status
    sleep 300
done | tee /tmp/memory_curve.log
```

The load driver creates a small number of VMs across the compute
nodes, then repeatedly executes audits that migrate them between
hosts. Each cycle exercises the full pipeline: model rebuild,
strategy execution, action planning, live migration, and messaging.

---

### Case 7: Ephemeral debug container without redeploying

**Goal**: attach debug tools to a pod that is already running with a
production image (which has no tools installed).

```bash
# Attach an ephemeral container using a debug-tools image
oc patch pod watcher-decision-engine-0 -n openstack \
    --subresource=ephemeralcontainers \
    --type json \
    -p '[{"op":"add","path":"/spec/ephemeralContainers","value":[{
        "name":"debug",
        "image":"quay.io/<your-quay-namespace>/openstack-watcher-base:debug-tools",
        "command":["sleep","600"],
        "targetContainerName":"watcher-decision-engine",
        "securityContext":{"privileged":true}
    }]}]'

# Now you can use gdb from the ephemeral container on the main
# container's process (they share the process namespace):
oc exec -n openstack watcher-decision-engine-0 \
    -c debug -- \
    gdb -batch -p 4 -ex 'call (void) malloc_stats()' -ex detach

# And read the output from the main container's logs:
oc logs -n openstack watcher-decision-engine-0 \
    -c watcher-decision-engine --since=2m | grep "^Arena"
```

The ephemeral container shares the process namespace with the target
container but has its own filesystem (with all the debug tools). This
lets you inspect any running service without changing its image or
restarting it.
