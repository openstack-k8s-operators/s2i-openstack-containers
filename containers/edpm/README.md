# EDPM bootc host image

`edpm/edpm-bootc` builds the bootc-based operating system image used for EDPM
bare-metal nodes. It inherits the host RPMs from `edpm/edpm-bootc-base` and
adds the host configuration. Neither image inherits from `openstack-base`.

Build and push it using the normal repository commands:

```bash
./build.sh build edpm/edpm-bootc
REGISTRY=quay.io NAMESPACE=myorg ./build.sh push edpm/edpm-bootc
```

The build first builds `edpm/edpm-bootc-base`, which copies the repository
configuration from the `openstack-base` image (`BASE_IMAGE`) and installs the
host RPMs on CentOS Stream 10 bootc. Use `BUILD_FLAGS` to override the OS image;
for example, to build on the RHEL bootc base:

```bash
BUILD_FLAGS='--build-arg EDPM_BASE_IMAGE=registry.redhat.io/rhel10/rhel-bootc:latest' \
  ./build.sh build edpm/edpm-bootc
```

The base Containerfile accepts `USER_PACKAGES` (extra RPMs to install).
The host Containerfile accepts `ENABLE_UNITS` (systemd units to enable) and
`FIPS`. To build the host image from an existing base instead of building the
base locally, set `EDPM_BOOTC_BASE_IMAGE` to its image reference when invoking
`build.sh`.

## FIPS

FIPS mode is **disabled by default** (`FIPS=0`). Images built with FIPS
enabled currently fail to boot when deployed with the `bootc` deploy
interface, because it installs to a single root filesystem with no separate
`/boot` partition: bootc injects `boot=UUID=...`, dracut's FIPS integrity
check treats that as a separate `/boot`, and the boot aborts with `FIPS
integrity test failed` (OSPRH-41066).

To use FIPS, build a custom image with FIPS enabled and deploy it to
pre-provisioned nodes instead of using the `bootc` deploy interface:

```bash
BUILD_FLAGS='--build-arg FIPS=1' ./build.sh build edpm/edpm-bootc
REGISTRY=quay.io NAMESPACE=myorg ./build.sh push edpm/edpm-bootc
```

`FIPS=1` sets the `FIPS` crypto policy and installs
`/usr/lib/bootc/kargs.d/01-fips.toml` with `kargs = ["fips=1"]`, so a system
installed from that image boots with FIPS enabled.

The published image name follows this repository's naming convention:
`openstack-edpm-bootc`.
