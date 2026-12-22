#!/usr/bin/env bash
# Build and push OpenStack service container images using buildah.
#
# Usage:
#   STREAM=master ./build.sh build all
#   STREAM=hibiscus ./build.sh build watcher
#   STREAM=master ./build.sh build cyborg/cyborg-agent
#   ./build.sh push all
#   STREAM=master ./build.sh sync-locks heat
#   STREAM=master ./build.sh prefetch-cargo goose/goose
#   ./build.sh list
#
# Streams:
#   A stream defines a set of source repos at specific commits. Streams are
#   defined in sources.txt files with the format:
#     <stream> <name> <repo-url> <branch-to-follow> <pinned-hash> <version>
#   The version is the Python package version for the pinned commit, or "-"
#   for entries that do not build a Python package.
#
#   Examples:
#     master upper-constraints https://opendev.org/openstack/requirements.git master abc123def456 -
#     master watcher https://opendev.org/openstack/watcher.git master def789abc012 16.1.0.dev100
#     hibiscus upper-constraints https://opendev.org/openstack/requirements.git stable/2024.2 fed321cba654 -
#     hibiscus watcher https://opendev.org/openstack/watcher.git stable/2024.2 aaa111bbb222 13.0.1.dev4
#
#   The <branch-to-follow> field is informational — it records which branch
#   the pinned hash came from. The build always checks out <pinned-hash>.
#
#   sources.txt files can be at three levels:
#     containers/sources.txt                     — global (upper-constraints, shared libs)
#     containers/<project>/sources.txt           — common for all images in the project
#     containers/<project>/<image>/sources.txt   — image-specific extras
#
#   The special name "upper-constraints" is handled differently: instead of
#   cloning the full repo, build.sh fetches just upper-constraints.txt from
#   the repo at the pinned hash and places it in containers/base/.
#
#   The main service package must be listed in sources.txt. Its name is
#   derived from the repo URL (last path component minus .git).
#
# Image naming:
#   Image names are derived as ${IMAGE_PREFIX}-<directory-name>:
#     containers/base/            → openstack-base
#     containers/nova/nova-api/   → openstack-nova-api
#     containers/cyborg/cyborg/   → openstack-cyborg
#   IMAGE_PREFIX defaults to "openstack".
#
# Source management:
#   Sources are cloned into containers/<project>/src/<name>/ based on the
#   stream entries in sources.txt. If the directory already exists, it is
#   used as-is (sources.txt is ignored for that entry). Auto-cloned repos
#   are removed on exit. Pin clones fetch only the recorded commit
#   (--depth 1) and unique dests are cloned in parallel (PARALLEL).
#   Set FULL_CLONE to fetch full history instead. Existing src/ trees
#   (local work, Zuul staging) are never replaced.
#   update-sources resolves branch tips with git ls-remote (no clone to
#   discover the SHA). Missing service sources are then cloned at that
#   tip (shallow). upper-constraints.txt is fetched as a single file.
#
#   Overrides: place patched dependencies in containers/<project>/src/overrides/<pkg>/
#   These are picked up automatically — no sources.txt entry needed.
#
#   Constraints file:
#     Defined via an "upper-constraints" entry in each project's sources.txt.
#     build.sh fetches the file from the repo at the pinned hash.
#     Each project can have a different constraints file (different streams
#     may track different releases).
#     Alternatively, place it manually at containers/<project>/upper-constraints.txt.
#     Exact version pins (pkg==version) in pythondeps.txt or pythonbuilddeps.txt
#     override the constraints: the pinned package is removed from the
#     constraints file before pip-compile runs so the local pin wins.
#
#   Lockfile:
#     When update-sources runs, it also generates a pip-compile lockfile at
#     containers/<project>/<CONSTRAINTS_FILE>.<stream> (e.g., requirements.lock.master).
#     build.sh prefers this lockfile over upper-constraints.txt when building.
#     It also generates a build-requirements lockfile at
#     containers/<project>/<BUILD_CONSTRAINTS_FILE>.<stream> (e.g., buildrequirements.lock.master)
#     using pybuild-deps compile against the requirements lockfile.
#
#     sync-locks regenerates those lockfiles from the current src/ trees and a
#     refreshed upper-constraints file without rewriting pinned hashes in
#     sources.txt. Missing clones use the committed pin; existing checkouts
#     (including Zuul-staged sources) are left in place.
#
# Environment variables:
#   STREAM            Stream name (required for build)
#   REGISTRY          Container registry (default: localhost)
#   NAMESPACE         Registry namespace (default: openstack)
#   TAG               Image tag(s), comma-separated for multiple (default: latest)
#   IMAGE_PREFIX      Prefix for image names (default: openstack)
#   BASE_IMAGE        Base image for the base container (default: registry.access.redhat.com/ubi10/ubi:latest)
#   EDPM_BOOTC_BASE_IMAGE
#                     Use an existing EDPM bootc base for the host image.
#   CONSTRAINTS_FILE  Constraints/lockfile base name (default: requirements.lock)
#   BUILD_CONSTRAINTS_FILE  Build-requirements lockfile base name (default: buildrequirements.lock)
#   DEFAULT_STREAM    Default stream (default: master). When update-sources runs
#                     for this stream, un-streamed symlinks are created (e.g.,
#                     requirements.lock -> requirements.lock.master)
#   SKIP_HASH_UPDATE  If set, update-sources skips updating pinned hashes in
#                     sources.txt and clones repos at existing pinned hashes
#                     instead. Lockfiles and rpms.in.yaml are still regenerated.
#   FULL_CLONE        If set, pin clones fetch full git history instead of
#                     --depth 1. Default is shallow (CI and local builds
#                     only need the pinned tree).
#   REQUIREMENTS_SRC  Directory containing upper-constraints.txt. When set,
#                     sync-locks copies that file instead of fetching the
#                     stream branch tip (used when Zuul has checked out
#                     openstack/requirements, e.g. a Depends-On constraints
#                     bump).
#   PIP_NO_BINARY     If set, passed as --build-arg to buildah so Containerfiles
#                     can set ENV PIP_NO_BINARY. Use ":all:" to force pip to
#                     build all packages from source instead of using wheels.
#   BUILD_FLAGS       Additional whitespace-separated buildah bud options,
#                     such as --build-arg, --secret, or --volume.
#   BUILD_FLAGS_FILE  Optional file with one buildah bud argument per line;
#                     use it for option values containing whitespace.
#   PBR_VERSION_FROM_GIT  If true, let PBR derive source package versions from
#                     Git instead of using the versions pinned in sources.txt.
#   GIT_REVISION      Commit of this repository recorded as
#                     org.opencontainers.image.revision on every image.
#                     Zuul sets zuul.newrev; GHA sets github.sha. When unset,
#                     HEAD of this checkout is used.
#   CARGO_NET_OFFLINE If true, pass Cargo's offline mode to supported builds.
#   REGISTRY_AUTH_FILE Authentication file passed explicitly to buildah push.
#   REGISTRY_CERT_DIR  TLS certificate directory passed explicitly to buildah push.
#   LOCAL_PACKAGE_CACHE  If true, route build-time Python and plain-HTTP RPM
#                     downloads through the local package-cache services.
#   LOCAL_PYPI_INDEX_URL  Proxpi index URL visible inside build containers.
#   LOCAL_PYPI_TRUSTED_HOST  Hostname trusted for the local HTTP Python index.
#   LOCAL_RPM_PROXY   Squid URL visible inside build containers.
#   LOCAL_PYPI_HEALTH_URL  Host-side URL used to check Proxpi readiness.
#   LOCAL_RPM_HEALTH_URL  Host-side Squid URL used for its readiness check.
#   BUILD_PIP_CONFIG_FILE  Optional pip.conf mounted into build containers.
#   BUILD_HTTP_PROXY  Optional HTTP proxy passed only to Buildah RUN steps.
#   BUILD_HTTPS_PROXY Optional HTTPS proxy passed only to Buildah RUN steps.
#   BUILD_NO_PROXY    Optional proxy exclusion list for Buildah RUN steps.
#   SOURCE_CACHE      If true, retain bare Git caches for source repositories
#                     (default: false).
#   SOURCE_CACHE_DIR  Bare Git source-cache location
#                     (default: .tmp/source_cache).
#
# Extra HTTP artifacts:
#   If containers/<project>/<image>/artifacts.txt exists, build.sh downloads
#   each pinned file into that directory before buildah bud. Format:
#     <filename> <sha256> <url>
#   Files are checksum-verified and gitignored; rebuilds reuse a matching copy.
#
# Heavy builds:
#   If containers/<project>/<image>/HEAVY exists, the image is marked as
#   memory-heavy (e.g. QEMU appliance builds, Rust LTO links). build-parallel
#   never runs two heavy builds at the same time; ordinary builds keep filling
#   the remaining PARALLEL slots. The file contents are a free-form comment
#   explaining why the image is heavy and are not interpreted.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
CONTAINERS_DIR="${REPO_ROOT}/containers"

# Configurable variables
STREAM="${STREAM:-master}"
REGISTRY="${REGISTRY:-localhost}"
NAMESPACE="${NAMESPACE:-openstack}"
TAG="${TAG:-${STREAM}-latest}"
IMAGE_PREFIX="${IMAGE_PREFIX:-openstack}"
BASE_IMAGE="${BASE_IMAGE:-${REGISTRY}/${NAMESPACE}/${IMAGE_PREFIX}-base:${TAG%%,*}}"
CONSTRAINTS_FILE="${CONSTRAINTS_FILE:-requirements.lock}"
BUILD_CONSTRAINTS_FILE="${BUILD_CONSTRAINTS_FILE:-buildrequirements.lock}"
UPSTREAM_CONSTRAINTS="upper-constraints.txt"
DEFAULT_STREAM="${DEFAULT_STREAM:-master}"
SKIP_HASH_UPDATE="${SKIP_HASH_UPDATE:-}"
REQUIREMENTS_SRC="${REQUIREMENTS_SRC:-}"
PIP_NO_BINARY="${PIP_NO_BINARY:-}"
BUILD_FLAGS="${BUILD_FLAGS:-}"
BUILD_FLAGS_ARRAY=()
if [[ -n "${BUILD_FLAGS}" ]]; then
  read -r -a BUILD_FLAGS_ARRAY <<< "${BUILD_FLAGS}"
fi
BUILD_FLAGS_FILE="${BUILD_FLAGS_FILE:-}"
if [[ -n "${BUILD_FLAGS_FILE}" ]]; then
  if [[ ! -r "${BUILD_FLAGS_FILE}" ]]; then
    echo "ERROR: BUILD_FLAGS_FILE is not readable: ${BUILD_FLAGS_FILE}" >&2
    exit 1
  fi
  while IFS= read -r build_flag || [[ -n "${build_flag}" ]]; do
    [[ -z "${build_flag}" || "${build_flag}" == \#* ]] && continue
    BUILD_FLAGS_ARRAY+=("${build_flag}")
  done < "${BUILD_FLAGS_FILE}"
fi
PBR_VERSION_FROM_GIT="${PBR_VERSION_FROM_GIT:-false}"
CARGO_NET_OFFLINE="${CARGO_NET_OFFLINE:-false}"
REGISTRY_AUTH_FILE="${REGISTRY_AUTH_FILE:-}"
REGISTRY_CERT_DIR="${REGISTRY_CERT_DIR:-}"
LOCAL_PACKAGE_CACHE="${LOCAL_PACKAGE_CACHE:-false}"
LOCAL_PYPI_INDEX_URL="${LOCAL_PYPI_INDEX_URL:-http://host.containers.internal:3141/index/}"
LOCAL_PYPI_TRUSTED_HOST="${LOCAL_PYPI_TRUSTED_HOST:-host.containers.internal}"
LOCAL_RPM_PROXY="${LOCAL_RPM_PROXY:-http://host.containers.internal:3142}"
LOCAL_PYPI_HEALTH_URL="${LOCAL_PYPI_HEALTH_URL:-http://127.0.0.1:3141/}"
LOCAL_RPM_HEALTH_URL="${LOCAL_RPM_HEALTH_URL:-http://127.0.0.1:3142}"
BUILD_PIP_CONFIG_FILE="${BUILD_PIP_CONFIG_FILE:-}"
BUILD_HTTP_PROXY="${BUILD_HTTP_PROXY:-}"
BUILD_HTTPS_PROXY="${BUILD_HTTPS_PROXY:-}"
BUILD_NO_PROXY="${BUILD_NO_PROXY:-}"
SOURCE_CACHE="${SOURCE_CACHE:-false}"
SOURCE_CACHE_DIR="${SOURCE_CACHE_DIR:-${REPO_ROOT}/.tmp/source_cache}"
if [[ "${SOURCE_CACHE}" != "true" && "${SOURCE_CACHE}" != "false" ]]; then
  echo "ERROR: SOURCE_CACHE must be 'true' or 'false'" >&2
  exit 1
fi
if [[ "$(uname -s)" == "Darwin" ]]; then
  PARALLEL="${PARALLEL:-$(sysctl -n hw.logicalcpu)}"
else
  PARALLEL="${PARALLEL:-$(nproc)}"
fi
FULL_CLONE="${FULL_CLONE:-}"
GIT_TERMINAL_PROMPT="${GIT_TERMINAL_PROMPT:-0}"
export GIT_TERMINAL_PROMPT

# Discover all buildable images from the directory structure.
discover_images() {
  local images=()

  # base first (if it exists)
  if [[ -f "${CONTAINERS_DIR}/base/Containerfile" ]]; then
    images+=("base")
  fi

  # Then all project/image directories
  for project_dir in "${CONTAINERS_DIR}"/*/; do
    local project=$(basename "${project_dir}")
    [[ "${project}" == "base" ]] && continue

    for image_dir in "${project_dir}"/*/; do
      local image=$(basename "${image_dir}")
      [[ "${image}" == "common" || "${image}" == "src" ]] && continue
      if [[ -f "${image_dir}/Containerfile" ]]; then
        images+=("${project}/${image}")
      fi
    done
  done

  echo "${images[@]}"
}

# Derive the published image name from a directory path
image_name() {
  local dir_name="$1"
  local name
  if [[ "${dir_name}" == */* ]]; then
    name=$(basename "${dir_name}")
  else
    name="${dir_name}"
  fi
  if [[ -n "${IMAGE_PREFIX}" ]]; then
    echo "${IMAGE_PREFIX}-${name}"
  else
    echo "${name}"
  fi
}

# Derive the project name from a directory path
project_name() {
  local dir_name="$1"
  if [[ "${dir_name}" == */* ]]; then
    echo "${dir_name%%/*}"
  fi
}

# An image is memory-heavy when its directory carries a HEAVY marker file.
# build-parallel runs at most one heavy image at a time.
is_heavy_image() {
  local dir_name="$1"
  [[ -f "${CONTAINERS_DIR}/${dir_name}/HEAVY" ]]
}

# Compute the full image tag (first tag, used for display and base image ref)
image_tag() {
  local dir_name="$1"
  local first_tag="${TAG%%,*}"
  echo "${REGISTRY}/${NAMESPACE}/$(image_name "${dir_name}"):${first_tag}"
}

# Generate --tag arguments for all tags (TAG is comma-separated)
image_tag_args() {
  local dir_name="$1"
  local name
  name="$(image_name "${dir_name}")"
  local args=""
  IFS=',' read -ra tags <<< "${TAG}"
  for t in "${tags[@]}"; do
    args="${args} --tag ${REGISTRY}/${NAMESPACE}/${name}:${t}"
  done
  echo "${args}"
}

# OCI labels applied to every image. Stream is always set; revision is the
# s2i-openstack-containers commit that produced the build.
image_label_args() {
  local revision="${GIT_REVISION:-}"
  if [[ -z "${revision}" ]]; then
    revision="$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null || true)"
  fi
  local args=""
  args="${args} --label s2i.openstack.org/stream=${STREAM}"
  if [[ -n "${revision}" ]]; then
    args="${args} --label org.opencontainers.image.revision=${revision}"
  fi
  echo "${args}"
}

# Track which repos were auto-cloned so we can clean up
declare -A _AUTO_CLONED=()
# Cache upper-constraints.txt by "url hash" so many projects sharing
# requirements.git do not each clone it.
declare -A _UC_FILE_CACHE=()

# Remove auto-cloned sources on exit
cleanup_auto() {
  for src_dir in "${!_AUTO_CLONED[@]}"; do
    echo "--- Removing auto-cloned source: ${src_dir} ---"
    rm -rf "${src_dir}"
  done
}
trap cleanup_auto EXIT

# Fetch a single commit into dest (--depth 1). Returns 1 if the server
# refuses a SHA want; caller falls back to a full clone.
# Args: <dest_dir> <url> <pinned_hash>
_clone_shallow_pin() {
  local dest="$1"
  local url="$2"
  local pinned_hash="$3"

  mkdir -p "${dest}"
  git -C "${dest}" init --quiet
  git -C "${dest}" remote add origin "${url}"
  if ! git -C "${dest}" fetch --quiet --depth 1 origin "${pinned_hash}"; then
    rm -rf "${dest}"
    return 1
  fi
  if ! git -C "${dest}" -c advice.detachedHead=false \
        checkout --quiet --detach "${pinned_hash}"; then
    rm -rf "${dest}"
    return 1
  fi
}

# Resolve a branch, tag, or 40-char SHA to a commit without cloning.
# Args: <url> <ref>
# Prints the SHA on stdout. Returns 1 if the ref cannot be resolved.
_resolve_ref_sha() {
  local url="$1"
  local ref="$2"
  local line sha

  if [[ "${ref}" =~ ^[0-9a-fA-F]{40}$ ]]; then
    printf '%s\n' "${ref}"
    return 0
  fi

  line=$(git ls-remote --exit-code --refs "${url}" "refs/heads/${ref}" 2>/dev/null) || \
    line=$(git ls-remote --exit-code --refs "${url}" "refs/tags/${ref}" 2>/dev/null) || \
    line=""
  sha="${line%%$'\t'*}"
  sha="${sha%% *}"
  if [[ -n "${sha}" ]]; then
    printf '%s\n' "${sha}"
    return 0
  fi
  return 1
}

# Copy one path from url at sha into dest_file using a blobless fetch.
# Returns 1 if the server does not support --filter=blob:none.
# Args: <url> <sha> <relpath> <dest_file>
_fetch_file_at_commit() {
  local url="$1"
  local sha="$2"
  local relpath="$3"
  local dest_file="$4"
  local tmp_repo

  tmp_repo=$(mktemp -d)
  git -C "${tmp_repo}" init --bare --quiet
  git -C "${tmp_repo}" remote add origin "${url}"
  if git -C "${tmp_repo}" fetch --quiet --depth 1 --filter=blob:none \
        origin "${sha}" 2>/dev/null && \
     git -C "${tmp_repo}" show "${sha}:${relpath}" > "${dest_file}" 2>/dev/null && \
     [[ -f "${dest_file}" ]]; then
    rm -rf "${tmp_repo}"
    return 0
  fi
  rm -f "${dest_file}"
  rm -rf "${tmp_repo}"
  return 1
}

# Copy upper-constraints.txt from url at pin into dest_file.
# Reuses a previous fetch of the same url+hash in this process.
# Args: <url> <pinned_hash> <dest_file>
_fetch_pinned_constraints() {
  local url="$1"
  local pinned_hash="$2"
  local dest_file="$3"
  local cache_key="${url} ${pinned_hash}"

  if [[ -n "${_UC_FILE_CACHE[${cache_key}]:-}" && -f "${_UC_FILE_CACHE[${cache_key}]}" ]]; then
    if [[ "${_UC_FILE_CACHE[${cache_key}]}" != "${dest_file}" ]]; then
      cp "${_UC_FILE_CACHE[${cache_key}]}" "${dest_file}"
    fi
    return
  fi

  local tmp_repo src_file
  if [[ -z "${FULL_CLONE}" ]] && \
       _fetch_file_at_commit "${url}" "${pinned_hash}" \
         "${UPSTREAM_CONSTRAINTS}" "${dest_file}"; then
    _UC_FILE_CACHE["${cache_key}"]="${dest_file}"
    return
  fi

  tmp_repo=$(mktemp -d)
  if [[ -z "${FULL_CLONE}" ]] && _clone_shallow_pin "${tmp_repo}/repo" "${url}" "${pinned_hash}"; then
    src_file="${tmp_repo}/repo/${UPSTREAM_CONSTRAINTS}"
  else
    rm -rf "${tmp_repo}/repo"
    git clone --quiet --no-checkout "${url}" "${tmp_repo}/repo"
    git -C "${tmp_repo}/repo" checkout "${pinned_hash}" -- "${UPSTREAM_CONSTRAINTS}"
    src_file="${tmp_repo}/repo/${UPSTREAM_CONSTRAINTS}"
  fi

  if [[ ! -f "${src_file}" ]]; then
    echo "ERROR: ${UPSTREAM_CONSTRAINTS} missing at ${pinned_hash} in ${url}" >&2
    rm -rf "${tmp_repo}"
    return 1
  fi
  cp "${src_file}" "${dest_file}"
  _UC_FILE_CACHE["${cache_key}"]="${dest_file}"
  rm -rf "${tmp_repo}"
}

# Persistent bare repositories avoid repeatedly downloading source history.
# Remote URLs use a readable <host>/<path> layout. Local paths are namespaced
# below _local so the repository tests and local development sources can use
# the same cache implementation.
declare -A _SOURCE_CACHE_REFRESHED=()
_SOURCE_CACHE_PATH_RESULT=""
_SOURCE_CACHE_COMMIT_RESULT=""

source_cache_path() {
  local url="$1"
  local host path rest authority component

  case "${url}" in
    http://*|https://*|ssh://*)
      rest="${url#*://}"
      if [[ "${rest}" != */* ]]; then
        echo "ERROR: Source URL has no repository path: ${url}" >&2
        return 1
      fi
      authority="${rest%%/*}"
      path="${rest#*/}"
      authority="${authority##*@}"
      host="${authority%%:*}"
      ;;
    *@*:* )
      authority="${url%%:*}"
      host="${authority##*@}"
      path="${url#*:}"
      ;;
    /*)
      host="_local"
      path="${url#/}"
      ;;
    *)
      echo "ERROR: Unsupported source URL or path: ${url}" >&2
      return 1
      ;;
  esac

  if [[ -z "${host}" || -z "${path}" || "${url}" == *\?* || "${url}" == *\#* ]]; then
    echo "ERROR: Unsafe source URL for cache path: ${url}" >&2
    return 1
  fi
  if [[ ! "${host}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "ERROR: Unsafe source host for cache path: ${host}" >&2
    return 1
  fi

  local -a path_parts=()
  IFS='/' read -ra path_parts <<< "${path}"
  for component in "${path_parts[@]}"; do
    if [[ -z "${component}" || "${component}" == "." || \
          "${component}" == ".." || \
          ! "${component}" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "ERROR: Unsafe source path component in ${url}: ${component}" >&2
      return 1
    fi
  done

  _SOURCE_CACHE_PATH_RESULT="${SOURCE_CACHE_DIR}/${host}/${path}"
}

acquire_source_cache_lock() {
  local lock_dir="$1"
  local waited=0 owner=""

  while ! mkdir "${lock_dir}" 2>/dev/null; do
    if [[ -f "${lock_dir}/pid" ]]; then
      owner=$(cat "${lock_dir}/pid" 2>/dev/null || true)
      if [[ "${owner}" =~ ^[0-9]+$ ]] && ! kill -0 "${owner}" 2>/dev/null; then
        echo "--- Removing stale source-cache lock: ${lock_dir} ---"
        rm -rf "${lock_dir}"
        continue
      fi
    fi
    if [[ "${waited}" -ge 60 ]]; then
      echo "ERROR: Timed out waiting for source-cache lock ${lock_dir}" >&2
      return 1
    fi
    sleep 1
    ((waited++)) || true
  done
  echo "$$" > "${lock_dir}/pid"
}

refresh_source_cache() {
  local url="$1"
  source_cache_path "${url}" || return 1
  local cache_path="${_SOURCE_CACHE_PATH_RESULT}"
  [[ -n "${_SOURCE_CACHE_REFRESHED[${cache_path}]:-}" ]] && return 0

  local lock_dir="${cache_path}.lock"
  mkdir -p "$(dirname "${cache_path}")"
  acquire_source_cache_lock "${lock_dir}" || return 1

  local rc=0 tmp_cache=""
  if [[ -e "${cache_path}" && \
        (! -f "${cache_path}/HEAD" || ! -d "${cache_path}/objects") ]]; then
    echo "ERROR: Invalid source cache at ${cache_path}" >&2
    rc=1
  elif [[ ! -e "${cache_path}" ]]; then
    tmp_cache="${cache_path}.tmp.$$.$RANDOM"
    rm -rf "${tmp_cache}"
    if git init --bare --quiet "${tmp_cache}" && \
       git --git-dir="${tmp_cache}" remote add origin "${url}" && \
       git --git-dir="${tmp_cache}" config gc.auto 0 && \
       mv "${tmp_cache}" "${cache_path}"; then
      echo "--- Created source cache: ${cache_path} ---"
    else
      rc=$?
      rm -rf "${tmp_cache}"
    fi
  fi

  if [[ "${rc}" -eq 0 ]]; then
    git --git-dir="${cache_path}" remote set-url origin "${url}"
    git --git-dir="${cache_path}" config --replace-all remote.origin.fetch \
      '+refs/heads/*:refs/heads/*'
    echo "--- Refreshing source cache: ${cache_path} ---"
    git --git-dir="${cache_path}" fetch --prune --force --tags origin || rc=$?
  fi

  rm -rf "${lock_dir}"
  [[ "${rc}" -eq 0 ]] || return "${rc}"
  _SOURCE_CACHE_REFRESHED["${cache_path}"]=1
}

ensure_cached_commit() {
  local url="$1"
  local commit="$2"
  refresh_source_cache "${url}" || return 1
  local cache_path="${_SOURCE_CACHE_PATH_RESULT}"
  if ! git --git-dir="${cache_path}" cat-file -e "${commit}^{commit}" 2>/dev/null; then
    echo "ERROR: Commit ${commit} is not available in source cache ${cache_path}" >&2
    return 1
  fi
}

resolve_cached_ref() {
  local url="$1"
  local ref="$2"
  refresh_source_cache "${url}" || return 1
  local cache_path="${_SOURCE_CACHE_PATH_RESULT}"
  local commit=""
  commit=$(git --git-dir="${cache_path}" rev-parse --verify \
    "refs/heads/${ref}^{commit}" 2>/dev/null || true)
  if [[ -z "${commit}" ]]; then
    commit=$(git --git-dir="${cache_path}" rev-parse --verify \
      "refs/tags/${ref}^{commit}" 2>/dev/null || true)
  fi
  if [[ -z "${commit}" ]]; then
    commit=$(git --git-dir="${cache_path}" rev-parse --verify \
      "${ref}^{commit}" 2>/dev/null || true)
  fi
  if [[ -z "${commit}" ]]; then
    echo "ERROR: Could not resolve ref '${ref}' for ${url}" >&2
    return 1
  fi
  _SOURCE_CACHE_COMMIT_RESULT="${commit}"
}

extract_cached_file() {
  local url="$1"
  local commit="$2"
  local source_path="$3"
  local destination="$4"
  ensure_cached_commit "${url}" "${commit}" || return 1
  local cache_path="${_SOURCE_CACHE_PATH_RESULT}"
  local tmp_file
  tmp_file=$(mktemp "${destination}.XXXXXX")
  if ! git --git-dir="${cache_path}" show \
      "${commit}:${source_path}" > "${tmp_file}"; then
    rm -f "${tmp_file}"
    return 1
  fi
  mv "${tmp_file}" "${destination}"
}

materialize_cached_source() {
  local dest="$1"
  local url="$2"
  local commit="$3"

  ensure_cached_commit "${url}" "${commit}" || return 1
  local cache_path="${_SOURCE_CACHE_PATH_RESULT}"
  mkdir -p "$(dirname "${dest}")"
  echo "--- Cloning cached ${url} at ${commit} into ${dest} ---"
  if ! git clone --local --no-checkout "${cache_path}" "${dest}"; then
    rm -rf "${dest}"
    return 1
  fi
  _AUTO_CLONED["${dest}"]=1
  git -C "${dest}" remote set-url origin "${url}"
  git -C "${dest}" checkout --detach "${commit}"
  if [[ "$(git -C "${dest}" rev-parse HEAD)" != "${commit}" ]]; then
    echo "ERROR: Cached checkout at ${dest} does not match ${commit}" >&2
    return 1
  fi
}

extract_source_file() {
  local url="$1"
  local commit="$2"
  local source_path="$3"
  local destination="$4"

  if [[ "${SOURCE_CACHE}" == "true" ]]; then
    extract_cached_file "${url}" "${commit}" "${source_path}" "${destination}"
    return
  fi

  if _fetch_file_at_commit "${url}" "${commit}" \
      "${source_path}" "${destination}"; then
    return
  fi

  local tmp_repo tmp_file
  tmp_repo=$(mktemp -d)
  tmp_file=$(mktemp "${destination}.XXXXXX")
  if ! git clone --no-checkout "${url}" "${tmp_repo}" 2>/dev/null ||
     ! git -C "${tmp_repo}" show \
       "${commit}:${source_path}" > "${tmp_file}"; then
    rm -rf "${tmp_repo}" "${tmp_file}"
    return 1
  fi
  mv "${tmp_file}" "${destination}"
  rm -rf "${tmp_repo}"
}

resolve_and_extract_source_file() {
  local url="$1"
  local ref="$2"
  local source_path="$3"
  local destination="$4"

  if [[ "${SOURCE_CACHE}" == "true" ]]; then
    resolve_cached_ref "${url}" "${ref}" || return 1
    extract_cached_file "${url}" "${_SOURCE_CACHE_COMMIT_RESULT}" \
      "${source_path}" "${destination}"
    return
  fi

  local commit
  if ! commit=$(_resolve_ref_sha "${url}" "${ref}"); then
    echo "ERROR: Could not resolve ref '${ref}' for ${url}" >&2
    return 1
  fi
  extract_source_file "${url}" "${commit}" \
    "${source_path}" "${destination}" || return 1
  _SOURCE_CACHE_COMMIT_RESULT="${commit}"
}

# Optional local package caches are build-only. Their lifecycle is deliberately
# managed outside this script; see tools/local-package-cache/compose.yaml.
declare -a _BUILDAH_BUD_ARGS=()

add_build_proxy_args() {
  local http_proxy="$1"
  local https_proxy="$2"
  local no_proxy="$3"
  local name value

  for name in HTTP_PROXY HTTPS_PROXY NO_PROXY; do
    case "${name}" in
      HTTP_PROXY) value="${http_proxy}" ;;
      HTTPS_PROXY) value="${https_proxy}" ;;
      NO_PROXY) value="${no_proxy}" ;;
    esac
    [[ -n "${value}" ]] || continue
    _BUILDAH_BUD_ARGS+=(--build-arg "${name}=${value}")
    _BUILDAH_BUD_ARGS+=(--build-arg "${name,,}=${value}")
  done
}

prepare_build_proxy() {
  add_build_proxy_args \
    "${BUILD_HTTP_PROXY}" "${BUILD_HTTPS_PROXY}" "${BUILD_NO_PROXY}"
}

prepare_build_pip_config() {
  [[ -n "${BUILD_PIP_CONFIG_FILE}" ]] || return 0
  if [[ "${LOCAL_PACKAGE_CACHE}" == "true" ]]; then
    echo "ERROR: Local package cache and BUILD_PIP_CONFIG_FILE cannot be combined" >&2
    return 1
  fi
  if [[ ! -f "${BUILD_PIP_CONFIG_FILE}" || \
        ! -r "${BUILD_PIP_CONFIG_FILE}" ]]; then
    echo "ERROR: Build pip configuration is not readable: ${BUILD_PIP_CONFIG_FILE}" >&2
    return 1
  fi
  _BUILDAH_BUD_ARGS+=(
    --volume "${BUILD_PIP_CONFIG_FILE}:/etc/pip.conf:ro,z"
  )
  echo "--- Using build pip configuration: ${BUILD_PIP_CONFIG_FILE} ---"
}

prepare_local_package_cache() {
  [[ "${LOCAL_PACKAGE_CACHE}" == "true" ]] || return 0

  if [[ -n "${BUILD_HTTP_PROXY}${BUILD_HTTPS_PROXY}${BUILD_NO_PROXY}" ]]; then
    echo "ERROR: Local package cache and build proxy settings cannot be combined" >&2
    return 1
  fi

  if ! command -v curl >/dev/null; then
    echo "ERROR: curl is required when LOCAL_PACKAGE_CACHE=true" >&2
    return 1
  fi

  if ! curl -fsS --max-time 5 -o /dev/null "${LOCAL_PYPI_HEALTH_URL}"; then
    echo "ERROR: Proxpi cache is unavailable at ${LOCAL_PYPI_HEALTH_URL}" >&2
    echo "       Start tools/local-package-cache/compose.yaml or disable LOCAL_PACKAGE_CACHE." >&2
    return 1
  fi

  local rpm_health_target="http://mirror.stream.centos.org/10-stream/AppStream/x86_64/os/repodata/repomd.xml"
  if ! curl -fsS --max-time 15 --proxy "${LOCAL_RPM_HEALTH_URL}" \
    -o /dev/null "${rpm_health_target}"; then
    echo "ERROR: Squid cache is unavailable at ${LOCAL_RPM_HEALTH_URL}" >&2
    echo "       Start tools/local-package-cache/compose.yaml or disable LOCAL_PACKAGE_CACHE." >&2
    return 1
  fi

  local cache_dir="${REPO_ROOT}/.tmp/local-package-cache"
  local pip_config="${cache_dir}/pip.conf"
  mkdir -p "${cache_dir}"
  cat > "${pip_config}" <<EOF
[global]
index-url = ${LOCAL_PYPI_INDEX_URL}
trusted-host = ${LOCAL_PYPI_TRUSTED_HOST}
EOF

  local cache_no_proxy="host.containers.internal,localhost,127.0.0.1"
  [[ -n "${NO_PROXY:-}" ]] && cache_no_proxy+=",${NO_PROXY}"
  _BUILDAH_BUD_ARGS+=(--volume "${pip_config}:/etc/pip.conf:ro,z")
  add_build_proxy_args "${LOCAL_RPM_PROXY}" "" "${cache_no_proxy}"
  echo "--- Using local package caches: Proxpi and Squid ---"
}

buildah_bud() {
  buildah bud "${_BUILDAH_BUD_ARGS[@]}" "$@"
}

# Ensure constraints file exists for a project.
# Looks for an "upper-constraints" entry in the project's sources.txt
# for the current stream and fetches the file at the pinned hash.
ensure_project_constraints() {
  local project="$1"
  local stream="$2"
  local constraints_file="${CONTAINERS_DIR}/${project}/${UPSTREAM_CONSTRAINTS}.${stream}"

  if [[ -f "${constraints_file}" ]]; then
    return
  fi

  # Look for upper-constraints entry in project-level sources.txt
  local project_sources="${CONTAINERS_DIR}/${project}/sources.txt"
  if [[ -f "${project_sources}" ]]; then
    while IFS=' ' read -r entry_stream name url branch pinned_hash _version; do
      [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
      [[ "${entry_stream}" != "${stream}" ]] && continue
      if [[ "${name}" == "upper-constraints" ]]; then
        echo "--- Fetching ${UPSTREAM_CONSTRAINTS}.${stream} for ${project} from ${url} at ${pinned_hash} ---"
        extract_source_file "${url}" "${pinned_hash}" \
          upper-constraints.txt "${constraints_file}"
        return
      fi
    done < "${project_sources}"
  fi

  echo "ERROR: No constraints file at ${constraints_file}" >&2
  echo "       Add an 'upper-constraints' entry to containers/${project}/sources.txt for stream '${stream}'," >&2
  echo "       or place the file manually." >&2
  return 1
}

# A sources.txt may pin a non-Python source tree without using OpenStack's
# Python constraints (for example, the Goose CLI).  Such projects do not need
# constraints or generated lockfiles.
project_has_constraints() {
  local project="$1"
  local stream="$2"
  local project_sources="${CONTAINERS_DIR}/${project}/sources.txt"

  [[ -f "${project_sources}" ]] || return 1

  local entry_stream name _rest
  while IFS=' ' read -r entry_stream name _rest; do
    [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
    [[ "${entry_stream}" == "${stream}" && "${name}" == "upper-constraints" ]] && return 0
  done < "${project_sources}"

  return 1
}

# Overwrite upper-constraints.txt.<stream> for a project from either a local
# requirements checkout (REQUIREMENTS_SRC) or the stream's branch tip.
# Unlike ensure_project_constraints, this always refreshes the file and never
# uses the pinned hash. sources.txt is not rewritten.
refresh_project_constraints() {
  local project="$1"
  local stream="$2"
  local project_dir="${CONTAINERS_DIR}/${project}"
  local constraints_file="${project_dir}/${UPSTREAM_CONSTRAINTS}.${stream}"
  local project_sources="${project_dir}/sources.txt"

  if [[ ! -f "${project_sources}" ]]; then
    echo "--- Skipping constraints refresh for ${project} (no sources.txt) ---"
    return
  fi

  if [[ -n "${REQUIREMENTS_SRC}" ]]; then
    local src_uc="${REQUIREMENTS_SRC}/upper-constraints.txt"
    if [[ ! -f "${src_uc}" ]]; then
      echo "ERROR: REQUIREMENTS_SRC=${REQUIREMENTS_SRC} has no upper-constraints.txt" >&2
      return 1
    fi
    echo "--- Copying ${UPSTREAM_CONSTRAINTS}.${stream} for ${project} from REQUIREMENTS_SRC ---"
    cp "${src_uc}" "${constraints_file}"
    return
  fi

  while IFS=' ' read -r entry_stream name url branch pinned_hash _version; do
    [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
    [[ "${entry_stream}" != "${stream}" ]] && continue
    if [[ "${name}" == "upper-constraints" ]]; then
      echo "--- Fetching ${UPSTREAM_CONSTRAINTS}.${stream} for ${project} from ${url} at ${branch} tip ---"
      resolve_and_extract_source_file "${url}" "${branch}" \
        upper-constraints.txt "${constraints_file}" || return 1
      local tip_hash="${_SOURCE_CACHE_COMMIT_RESULT}"
      echo "  upper-constraints: using ${tip_hash} (${branch} tip; pin ${pinned_hash} unchanged)"
      return
    fi
  done < "${project_sources}"

  echo "ERROR: No upper-constraints entry in ${project_sources} for stream '${stream}'" >&2
  return 1
}

# Fetch extra HTTP artifacts listed in artifacts.txt into the image directory.
# Format: <filename> <sha256> <url>
ensure_artifacts() {
  local dir_name="$1"
  local artifacts_file="${CONTAINERS_DIR}/${dir_name}/artifacts.txt"
  [[ -f "${artifacts_file}" ]] || return 0

  if ! command -v curl >/dev/null; then
    echo "ERROR: curl is required to fetch artifacts from ${artifacts_file}" >&2
    return 1
  fi

  local dest_dir
  dest_dir="$(dirname "${artifacts_file}")"
  while IFS=' ' read -r filename sha256 url; do
    [[ -z "${filename}" || "${filename}" == \#* ]] && continue
    local dest="${dest_dir}/${filename}"
    local actual=""
    if [[ -f "${dest}" ]]; then
      actual="$(sha256sum "${dest}" | awk '{print $1}')"
      if [[ "${actual}" == "${sha256}" ]]; then
        echo "--- Artifact ${filename} already present ---"
        continue
      fi
      echo "--- Artifact ${filename} checksum mismatch, re-fetching ---"
      rm -f "${dest}"
    fi
    echo "--- Fetching ${filename} ---"
    curl -fsSL -o "${dest}" "${url}"
    actual="$(sha256sum "${dest}" | awk '{print $1}')"
    if [[ "${actual}" != "${sha256}" ]]; then
      echo "ERROR: checksum mismatch for ${filename}" >&2
      echo "       expected ${sha256}" >&2
      echo "       got      ${actual}" >&2
      rm -f "${dest}"
      return 1
    fi
  done < "${artifacts_file}"
}

# Clone a repo at a specific commit hash if not already present.
# Default is a shallow pin (--depth 1). FULL_CLONE fetches full history.
# If the server rejects a SHA want, falls back to a full clone.
# Args: <dest_dir> <url> <pinned_hash>
clone_at_hash() {
  local dest="$1"
  local url="$2"
  local pinned_hash="$3"

  if [[ -d "${dest}" ]]; then
    return
  fi

  if [[ "${SOURCE_CACHE}" == "true" ]]; then
    materialize_cached_source "${dest}" "${url}" "${pinned_hash}"
    return
  fi

  mkdir -p "$(dirname "${dest}")"
  echo "--- Cloning ${url} at ${pinned_hash} into ${dest} ---"

  if [[ -z "${FULL_CLONE}" ]] && _clone_shallow_pin "${dest}" "${url}" "${pinned_hash}"; then
    _AUTO_CLONED["${dest}"]=1
    return
  fi

  rm -rf "${dest}"
  if [[ -z "${FULL_CLONE}" ]]; then
    echo "--- Shallow fetch failed for ${url} at ${pinned_hash}; cloning full history ---"
  fi
  git clone "${url}" "${dest}"
  _AUTO_CLONED["${dest}"]=1
  git -C "${dest}" checkout --detach "${pinned_hash}"
}

# Walk project- and image-level sources.txt entries for dir_name/stream.
# Calls callback with: <dest_dir> <url> <pinned_hash> <project>
_for_each_source() {
  local dir_name="$1"
  local stream="$2"
  local callback="$3"
  local project="${dir_name%%/*}"

  local project_sources="${CONTAINERS_DIR}/${project}/sources.txt"
  if [[ -f "${project_sources}" ]]; then
    local project_src_dir="${CONTAINERS_DIR}/${project}/src"
    while IFS=' ' read -r entry_stream name url branch pinned_hash _version; do
      [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
      [[ "${entry_stream}" != "${stream}" ]] && continue
      [[ "${name}" == "upper-constraints" ]] && continue
      "${callback}" "${project_src_dir}/${name}" "${url}" "${pinned_hash}" "${project}"
    done < "${project_sources}"
  fi

  if [[ "${dir_name}" == */* ]]; then
    local image_sources="${CONTAINERS_DIR}/${dir_name}/sources.txt"
    if [[ -f "${image_sources}" ]]; then
      local image_src_dir="${CONTAINERS_DIR}/${dir_name}/src"
        while IFS=' ' read -r entry_stream name url branch pinned_hash _version; do
          [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
          [[ "${entry_stream}" != "${stream}" ]] && continue
          [[ "${name}" == "upper-constraints" ]] && continue
          "${callback}" "${image_src_dir}/${name}" "${url}" "${pinned_hash}" "${project}"
        done < "${image_sources}"
    fi
  fi
}

_ensure_one_source() {
  clone_at_hash "$1" "$2" "$3"
  apply_requirement_exclusions "$4" "$1"
}

_collect_clone_job() {
  local dest="$1"
  local url="$2"
  local pinned_hash="$3"
  local project="$4"
  [[ -n "${_clone_seen[${dest}]:-}" ]] && return
  _clone_seen["${dest}"]=1
  _clone_dests+=("${dest}")
  _clone_urls+=("${url}")
  _clone_hashes+=("${pinned_hash}")
  _clone_projects+=("${project}")
}

# Clone unique missing sources for resolved image targets in parallel.
# Existing dests (local or Zuul-staged) are left in place. Parent records
# _AUTO_CLONED before spawning so cleanup still runs after worker subshells.
# Args: <image> [<image> ...] <stream>
preclone_sources_for_targets() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  if [[ ${#targets_args[@]} -eq 0 ]]; then
    return
  fi

  if [[ ! "${PARALLEL}" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: PARALLEL must be a positive integer" >&2
    return 1
  fi

  _clone_dests=()
  _clone_urls=()
  _clone_hashes=()
  _clone_projects=()
  declare -A _clone_seen=()

  local img
  for img in "${targets_args[@]}"; do
    _for_each_source "${img}" "${stream}" _collect_clone_job
  done

  local n="${#_clone_dests[@]}"
  if [[ "${n}" -eq 0 ]]; then
    return
  fi

  local missing=0
  local i dest url hash
  for i in "${!_clone_dests[@]}"; do
    dest="${_clone_dests[i]}"
    [[ -d "${dest}" ]] || missing=$((missing + 1))
  done

  if [[ "${missing}" -gt 0 ]]; then
    echo "--- Cloning ${missing} unique sources (max ${PARALLEL} parallel) ---"
  fi
  local _cl_fail=0
  local _cl_running=0
  declare -A _cl_pids=()

  for i in "${!_clone_dests[@]}"; do
    dest="${_clone_dests[i]}"
    url="${_clone_urls[i]}"
    hash="${_clone_hashes[i]}"
    [[ -d "${dest}" ]] && continue

    while [[ ${_cl_running} -ge ${PARALLEL} ]]; do
      local _cl_finished=""
      if wait -n -p _cl_finished "${!_cl_pids[@]}"; then
        unset '_cl_pids['"${_cl_finished}"']'
        ((_cl_running--)) || true
      else
        _cl_fail=1
        [[ -n "${_cl_finished}" ]] && unset '_cl_pids['"${_cl_finished}"']'
        break 2
      fi
    done

    mkdir -p "$(dirname "${dest}")"
    _AUTO_CLONED["${dest}"]=1
    (
      clone_at_hash "${dest}" "${url}" "${hash}"
    ) &
    _cl_pids[$!]=1
    ((_cl_running++)) || true
  done

  if [[ ${_cl_fail} -eq 0 ]]; then
    while [[ ${_cl_running} -gt 0 ]]; do
      local _cl_finished=""
      if wait -n -p _cl_finished "${!_cl_pids[@]}"; then
        unset '_cl_pids['"${_cl_finished}"']'
        ((_cl_running--)) || true
      else
        _cl_fail=1
        [[ -n "${_cl_finished}" ]] && unset '_cl_pids['"${_cl_finished}"']'
        break
      fi
    done
  fi

  if [[ ${_cl_fail} -eq 1 ]]; then
    echo "ERROR: A source clone failed; stopping remaining clones" >&2
    local _cl_pid
    for _cl_pid in "${!_cl_pids[@]}"; do
      kill "${_cl_pid}" 2>/dev/null || true
    done
    wait 2>/dev/null || true
    return 1
  fi

  for i in "${!_clone_dests[@]}"; do
    apply_requirement_exclusions "${_clone_projects[i]}" "${_clone_dests[i]}"
  done
}

# Process sources.txt files for a stream.
# Project-level sources → containers/<project>/src/<name>/
# Image-level sources → containers/<project>/<image>/src/<name>/
# sources.txt format: <stream> <name> <repo-url> <branch-to-follow> <pinned-hash> <version>
ensure_sources_for_stream() {
  local dir_name="$1"
  local stream="$2"
  _for_each_source "${dir_name}" "${stream}" _ensure_one_source
}

# Strip excluded runtime requirements from a cloned source tree.
# Mirrors the distgit spec's %prep exclusion (e.g. the RDO ceilometer spec drops
# awscurl via `sed -i /^awscurl.*/d requirements.txt`). Reads
# containers/<project>/excluded-requirements.txt (one package name per line;
# '#' comments and blank lines ignored) and deletes matching lines from the
# source's requirements.txt. Applied at clone time so the exclusion feeds both
# the generated lockfile (pip-compile input) and the service wheel's metadata.
# Idempotent: safe to re-run against an already-processed clone.
apply_requirement_exclusions() {
  local project="$1"
  local src_dir="$2"
  local exclude_file="${CONTAINERS_DIR}/${project}/excluded-requirements.txt"
  local req_file="${src_dir}/requirements.txt"

  [[ -f "${exclude_file}" && -f "${req_file}" ]] || return 0

  local pkg
  sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "${exclude_file}" | \
  while IFS= read -r pkg; do
    echo "--- Excluding requirement '${pkg}' from ${req_file##*/} in ${src_dir} ---"
    # Match the package at the start of a line, followed by a version
    # specifier, extra, marker, whitespace, comment, or end-of-line, so a
    # prefix like 'awscurl-foo' is not removed by mistake. Case-insensitive.
    sed -i -E "/^${pkg}([[:space:]<>=!~;,#[]|\$)/Id" "${req_file}"
  done
}

# Return the persistent Cargo cache for an image. Keeping all Cargo state below
# .tmp makes it easy to discard without adding cache directories to containers/.
cargo_cache_dir() {
  local dir_name="$1"
  echo "${REPO_ROOT}/.tmp/cargo-home/${dir_name}"
}

# Populate the persistent Cargo cache from the pinned source checkout.
# Cargo.lock pins its contents.
prefetch_cargo() {
  local targets
  targets=($(resolve_targets "$@"))

  if ! command -v cargo >/dev/null; then
    echo "ERROR: cargo is required for prefetch-cargo." >&2
    return 1
  fi

  local dir_name project source_dir cache_dir patches_dir
  for dir_name in "${targets[@]}"; do
    project="$(project_name "${dir_name}")"
    if [[ -z "${project}" ]]; then
      echo "ERROR: prefetch-cargo only supports project image targets." >&2
      return 1
    fi

    source_dir="${CONTAINERS_DIR}/${project}/src/${project}"
    cache_dir="$(cargo_cache_dir "${dir_name}")"
    ensure_sources_for_stream "${dir_name}" "${STREAM}"

    if [[ ! -f "${source_dir}/Cargo.toml" ]]; then
      echo "ERROR: ${dir_name} has no Cargo.toml at ${source_dir}." >&2
      return 1
    fi

    mkdir -p "${cache_dir}"
    # Custom goose patches live in a sibling goose-patches source (see
    # containers/goose/sources.txt); its scripts are the same ones the
    # Containerfile runs, so the prefetched cache matches the container build.
    patches_dir="${CONTAINERS_DIR}/${project}/src/${project}-patches"
    if [[ -f "${patches_dir}/apply-source-patches.sh" ]]; then
      "${patches_dir}/apply-source-patches.sh" "${source_dir}"
    fi

    echo "--- Fetching locked Cargo dependencies for ${dir_name} into ${cache_dir} ---"
    CARGO_HOME="${cache_dir}" cargo fetch --locked --manifest-path "${source_dir}/Cargo.toml"

    # cargo-auditable is installed into the same cache so hermetic
    # (CARGO_NET_OFFLINE=true) builds can embed the dependency manifest
    # without network access. Delete the cache to upgrade it.
    if [[ ! -x "${cache_dir}/bin/cargo-auditable" ]]; then
      echo "--- Installing cargo-auditable into ${cache_dir} ---"
      CARGO_HOME="${cache_dir}" cargo install --locked cargo-auditable
    fi

    # Apply crate patches to the prefetched registry sources (offline builds
    # need the patched crate content in the mounted cache).
    if [[ -f "${patches_dir}/apply-crate-patches.sh" ]]; then
      echo "--- Applying crate patches to ${cache_dir} ---"
      "${patches_dir}/apply-crate-patches.sh" "${cache_dir}"
    fi
  done
}
# Build a single image
build_image() {
  local dir_name="$1"
  local full_tag
  full_tag="$(image_tag "${dir_name}")"
  local project
  project="$(project_name "${dir_name}")"

  echo "=== Building ${full_tag} ==="

  ensure_artifacts "${dir_name}"

  # openstack-base image: no service source, build context is its own directory
  if [[ -z "${project}" ]]; then
    local base_constraints="${CONSTRAINTS_FILE}.${STREAM}"
    local base_lock="${CONTAINERS_DIR}/${dir_name}/${base_constraints}"
    if [[ ! -f "${base_lock}" ]]; then
      ensure_project_constraints "${dir_name}" "${STREAM}"
      base_constraints="${UPSTREAM_CONSTRAINTS}.${STREAM}"
    fi
    buildah_bud \
      $(image_tag_args "${dir_name}") \
      $(image_label_args) \
      "${BUILD_FLAGS_ARRAY[@]}" \
      --build-arg "CONSTRAINTS_FILE=${base_constraints}" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      ${PIP_NO_BINARY:+--build-arg "PIP_NO_BINARY=${PIP_NO_BINARY}"} \
      -f "${CONTAINERS_DIR}/${dir_name}/Containerfile" \
      "${CONTAINERS_DIR}/${dir_name}/"
    return
  fi

  # Ensure stream is set for service images
  if [[ -z "${STREAM}" ]]; then
    echo "ERROR: STREAM is required for building service images." >&2
    echo "       Example: STREAM=master ./build.sh build ${dir_name}" >&2
    return 1
  fi

  # Pure RPM project: no sources to clone, no constraints needed
  if [[ ! -f "${CONTAINERS_DIR}/${project}/sources.txt" ]]; then
    local base_args=()
    if [[ "${dir_name}" == "edpm/edpm-bootc" ]]; then
      base_args=(--build-arg "EDPM_BOOTC_BASE_IMAGE=${EDPM_BOOTC_BASE_IMAGE:-$(image_tag edpm/edpm-bootc-base)}")
    fi
    buildah_bud \
      $(image_tag_args "${dir_name}") \
      $(image_label_args) \
      "${BUILD_FLAGS_ARRAY[@]}" \
      --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
      "${base_args[@]}" \
      -f "${CONTAINERS_DIR}/${dir_name}/Containerfile" \
      "${CONTAINERS_DIR}/${project}/"
    return
  fi

  # Clone sources for this stream
  ensure_sources_for_stream "${dir_name}" "${STREAM}"

  # Verify the main source directory exists only when the project declares
  # non-upper-constraints source repos in sources.txt.  Pure PyPI projects
  # (e.g. python-openstackclient) list only upper-constraints and install
  # everything via pip, so they have no cloned source tree and skip this check.
  local has_service_sources=0
  local project_sources_file="${CONTAINERS_DIR}/${project}/sources.txt"
  if [[ -f "${project_sources_file}" ]]; then
    while IFS=' ' read -r source_stream source_name source_rest; do
      [[ -z "${source_stream}" || "${source_stream}" == \#* ]] && continue
      [[ "${source_stream}" != "${STREAM}" ]] && continue
      [[ "${source_name}" == "upper-constraints" ]] && continue
      has_service_sources=1
      break
    done < "${project_sources_file}"
  fi
  if [[ "${has_service_sources}" -eq 1 ]]; then
    local sources_dir="${CONTAINERS_DIR}/${project}/src"
    local src="${sources_dir}/${project}"
    if [[ ! -d "${src}" ]]; then
      echo "ERROR: Main source not found at ${src}" >&2
      echo "       Ensure ${project} is listed in sources.txt for stream '${STREAM}'" >&2
      return 1
    fi
  fi

  # Rust builds use a persistent host cache mounted only for Containerfile RUN
  # steps. The Containerfile also works without build.sh, in which case Cargo
  # creates and populates /cargo inside the build stage normally.
  local cargo_volume_arg=()
  if [[ -f "${CONTAINERS_DIR}/${project}/src/${project}/Cargo.toml" ]]; then
    local cargo_cache
    cargo_cache="$(cargo_cache_dir "${dir_name}")"
    mkdir -p "${cargo_cache}"
    cargo_volume_arg=(--volume "${cargo_cache}:/cargo:rw,z")
  fi

  # Python projects use a lockfile (or the upstream constraints fallback).
  # Source-only projects need neither and receive no CONSTRAINTS_FILE argument.
  local build_constraints="${CONSTRAINTS_FILE}.${STREAM}"
  local lock_file="${CONTAINERS_DIR}/${project}/${build_constraints}"
  local constraint_arg=()
  if [[ -f "${lock_file}" ]]; then
    constraint_arg=(--build-arg "CONSTRAINTS_FILE=${build_constraints}")
  elif project_has_constraints "${project}" "${STREAM}"; then
    ensure_project_constraints "${project}" "${STREAM}"
    build_constraints="${UPSTREAM_CONSTRAINTS}.${STREAM}"
    constraint_arg=(--build-arg "CONSTRAINTS_FILE=${build_constraints}")
  fi

  buildah_bud \
    $(image_tag_args "${dir_name}") \
    $(image_label_args) \
    "${constraint_arg[@]}" \
    "${BUILD_FLAGS_ARRAY[@]}" \
    --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
    ${PIP_NO_BINARY:+--build-arg "PIP_NO_BINARY=${PIP_NO_BINARY}"} \
    "${cargo_volume_arg[@]}" \
    --build-arg "CARGO_NET_OFFLINE=${CARGO_NET_OFFLINE}" \
    --build-arg "PBR_VERSION_FROM_GIT=${PBR_VERSION_FROM_GIT}" \
    --build-arg "SOURCE_VERSION_STREAM=${STREAM}" \
    -f "${CONTAINERS_DIR}/${dir_name}/Containerfile" \
    "${CONTAINERS_DIR}/${project}/"
}

# Build the intermediate image once, before any EDPM bootc host image that uses it.
# An explicit base target still builds locally when the host image uses an override.
prepare_edpm_bootc_base() {
  local target
  local build_base=0
  for target in "$@"; do
    case "${target}" in
      edpm/edpm-bootc-base)
        build_base=1
        ;;
      edpm/edpm-bootc)
        if [[ -z "${EDPM_BOOTC_BASE_IMAGE:-}" ]]; then
          build_base=1
        fi
        ;;
    esac
  done
  if [[ "${build_base}" == 1 ]]; then
    build_image edpm/edpm-bootc-base
  fi
}

# Check that all tags of an image exist locally
verify_image_exists() {
  local dir_name="$1"
  local name
  name="$(image_name "${dir_name}")"
  local missing=()

  IFS=',' read -ra tags <<< "${TAG}"
  for t in "${tags[@]}"; do
    local full_tag="${REGISTRY}/${NAMESPACE}/${name}:${t}"
    if ! buildah inspect "${full_tag}" &>/dev/null; then
      missing+=("${full_tag}")
    fi
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "ERROR: The following image tags do not exist locally:" >&2
    for m in "${missing[@]}"; do
      echo "  ${m}" >&2
    done
    return 1
  fi
}

# Push all tags of a single image
push_image() {
  local dir_name="$1"
  local name
  name="$(image_name "${dir_name}")"

  IFS=',' read -ra tags <<< "${TAG}"
  local registry_args=()
  [[ -n "${REGISTRY_AUTH_FILE}" ]] && \
    registry_args+=(--authfile "${REGISTRY_AUTH_FILE}")
  [[ -n "${REGISTRY_CERT_DIR}" ]] && \
    registry_args+=(--cert-dir "${REGISTRY_CERT_DIR}")

  for t in "${tags[@]}"; do
    local full_tag="${REGISTRY}/${NAMESPACE}/${name}:${t}"
    echo "=== Pushing ${full_tag} ==="
    buildah push "${registry_args[@]}" "${full_tag}"
  done
}

# Print the exact image references produced for a target.
target_refs() {
  local dir_name
  local name
  local tag
  local -a tags
  resolve_targets_array "$@" || return 1
  for dir_name in "${_RESOLVED_TARGETS[@]}"; do
    name="$(image_name "${dir_name}")"
    IFS=',' read -ra tags <<< "${TAG}"
    for tag in "${tags[@]}"; do
      echo "${REGISTRY}/${NAMESPACE}/${name}:${tag}"
    done
  done
}

# List all images
list_images() {
  echo "Container images:"
  for dir_name in $(discover_images); do
    local full_tag
    full_tag="$(image_tag "${dir_name}")"
    local project
    project="$(project_name "${dir_name}")"
    if [[ -n "${project}" ]]; then
      echo "  ${dir_name} → ${full_tag}  (project: ${project})"
    else
      echo "  ${dir_name} → ${full_tag}"
    fi
  done
  if [[ -n "${STREAM}" ]]; then
    echo ""
    echo "Stream: ${STREAM}"
  fi
}

# Resolve one or more image expressions in their requested order. A
# comma-separated expression is an explicit ordered union. Separate
# positional targets preserve the upstream multi-target behavior.
# The caller is responsible for including "base" if needed.
resolve_targets() {
  local all_images
  all_images=($(discover_images))
  local -a resolved=()
  local expression item image item_images
  declare -A seen=()

  for expression in "$@"; do
    if [[ "${expression}" == "all" ]]; then
      echo "${all_images[@]}"
      return
    fi

    if [[ "${expression}" == *,* ]]; then
      local -a requested
      IFS=',' read -ra requested <<< "${expression}"
      for item in "${requested[@]}"; do
        if [[ -z "${item}" || "${item}" != "${item//[[:space:]]/}" ]]; then
          echo "ERROR: Invalid empty or whitespace-containing target '${item}'" >&2
          return 1
        fi
        if ! item_images=$(resolve_targets "${item}"); then
          return 1
        fi
        for image in ${item_images}; do
          if [[ -z "${seen[${image}]:-}" ]]; then
            resolved+=("${image}")
            seen["${image}"]=1
          fi
        done
      done
      continue
    fi

    local found=0
    for image in "${all_images[@]}"; do
      if [[ "${image}" == "${expression}" ]]; then
        if [[ -z "${seen[${image}]:-}" ]]; then
          resolved+=("${image}")
          seen["${image}"]=1
        fi
        found=1
        break
      fi
    done
    [[ ${found} -eq 1 ]] && continue

    for image in "${all_images[@]}"; do
      if [[ "${image}" == "${expression}/"* ]]; then
        if [[ -z "${seen[${image}]:-}" ]]; then
          resolved+=("${image}")
          seen["${image}"]=1
        fi
        found=1
      fi
    done
    [[ ${found} -eq 1 ]] && continue

    echo "ERROR: Unknown image or project '${expression}'" >&2
    echo "Available images:" >&2
    for image in "${all_images[@]}"; do
      echo "  ${image}" >&2
    done
    return 1
  done

  if [[ ${#resolved[@]} -eq 0 ]]; then
    echo "ERROR: Explicit target selection is empty" >&2
    return 1
  fi
  echo "${resolved[@]}"
}

# Resolve an expression without losing failures in command substitutions.
declare -a _RESOLVED_TARGETS=()
resolve_targets_array() {
  local output
  if ! output=$(resolve_targets "$@"); then
    return 1
  fi
  _RESOLVED_TARGETS=(${output})
}

# Given a project URL, Zuul canonical name (host/org/repo), or sources.txt
# path (org/repo), find all images whose sources.txt references it.
# Prints matching image targets, one per line.
# Used by the content provider to implement `s2i_ci_images: auto`.
# Args: <project-url-or-suffix> [stream]
auto_detect() {
  local needle="$1"
  local stream="${2:-}"
  local matches=()

  if [[ -z "${needle}" ]]; then
    echo "ERROR: auto-detect requires a project URL or suffix" >&2
    return 1
  fi

  for sources_file in "${CONTAINERS_DIR}"/*/sources.txt \
                       "${CONTAINERS_DIR}"/*/*/sources.txt; do
    [[ -f "${sources_file}" ]] || continue

    while IFS=' ' read -r entry_stream name url _branch _hash _version; do
      [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
      [[ "${name}" == "upper-constraints" ]] && continue
      [[ -n "${stream}" && "${entry_stream}" != "${stream}" ]] && continue

      local url_host_path="${url#*://}"      # remove scheme
      url_host_path="${url_host_path%.git}"  # remove .git suffix
      local url_path="${url_host_path#*/}"   # remove hostname
      if [[ "${url_path}" == "${needle}" || "${url_host_path}" == "${needle}" || "${url}" == "${needle}" || "${url%.git}" == "${needle}" ]]; then
        local rel="${sources_file#"${CONTAINERS_DIR}"/}"
        rel="${rel%/sources.txt}"

        if [[ "${rel}" == */* ]]; then
          # Image-level sources.txt (e.g. octavia/octavia-api/sources.txt)
          # Only add this specific image, not all siblings.
          local already=0
          for m in "${matches[@]+"${matches[@]}"}"; do
            [[ "${m}" == "${rel}" ]] && already=1 && break
          done
          [[ ${already} -eq 0 ]] && matches+=("${rel}")
        else
          # Project-level sources.txt (e.g. octavia/sources.txt)
          # Add all images under the project.
          local project="${rel}"
          for img in $(discover_images); do
            if [[ "${img}" == "${project}/"* ]] || [[ "${img}" == "${project}" ]]; then
              local already=0
              for m in "${matches[@]+"${matches[@]}"}"; do
                [[ "${m}" == "${img}" ]] && already=1 && break
              done
              [[ ${already} -eq 0 ]] && matches+=("${img}")
            fi
          done
        fi
      fi
    done < "${sources_file}"
  done

  if [[ ${#matches[@]} -eq 0 ]]; then
    echo "ERROR: no images reference '${needle}'" >&2
    return 1
  fi

  printf '%s\n' "${matches[@]}"
}

# List source dependencies for an image target.
# Outputs pipe-delimited records: name|canonical_project|url|dest_dir
# Used by Ansible playbooks to stage Zuul sources without re-parsing
# sources.txt themselves (build.sh is the single source of truth).
# Args: <image-target> [stream]
list_sources() {
  local target="$1"
  local stream="${2:-${STREAM:-}}"
  local project="${target%%/*}"

  if [[ -z "${target}" ]]; then
    echo "ERROR: list-sources requires an image target" >&2
    return 1
  fi

  local sources_files=()
  if [[ "${target}" == "base" ]]; then
    [[ -f "${CONTAINERS_DIR}/base/sources.txt" ]] && \
      sources_files+=("${CONTAINERS_DIR}/base/sources.txt")
  elif [[ "${target}" == */* ]]; then
    # Image-level target (e.g. octavia/octavia-api): project + image sources
    [[ -f "${CONTAINERS_DIR}/${project}/sources.txt" ]] && \
      sources_files+=("${CONTAINERS_DIR}/${project}/sources.txt")
    [[ -f "${CONTAINERS_DIR}/${target}/sources.txt" ]] && \
      sources_files+=("${CONTAINERS_DIR}/${target}/sources.txt")
  else
    # Project-level target (e.g. octavia): project + all image-level sources
    [[ -f "${CONTAINERS_DIR}/${project}/sources.txt" ]] && \
      sources_files+=("${CONTAINERS_DIR}/${project}/sources.txt")
    for sub_sources in "${CONTAINERS_DIR}/${project}"/*/sources.txt; do
      [[ -f "${sub_sources}" ]] && \
        sources_files+=("${sub_sources}")
    done
  fi

  declare -A _seen_sources=()
  for sources_file in "${sources_files[@]}"; do
    while IFS=' ' read -r entry_stream name url _branch _hash _version; do
      [[ -z "${entry_stream}" || "${entry_stream}" == \#* ]] && continue
      [[ "${name}" == "upper-constraints" ]] && continue
      [[ -n "${stream}" && "${entry_stream}" != "${stream}" ]] && continue
      [[ -n "${_seen_sources[${name}]:-}" ]] && continue
      _seen_sources["${name}"]=1

      local url_path="${url#*://}"
      url_path="${url_path#*/}"
      url_path="${url_path%.git}"

      local dest_dir
      dest_dir="$(dirname "${sources_file}")/src/${name}"

      echo "${name}|${url_path}|${url}|${dest_dir}"
    done < "${sources_file}"
  done
}
# Clone a repo at a branch tip (or tag) and store the resolved commit hash
# in _CLONE_RESULT.  Must NOT be called via command substitution ($(...))
# because _AUTO_CLONED assignments would be lost in the subshell.
# Resolves the tip with git ls-remote, then clone_at_hash (shallow pin).
# Falls back to a full clone --branch if ls-remote cannot resolve the ref.
# If the destination already exists, use it as-is (same policy as clone_at_hash).
# Args: <dest_dir> <url> <branch>
clone_at_branch() {
  local dest="$1"
  local url="$2"
  local branch="$3"
  local sha=""

  if [[ -d "${dest}" ]]; then
    echo "--- Using existing source: ${dest} ---"
    _CLONE_RESULT=$(git -C "${dest}" rev-parse HEAD)
    return
  fi

  if [[ "${SOURCE_CACHE}" == "true" ]]; then
    resolve_cached_ref "${url}" "${branch}" || return 1
    _CLONE_RESULT="${_SOURCE_CACHE_COMMIT_RESULT}"
    materialize_cached_source "${dest}" "${url}" "${_CLONE_RESULT}" || return 1
    return
  fi

  if sha=$(_resolve_ref_sha "${url}" "${branch}"); then
    clone_at_hash "${dest}" "${url}" "${sha}"
    _CLONE_RESULT=$(git -C "${dest}" rev-parse HEAD)
    return
  fi

  mkdir -p "$(dirname "${dest}")"
  echo "--- ls-remote failed for ${url} (${branch}); cloning ---"
  if ! git clone --branch "${branch}" "${url}" "${dest}" 2>/dev/null; then
    git clone "${url}" "${dest}" 2>/dev/null
    if ! git -C "${dest}" checkout "${branch}"; then
      echo "ERROR: ref '${branch}' does not exist in ${url}" >&2
      rm -rf "${dest}"
      return 1
    fi
  fi
  _AUTO_CLONED["${dest}"]=1
  _CLONE_RESULT=$(git -C "${dest}" rev-parse HEAD)
}

# Calculate the Python package version for a checked-out source tree.
# Non-Python sources use the explicit "-" sentinel.  The result is stored in
# _SOURCE_VERSION_RESULT so callers do not lose state in a subshell.
calculate_source_version() {
  local src_dir="$1"
  local package_name="$2"

  if [[ ! -f "${src_dir}/pyproject.toml" && ! -f "${src_dir}/setup.cfg" ]]; then
    _SOURCE_VERSION_RESULT="-"
    return 0
  fi

  local version
  if ! version=$(env -u PBR_VERSION python3 \
      "${REPO_ROOT}/tools/source_version.py" \
      "${src_dir}" "${package_name}"); then
    echo "ERROR: Could not calculate package version in ${src_dir}" >&2
    return 1
  fi
  _SOURCE_VERSION_RESULT="${version}"
}

# Update pinned hashes and package versions in a single sources.txt file for
# the given stream. Resolves branch tips with git ls-remote. Service sources
# are cloned at the tip (shallow) so lock generation can read the tree.
# upper-constraints.txt is fetched as a single file, never as a full
# requirements clone.
# Args: <sources_file> <stream> <src_dir> <project_dir>
update_sources_file() {
  local sources_file="$1"
  local stream="$2"
  local src_dir="$3"
  local project_dir="$4"

  if [[ ! -f "${sources_file}" ]]; then
    return
  fi

  local tmp_file
  tmp_file=$(mktemp)
  local updated=0

  while IFS= read -r line; do
    # Preserve comments and blank lines
    if [[ -z "${line}" || "${line}" == \#* ]]; then
      echo "${line}" >> "${tmp_file}"
      continue
    fi

    local entry_stream name url branch pinned_hash pinned_version extra
    read -r entry_stream name url branch pinned_hash pinned_version extra <<< "${line}"
    if [[ -n "${extra:-}" ]]; then
      echo "ERROR: Malformed source entry in ${sources_file}: ${line}" >&2
      rm "${tmp_file}"
      return 1
    fi

    # Only update entries for the requested stream
    if [[ "${entry_stream}" != "${stream}" ]]; then
      echo "${line}" >> "${tmp_file}"
      continue
    fi

    local new_hash new_version
    if [[ "${name}" == "upper-constraints" ]]; then
      new_version="-"
      if [[ -n "${SKIP_HASH_UPDATE}" ]]; then
        new_hash="${pinned_hash}"
        echo "--- Fetching ${UPSTREAM_CONSTRAINTS}.${stream} from ${url} at ${new_hash} ---"
        extract_source_file "${url}" "${new_hash}" upper-constraints.txt \
          "${project_dir}/${UPSTREAM_CONSTRAINTS}.${stream}" || {
          rm "${tmp_file}"
          return 1
        }
      else
        resolve_and_extract_source_file "${url}" "${branch}" \
          upper-constraints.txt \
          "${project_dir}/${UPSTREAM_CONSTRAINTS}.${stream}" || {
          rm "${tmp_file}"
          return 1
        }
        new_hash="${_SOURCE_CACHE_COMMIT_RESULT}"
        echo "--- Fetching ${UPSTREAM_CONSTRAINTS}.${stream} from ${url} at ${new_hash} ---"
      fi
    elif [[ -d "${src_dir}/${name}" ]]; then
      # Pre-existing checkout — use it for dependency generation but retain the
      # pin. Refuse to pair it with metadata calculated from a different commit.
      echo "  ${name}: using pre-existing checkout at ${src_dir}/${name}"
      new_hash="${pinned_hash}"
      local checkout_hash
      checkout_hash=$(git -C "${src_dir}/${name}" rev-parse HEAD 2>/dev/null || true)
      if [[ -n "${checkout_hash}" && "${checkout_hash}" != "${pinned_hash}" ]]; then
        echo "ERROR: ${src_dir}/${name} is at ${checkout_hash}, expected ${pinned_hash}" >&2
        rm "${tmp_file}"
        return 1
      fi
      if ! calculate_source_version "${src_dir}/${name}" "${name}"; then
        rm "${tmp_file}"
        return 1
      fi
      new_version="${_SOURCE_VERSION_RESULT}"
    else
      if ! clone_at_branch "${src_dir}/${name}" "${url}" "${branch}"; then
        rm "${tmp_file}"
        return 1
      fi
      new_hash="${_CLONE_RESULT}"
      # Strip excluded requirements from the freshly-cloned tree so the lockfile
      # generated next by pip-compile omits them. Pre-existing checkouts (handled
      # above) are intentionally left untouched. Mirrors ensure_sources_for_stream.
      apply_requirement_exclusions "$(basename "${project_dir}")" "${src_dir}/${name}"
      if ! calculate_source_version "${src_dir}/${name}" "${name}"; then
        rm "${tmp_file}"
        return 1
      fi
      new_version="${_SOURCE_VERSION_RESULT}"
    fi

    if [[ -z "${new_hash}" ]]; then
      echo "ERROR: Could not resolve ref '${branch}' for ${url}" >&2
      rm "${tmp_file}"
      return 1
    fi

    if [[ "${new_hash}" != "${pinned_hash}" || "${new_version}" != "${pinned_version:-}" ]]; then
      echo "  ${name}: ${pinned_hash:-<empty>} ${pinned_version:-<empty>} → ${new_hash} ${new_version} (${branch})"
      updated=1
    fi
    echo "${entry_stream} ${name} ${url} ${branch} ${new_hash} ${new_version}" >> "${tmp_file}"
  done < "${sources_file}"

  if [[ ${updated} -eq 1 ]]; then
    install -m 644 "${tmp_file}" "${sources_file}"
  else
    echo "  (no changes)"
  fi
  rm "${tmp_file}"
}

# Collect Python package names provided via RPMs from bindeps.txt and
# builddeps.txt across a project and its images.  RPM packages for Python
# modules follow the convention python3-<module>.  Entries may use a plain
# name (python3-cryptography) or a full NVR
# (python3-cryptography-43.0.0-4.el10); version-release is stripped when
# the release segment matches a distro tag (e.g. *.el10).
# Returns normalized pip package names (lowercase, dots/underscores replaced
# with hyphens) one per line.
collect_rpm_python_packages() {
  local project_dir="$1"
  local -A seen

  for depfile in "${project_dir}"/bindeps.txt "${project_dir}"/builddeps.txt; do
    [[ -f "${depfile}" ]] || continue
    while IFS= read -r line; do
      line="${line%%#*}"
      line="${line// /}"
      [[ -z "${line}" ]] && continue
      if [[ "${line}" == python3-* ]]; then
        local pkg="${line#python3-}"
        if [[ "${pkg}" =~ ^(.+)-[^-]+-[0-9]+\.el[0-9]+$ ]]; then
          pkg="${BASH_REMATCH[1]}"
        fi
        pkg=$(echo "${pkg}" | tr '[:upper:]' '[:lower:]' | sed 's/[._]/-/g')
        seen["${pkg}"]=1
      fi
    done < "${depfile}"
  done

  for image_dir in "${project_dir}"/*/; do
    local image
    image=$(basename "${image_dir}")
    [[ "${image}" == "common" || "${image}" == "src" ]] && continue
    [[ ! -f "${image_dir}/Containerfile" ]] && continue

    for depfile in "${image_dir}"/bindeps.txt "${image_dir}"/builddeps.txt; do
      [[ -f "${depfile}" ]] || continue
      while IFS= read -r line; do
        line="${line%%#*}"
        line="${line// /}"
        [[ -z "${line}" ]] && continue
        if [[ "${line}" == python3-* ]]; then
          local pkg="${line#python3-}"
          if [[ "${pkg}" =~ ^(.+)-[^-]+-[0-9]+\.el[0-9]+$ ]]; then
            pkg="${BASH_REMATCH[1]}"
          fi
          pkg=$(echo "${pkg}" | tr '[:upper:]' '[:lower:]' | sed 's/[._]/-/g')
          seen["${pkg}"]=1
        fi
      done < "${depfile}"
    done
  done

  printf '%s\n' "${!seen[@]}"
}

# Remove entries for RPM-provided packages from a pip-compile lockfile.
# Args: <lockfile> <space-separated normalized package names>
filter_lockfile_rpm_packages() {
  local lockfile="$1"
  local exclude_str="$2"

  [[ -z "${exclude_str}" ]] && return

  local tmp
  tmp=$(mktemp)
  awk -v excl="${exclude_str}" '
  BEGIN {
    n = split(excl, arr, " ")
    for (i = 1; i <= n; i++) exclude[arr[i]] = 1
  }
  /^[a-zA-Z]/ {
    pkg = $0
    sub(/[>=<\[;].*/, "", pkg)
    gsub(/^[ \t]+|[ \t]+$/, "", pkg)
    norm = tolower(pkg)
    gsub(/[._]/, "-", norm)
    if (norm in exclude) { skip = 1; next }
    skip = 0; print; next
  }
  /^[ \t]/ { if (!skip) print; next }
  { skip = 0; print }
  ' "${lockfile}" > "${tmp}"
  install -m 644 "${tmp}" "${lockfile}"
  rm "${tmp}"
}

# Remove generator-runtime and package-index details from a lock file.
normalize_generated_lock() {
  local lockfile="$1"
  local tmp
  tmp=$(mktemp)

  awk '
  !seen_package && /^--(index-url|extra-index-url|trusted-host)[[:space:]]/ {
    next
  }
  !seen_package && (/^#/ || /^$/) { next }
  !/^#/ { seen_package = 1 }
  { print }
  ' "${lockfile}" > "${tmp}"
  install -m 644 "${tmp}" "${lockfile}"
  rm "${tmp}"
}

# Collect exact-version pins (pkg==version) from pythondeps.txt and
# pythonbuilddeps.txt across a project and its images. Prints normalized
# package names (lowercase, dots/underscores → hyphens) one per line.
collect_pinned_python_packages() {
  local project_dir="$1"
  local -A seen
  local depfile image_dir image line pkg

  for depfile in pythondeps.txt pythonbuilddeps.txt; do
    [[ -f "${project_dir}/${depfile}" ]] || continue
    while IFS= read -r line; do
      line="${line%%#*}"; line="${line// /}"
      [[ -z "${line}" ]] && continue
      if [[ "${line}" =~ ^([a-zA-Z0-9][a-zA-Z0-9._-]*)(\[.*\])?==.+ ]]; then
        pkg="${BASH_REMATCH[1]}"
        pkg=$(echo "${pkg}" | tr '[:upper:]' '[:lower:]' | sed 's/[._]/-/g')
        seen["${pkg}"]=1
      fi
    done < "${project_dir}/${depfile}"
  done

  for image_dir in "${project_dir}"/*/; do
    image=$(basename "${image_dir}")
    [[ "${image}" == "common" || "${image}" == "src" ]] && continue
    [[ -f "${image_dir}/Containerfile" ]] || continue
    for depfile in pythondeps.txt pythonbuilddeps.txt; do
      [[ -f "${image_dir}/${depfile}" ]] || continue
      while IFS= read -r line; do
        line="${line%%#*}"; line="${line// /}"
        [[ -z "${line}" ]] && continue
        if [[ "${line}" =~ ^([a-zA-Z0-9][a-zA-Z0-9._-]*)(\[.*\])?==.+ ]]; then
          pkg="${BASH_REMATCH[1]}"
          pkg=$(echo "${pkg}" | tr '[:upper:]' '[:lower:]' | sed 's/[._]/-/g')
          seen["${pkg}"]=1
        fi
      done < "${image_dir}/${depfile}"
    done
  done

  printf '%s\n' "${!seen[@]}"
}

# Remove entries for version-pinned packages in pythondeps/pythonbuilddeps
# from a constraints file in place, so those pins take priority in
# pip-compile. The constraints file is a transient working copy
# (re-fetched on each update-sources / sync-locks run).
# Args: <constraints_file> <project_dir>
apply_constraints_overrides() {
  local constraints_file="$1"
  local project_dir="$2"

  local pinned_pkgs
  pinned_pkgs=$(collect_pinned_python_packages "${project_dir}")
  [[ -z "${pinned_pkgs}" ]] && return

  local exclude_str
  exclude_str=$(echo "${pinned_pkgs}" | tr '\n' ' ')
  echo "--- Removing constraints for version-pinned overrides: ${exclude_str}---"

  local tmp
  tmp=$(mktemp)
  awk -v excl="${exclude_str}" '
  BEGIN {
    n = split(excl, arr, " ")
    for (i = 1; i <= n; i++) exclude[arr[i]] = 1
  }
  /^[a-zA-Z]/ {
    pkg = $0
    sub(/[>=<!\[;].*/, "", pkg)
    gsub(/^[ \t]+|[ \t]+$/, "", pkg)
    norm = tolower(pkg)
    gsub(/[._]/, "-", norm)
    if (norm in exclude) next
  }
  { print }
  ' "${constraints_file}" > "${tmp}"
  install -m 644 "${tmp}" "${constraints_file}"
  rm "${tmp}"
}

# Generate a single requirements.lock for a project by running pip-compile
# against requirements.txt from all source packages (project + all images)
# plus pythondeps.txt and pythonbuilddeps.txt from every image,
# constrained by upper-constraints.txt.
# The resulting lockfile pins every transitive dependency and replaces
# upper-constraints.txt as the constraints file used during container builds.
generate_requirements_lock() {
  local project="$1"   # e.g., "watcher"
  local stream="$2"    # e.g., "master"
  local project_dir="${CONTAINERS_DIR}/${project}"
  local constraints_file="${project_dir}/${UPSTREAM_CONSTRAINTS}.${stream}"

  if [[ ! -f "${project_dir}/sources.txt" ]]; then
    echo "--- Skipping lockfile for ${project} (pure RPM project, no sources.txt) ---"
    return
  fi

  if ! project_has_constraints "${project}" "${stream}"; then
    echo "--- Skipping lockfile for ${project} (source-only project, no Python constraints) ---"
    return
  fi

  if [[ ! -f "${constraints_file}" ]]; then
    echo "WARNING: No constraints file at ${constraints_file}, skipping lock for ${project}" >&2
    return
  fi

  # Collect input files using relative paths (from project_dir) so that
  # pip-compile doesn't embed full filesystem paths in the output.
  local input_files=()

  for req in "${project_dir}"/src/*/requirements.txt; do
    [[ -f "${req}" ]] && input_files+=("${req#"${project_dir}"/}")
  done

  # Collect dep files at the project level (used by base container)
  for depfile in pythondeps.txt pythonbuilddeps.txt; do
    if [[ -f "${project_dir}/${depfile}" ]]; then
      input_files+=("${depfile}")
    fi
  done

  # Collect requirements.txt and dep files from all images in the project
  for image_dir in "${project_dir}"/*/; do
    local image=$(basename "${image_dir}")
    [[ "${image}" == "common" || "${image}" == "src" ]] && continue
    [[ ! -f "${image_dir}/Containerfile" ]] && continue

    for req in "${image_dir}"/src/*/requirements.txt; do
      [[ -f "${req}" ]] && input_files+=("${req#"${project_dir}"/}")
    done

    for depfile in pythondeps.txt pythonbuilddeps.txt; do
      if [[ -f "${image_dir}/${depfile}" ]]; then
        input_files+=("${image}/${depfile}")
      fi
    done
  done

  if [[ ${#input_files[@]} -eq 0 ]]; then
    echo "WARNING: No requirements.txt found in source packages, skipping lock for ${project}" >&2
    return
  fi

  local lock_file="${CONSTRAINTS_FILE}.${stream}"

  apply_constraints_overrides "${constraints_file}" "${project_dir}"

  echo "--- Generating ${project_dir}/${lock_file} ---"
  (cd "${project_dir}" && \
    pip-compile --allow-unsafe --no-annotate --strip-extras \
      -c "${UPSTREAM_CONSTRAINTS}.${stream}" \
      -o "${lock_file}" \
      "${input_files[@]}" && \
    normalize_generated_lock "${lock_file}")

  local rpm_pkgs
  rpm_pkgs=$(collect_rpm_python_packages "${project_dir}")
  if [[ -n "${rpm_pkgs}" ]]; then
    local exclude_str
    exclude_str=$(echo "${rpm_pkgs}" | tr '\n' ' ')
    echo "--- Filtering RPM-provided packages from ${lock_file}: ${exclude_str} ---"
    filter_lockfile_rpm_packages "${project_dir}/${lock_file}" "${exclude_str}"
  fi
}

# Generate requirements.lock for each project in the target scope.
# Expects sources to be already cloned and constraints fetched
# (done by update_sources). Cloned repos are cleaned up on exit.
generate_locks_for_targets() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  local targets
  targets=($(resolve_targets "${targets_args[@]}"))

  declare -A _lock_projects_seen
  local checked_pip_compile=0
  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"
    if [[ -z "${project}" ]]; then
      [[ "${img}" != "base" ]] && continue
      project="base"
    fi
    [[ -n "${_lock_projects_seen[$project]:-}" ]] && continue
    _lock_projects_seen["${project}"]=1

    if [[ -f "${CONTAINERS_DIR}/${project}/sources.txt" ]] && \
       project_has_constraints "${project}" "${stream}" && \
       [[ ${checked_pip_compile} -eq 0 ]]; then
      if ! command -v pip-compile &>/dev/null; then
        echo "ERROR: pip-compile not found. Install it with: pip install pip-tools" >&2
        return 1
      fi
      checked_pip_compile=1
    fi

    generate_requirements_lock "${project}" "${stream}"
  done
}

# Generate a buildrequirements.lock for a project by running pybuild-deps
# compile against the requirements.lock produced by generate_requirements_lock.
generate_buildrequirements_lock() {
  local project="$1"
  local stream="$2"
  local project_dir="${CONTAINERS_DIR}/${project}"
  local lock_file="${project_dir}/${CONSTRAINTS_FILE}.${stream}"
  local build_lock_file="${BUILD_CONSTRAINTS_FILE}.${stream}"

  if [[ ! -f "${project_dir}/sources.txt" ]]; then
    echo "--- Skipping lockfile for ${project} (pure RPM project, no sources.txt) ---"
    return
  fi

  if ! project_has_constraints "${project}" "${stream}"; then
    echo "--- Skipping build lockfile for ${project} (source-only project, no Python constraints) ---"
    return
  fi

  if [[ ! -f "${lock_file}" ]]; then
    echo "WARNING: No ${lock_file} found, skipping build lock for ${project}" >&2
    return
  fi

  echo "--- Generating ${project_dir}/${build_lock_file} ---"
  (cd "${project_dir}" && \
    pybuild-deps compile \
      --no-annotate \
      -o "${build_lock_file}" \
      "${CONSTRAINTS_FILE}.${stream}" && \
    normalize_generated_lock "${build_lock_file}")
}

# Generate buildrequirements.lock for each project in the target scope.
generate_buildlocks_for_targets() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  local targets
  targets=($(resolve_targets "${targets_args[@]}"))

  declare -A _buildlock_projects_seen
  local checked_pybuild_deps=0
  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"
    if [[ -z "${project}" ]]; then
      [[ "${img}" != "base" ]] && continue
      project="base"
    fi
    [[ -n "${_buildlock_projects_seen[$project]:-}" ]] && continue
    _buildlock_projects_seen["${project}"]=1

    if [[ -f "${CONTAINERS_DIR}/${project}/sources.txt" ]] && \
       project_has_constraints "${project}" "${stream}" && \
       [[ ${checked_pybuild_deps} -eq 0 ]]; then
      if ! command -v pybuild-deps &>/dev/null; then
        echo "ERROR: pybuild-deps not found. Install it with: pip install pybuild-deps" >&2
        return 1
      fi
      checked_pybuild_deps=1
    fi

    generate_buildrequirements_lock "${project}" "${stream}"
  done
}

# Regenerate requirements.lock for a project using the existing lockfile
# and pythondeps/pythonbuilddeps files, without cloning any repos.
# Requires upper-constraints.txt.<stream> and requirements.lock.<stream>
# to already exist (created by update-sources).
regenerate_requirements_lock() {
  local project="$1"
  local stream="$2"
  local project_dir="${CONTAINERS_DIR}/${project}"
  local constraints_file="${project_dir}/${UPSTREAM_CONSTRAINTS}.${stream}"
  local lock_file="${CONSTRAINTS_FILE}.${stream}"
  local lock_path="${project_dir}/${lock_file}"

  if [[ ! -f "${project_dir}/sources.txt" ]]; then
    echo "--- Skipping lockfile for ${project} (pure RPM project, no sources.txt) ---"
    return
  fi

  if ! project_has_constraints "${project}" "${stream}"; then
    echo "--- Skipping lockfile for ${project} (source-only project, no Python constraints) ---"
    return
  fi

  if [[ ! -f "${constraints_file}" ]]; then
    echo "ERROR: No ${constraints_file} found for ${project}." >&2
    echo "       Run 'update-sources' first to fetch constraints." >&2
    return 1
  fi

  if [[ ! -f "${lock_path}" ]]; then
    echo "ERROR: No ${lock_path} found for ${project}." >&2
    echo "       Run 'update-sources' first to generate the initial lockfile." >&2
    return 1
  fi

  local input_files=("${lock_file}")

  for depfile in pythondeps.txt pythonbuilddeps.txt; do
    if [[ -f "${project_dir}/${depfile}" ]]; then
      input_files+=("${depfile}")
    fi
  done

  for image_dir in "${project_dir}"/*/; do
    local image=$(basename "${image_dir}")
    [[ "${image}" == "common" || "${image}" == "src" ]] && continue
    [[ ! -f "${image_dir}/Containerfile" ]] && continue

    for depfile in pythondeps.txt pythonbuilddeps.txt; do
      if [[ -f "${image_dir}/${depfile}" ]]; then
        input_files+=("${image}/${depfile}")
      fi
    done
  done

  apply_constraints_overrides "${constraints_file}" "${project_dir}"

  # Strip version-pinned overrides from the old lockfile input so its pins
  # do not conflict with the versions requested in pythondeps/pythonbuilddeps.
  local pinned_pkgs
  pinned_pkgs=$(collect_pinned_python_packages "${project_dir}")
  local filtered_lock=""
  if [[ -n "${pinned_pkgs}" ]]; then
    local pinned_str
    pinned_str=$(echo "${pinned_pkgs}" | tr '\n' ' ')
    filtered_lock=$(mktemp "${project_dir}/.${lock_file}.filtered.XXXXXX")
    cp "${lock_path}" "${filtered_lock}"
    filter_lockfile_rpm_packages "${filtered_lock}" "${pinned_str}"
    input_files[0]="${filtered_lock##*/}"
  fi

  local tmp_lock
  tmp_lock=$(mktemp "${project_dir}/.${lock_file}.XXXXXX")

  echo "--- Regenerating ${lock_path} ---"
  if ! (cd "${project_dir}" && \
    pip-compile --no-annotate --allow-unsafe --strip-extras \
      -c "${UPSTREAM_CONSTRAINTS}.${stream}" \
      -o "${tmp_lock##*/}" \
      "${input_files[@]}" && \
    normalize_generated_lock "${tmp_lock##*/}"); then
    [[ -n "${filtered_lock}" ]] && rm -f "${filtered_lock}"
    rm -f "${tmp_lock}"
    return 1
  fi
  [[ -n "${filtered_lock}" ]] && rm -f "${filtered_lock}"
  mv "${tmp_lock}" "${lock_path}"

  local rpm_pkgs
  rpm_pkgs=$(collect_rpm_python_packages "${project_dir}")
  if [[ -n "${rpm_pkgs}" ]]; then
    local exclude_str
    exclude_str=$(echo "${rpm_pkgs}" | tr '\n' ' ')
    echo "--- Filtering RPM-provided packages from ${lock_file}: ${exclude_str}---"
    filter_lockfile_rpm_packages "${lock_path}" "${exclude_str}"
  fi
}

# Regenerate lockfiles for each project in the target scope.
regenerate_locks_for_targets() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  local targets
  targets=($(resolve_targets "${targets_args[@]}"))

  declare -A _relock_projects_seen
  local checked_pip_compile=0
  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"
    if [[ -z "${project}" ]]; then
      [[ "${img}" != "base" ]] && continue
      project="base"
    fi
    [[ -n "${_relock_projects_seen[$project]:-}" ]] && continue
    _relock_projects_seen["${project}"]=1

    if [[ -f "${CONTAINERS_DIR}/${project}/sources.txt" ]] && \
       project_has_constraints "${project}" "${stream}" && \
       [[ ${checked_pip_compile} -eq 0 ]]; then
      if ! command -v pip-compile &>/dev/null; then
        echo "ERROR: pip-compile not found. Install it with: pip install pip-tools" >&2
        return 1
      fi
      checked_pip_compile=1
    fi

    regenerate_requirements_lock "${project}" "${stream}"
  done
}

# Check whether a Containerfile's final (runtime) stage builds FROM the
# openstack-base image. build.sh passes the openstack-base reference to every
# service image as the ${BASE_IMAGE} build argument, so layered images are the
# ones whose last FROM line uses it. Only the final stage matters: images like
# edpm-bootc-base run an openstack-base stage only for repository setup but ship a
# different base image, and standalone images (goose) build from UBI directly.
# Args: <containerfile>
containerfile_uses_openstack_base() {
  local containerfile="$1"
  local from_line
  local from_re='^[[:space:]]*FROM[[:space:]]+\$\{BASE_IMAGE\}([[:space:]]+AS[[:space:]]+[^[:space:]]+)?[[:space:]]*$'
  from_line=$(grep -E '^[[:space:]]*FROM[[:space:]]' "${containerfile}" 2>/dev/null | tail -n 1)
  [[ "${from_line}" =~ ${from_re} ]]
}

# Print the RPM package list of the openstack-base image (bindeps.txt +
# builddeps.txt from containers/base/), one normalized entry per line.
# Layered images inherit this package set through their FROM ${BASE_IMAGE}
# stage, so generate_rpms_in_yaml merges it into the rpms.in.yaml of every
# project with layered images. Pinning the inherited packages in layered RPM
# lockfiles keeps them consistent with the base image when lockfiles are
# refreshed independently (e.g. downstream RPM lockfile updates), avoiding
# build failures from RPM version mismatches between the base image and the
# refreshed lockfile.
collect_openstack_base_rpms() {
  local base_dir="${CONTAINERS_DIR}/base"
  local depfile line
  for depfile in bindeps.txt builddeps.txt; do
    [[ -f "${base_dir}/${depfile}" ]] || continue
    while IFS= read -r line; do
      line="${line%%#*}"
      line="${line// /}"
      [[ -z "${line}" ]] && continue
      printf '%s\n' "${line}"
    done < "${base_dir}/${depfile}"
  done
}

# Generate rpms.in.yaml for a project by collecting all packages from
# bindeps.txt and builddeps.txt across every image in the project. Projects
# with images that build on top of openstack-base also include the base
# image's package list (see collect_openstack_base_rpms).
generate_rpms_in_yaml() {
  local project="$1"
  local project_dir="${CONTAINERS_DIR}/${project}"
  local output="${project_dir}/rpms.in.yaml"

  local -A pkgs_seen

  # Collect dep files at the project level (used by base container)
  for depfile in bindeps.txt builddeps.txt; do
    [[ -f "${project_dir}/${depfile}" ]] || continue
    while IFS= read -r line; do
      line="${line%%#*}"
      line="${line// /}"
      [[ -z "${line}" ]] && continue
      pkgs_seen["${line}"]=1
    done < "${project_dir}/${depfile}"
  done

  # Collect dep files from all images in the project
  for image_dir in "${project_dir}"/*/; do
    local image=$(basename "${image_dir}")
    [[ "${image}" == "common" || "${image}" == "src" ]] && continue
    [[ ! -f "${image_dir}/Containerfile" ]] && continue

    # Layered images build their runtime stage on top of openstack-base, so
    # the base image's RPM set is part of every such image. Merge it in so
    # the RPM lockfiles generated from this list pin the same package
    # versions as the base image.
    if [[ "${project}" != "base" ]] && \
       containerfile_uses_openstack_base "${image_dir}/Containerfile"; then
      while IFS= read -r pkg; do
        pkgs_seen["${pkg}"]=1
      done < <(collect_openstack_base_rpms)
    fi

    for depfile in bindeps.txt builddeps.txt; do
      [[ -f "${image_dir}/${depfile}" ]] || continue
      while IFS= read -r line; do
        line="${line%%#*}"
        line="${line// /}"
        [[ -z "${line}" ]] && continue
        pkgs_seen["${line}"]=1
      done < "${image_dir}/${depfile}"
    done
  done

  if [[ ${#pkgs_seen[@]} -eq 0 ]]; then
    echo "WARNING: No packages found for ${project}, skipping rpms.in.yaml" >&2
    return
  fi

  local sorted_pkgs
  sorted_pkgs=$(printf '%s\n' "${!pkgs_seen[@]}" | LC_ALL=C sort)

  echo "--- Generating ${output} ---"
  {
    cat <<'HEADER'
contentOrigin:
  repofiles:
    - ../../rpms.repo
context:
  bare: true

arches:
  - x86_64
  - aarch64

packages:
HEADER
    while IFS= read -r pkg; do
      echo "  - ${pkg}"
    done <<< "${sorted_pkgs}"
  } > "${output}"
}

# Generate rpms.in.yaml for each project in the target scope.
generate_rpms_in_for_targets() {
  local targets
  targets=($(resolve_targets "$@"))

  declare -A _rpms_projects_seen
  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"
    if [[ -z "${project}" ]]; then
      [[ "${img}" != "base" ]] && continue
      project="base"
    fi
    [[ -n "${_rpms_projects_seen[$project]:-}" ]] && continue
    _rpms_projects_seen["${project}"]=1

    generate_rpms_in_yaml "${project}"
  done
}

# Ensure sources and constraints exist for targets without updating hashes.
# Clones repos at the pinned hashes already recorded in sources.txt and
# fetches upper-constraints.txt at those same hashes.
ensure_sources_for_targets() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  if [[ -z "${stream}" ]]; then
    echo "ERROR: STREAM is required for update-sources." >&2
    return 1
  fi

  local targets
  targets=($(resolve_targets "${targets_args[@]}"))

  preclone_sources_for_targets "${targets[@]}" "${stream}" || return 1

  declare -A _ensure_projects_seen

  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"

    if [[ -z "${project}" ]]; then
      if [[ "${img}" == "base" ]] && [[ -z "${_ensure_projects_seen[base]:-}" ]]; then
        _ensure_projects_seen["base"]=1
        ensure_project_constraints "base" "${stream}"
      fi
      continue
    fi

    if [[ -z "${_ensure_projects_seen[$project]:-}" ]] && \
       project_has_constraints "${project}" "${stream}"; then
      _ensure_projects_seen["${project}"]=1
      ensure_project_constraints "${project}" "${stream}"
    fi
  done
}

# Update sources.txt files for targets in scope.
# Clones source repos at branch tips to resolve hashes, fetches
# upper-constraints.txt, and updates pinned hashes in sources.txt.
update_sources() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  if [[ -z "${stream}" ]]; then
    echo "ERROR: STREAM is required for update-sources." >&2
    echo "       Example: STREAM=master ./build.sh update-sources watcher" >&2
    return 1
  fi

  local targets
  targets=($(resolve_targets "${targets_args[@]}"))

  declare -A projects_seen

  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"

    # Base container: flat layout, sources.txt directly in containers/base/
    if [[ -z "${project}" ]]; then
      if [[ "${img}" == "base" ]] && [[ -z "${projects_seen[base]:-}" ]]; then
        projects_seen["base"]=1
        local base_sources="${CONTAINERS_DIR}/base/sources.txt"
        if [[ -f "${base_sources}" ]]; then
          echo "--- Updating ${base_sources} (stream: ${stream}) ---"
          if ! update_sources_file "${base_sources}" "${stream}" \
                "${CONTAINERS_DIR}/base/src" \
                "${CONTAINERS_DIR}/base"; then
            echo "ERROR: Failed to update ${base_sources}" >&2
            return 1
          fi
        fi
      fi
      continue
    fi

    # Project-level sources.txt (only process once per project)
    if [[ -z "${projects_seen[$project]:-}" ]]; then
      projects_seen["${project}"]=1
      local project_sources="${CONTAINERS_DIR}/${project}/sources.txt"
      if [[ -f "${project_sources}" ]]; then
        echo "--- Updating ${project_sources} (stream: ${stream}) ---"
        if ! update_sources_file "${project_sources}" "${stream}" \
              "${CONTAINERS_DIR}/${project}/src" \
              "${CONTAINERS_DIR}/${project}"; then
          echo "ERROR: Failed to update ${project_sources}" >&2
          return 1
        fi
      fi
    fi

    # Image-level sources.txt
    local image_sources="${CONTAINERS_DIR}/${img}/sources.txt"
    if [[ -f "${image_sources}" ]]; then
      echo "--- Updating ${image_sources} (stream: ${stream}) ---"
      if ! update_sources_file "${image_sources}" "${stream}" \
            "${CONTAINERS_DIR}/${img}/src" \
            "${CONTAINERS_DIR}/${project}"; then
        echo "ERROR: Failed to update ${image_sources}" >&2
        return 1
      fi
    fi
  done
}

# Relock staged (or pinned) sources against current upper-constraints without
# advancing sources.txt pins. Missing clones use clone_at_hash; existing
# checkouts are left in place. Constraints come from REQUIREMENTS_SRC when
# set, otherwise the stream branch tip.
sync_locks() {
  local stream="${!#}"
  local targets_args=("${@:1:$#-1}")

  if [[ -z "${stream}" ]]; then
    echo "ERROR: STREAM is required for sync-locks." >&2
    echo "       Example: STREAM=master ./build.sh sync-locks watcher" >&2
    return 1
  fi

  local targets
  targets=($(resolve_targets "${targets_args[@]}"))

  preclone_sources_for_targets "${targets[@]}" "${stream}" || return 1

  declare -A projects_seen

  for img in "${targets[@]}"; do
    local project
    project="$(project_name "${img}")"

    if [[ -z "${project}" ]]; then
      if [[ "${img}" == "base" ]] && [[ -z "${projects_seen[base]:-}" ]]; then
        projects_seen["base"]=1
        refresh_project_constraints "base" "${stream}" || return 1
      fi
      continue
    fi

    if [[ -z "${projects_seen[$project]:-}" ]] && \
       project_has_constraints "${project}" "${stream}"; then
      projects_seen["${project}"]=1
      refresh_project_constraints "${project}" "${stream}" || return 1
    fi
  done

  echo ""
  echo "=== Generating requirements.lock files ==="
  generate_locks_for_targets "${targets_args[@]}" "${stream}" || return 1

  echo ""
  echo "=== Generating buildrequirements.lock files ==="
  generate_buildlocks_for_targets "${targets_args[@]}" "${stream}" || return 1

  if [[ "${stream}" == "${DEFAULT_STREAM}" ]]; then
    echo ""
    echo "=== Creating default stream symlinks (${DEFAULT_STREAM}) ==="
    declare -A _symlink_seen_sl
    for img in "${targets[@]}"; do
      local s_project
      s_project="$(project_name "${img}")"
      if [[ -z "${s_project}" ]]; then
        [[ "${img}" != "base" ]] && continue
        s_project="base"
      fi
      [[ -n "${_symlink_seen_sl[$s_project]:-}" ]] && continue
      _symlink_seen_sl["${s_project}"]=1

      local s_pdir="${CONTAINERS_DIR}/${s_project}"
      local s_suffix s_streamed
      for s_suffix in "${UPSTREAM_CONSTRAINTS}" "${CONSTRAINTS_FILE}" "${BUILD_CONSTRAINTS_FILE}"; do
        s_streamed="${s_pdir}/${s_suffix}.${DEFAULT_STREAM}"
        if [[ -f "${s_streamed}" ]]; then
          ln -sf "${s_suffix}.${DEFAULT_STREAM}" "${s_pdir}/${s_suffix}"
          echo "  ${s_pdir}/${s_suffix} -> ${s_suffix}.${DEFAULT_STREAM}"
        fi
      done
    done
  fi
}

# Main
ACTION="${1:-}"
shift || true
if [[ $# -gt 0 ]]; then
  TARGETS=("$@")
else
  TARGETS=("all")
fi

case "${ACTION}" in
  build)
    prepare_build_proxy
    prepare_build_pip_config
    prepare_local_package_cache
    _build_targets=($(resolve_targets "${TARGETS[@]}"))
    preclone_sources_for_targets "${_build_targets[@]}" "${STREAM}"
    _edpm_bootc_base_prepared=0
    for img in "${_build_targets[@]}"; do
      if [[ "${img}" == edpm/edpm-bootc || "${img}" == edpm/edpm-bootc-base ]]; then
        if [[ "${_edpm_bootc_base_prepared}" == 0 ]]; then
          prepare_edpm_bootc_base "${_build_targets[@]}"
          _edpm_bootc_base_prepared=1
        fi
        [[ "${img}" == edpm/edpm-bootc-base ]] && continue
      fi
      build_image "${img}"
    done
    ;;
  build-parallel)
    prepare_build_proxy
    prepare_build_pip_config
    prepare_local_package_cache
    _bp_targets=($(resolve_targets "${TARGETS[@]}"))
    if [[ ! "${PARALLEL}" =~ ^[1-9][0-9]*$ ]]; then
      echo "ERROR: PARALLEL must be a positive integer" >&2
      exit 1
    fi
    if [[ -n "${BUILD_LOGS_DIR:-}" ]]; then
      _bp_logdir="${BUILD_LOGS_DIR}"
      mkdir -p "${_bp_logdir}"
    else
      _bp_logdir=$(mktemp -d)
    fi

    # Pre-clone unique sources in parallel before building. Fail fast on
    # clone errors instead of waiting until after the base image.
    preclone_sources_for_targets "${_bp_targets[@]}" "${STREAM}"

    # Build base first (all service images depend on it)
    for _bp_img in "${_bp_targets[@]}"; do
      [[ -n "$(project_name "${_bp_img}")" ]] && continue
      set -o pipefail
      build_image "${_bp_img}" 2>&1 |
        sed -u "s|^|[${_bp_img}] |" |
        tee "${_bp_logdir}/${_bp_img//\//_}.log"
    done

    prepare_edpm_bootc_base "${_bp_targets[@]}"

    # Build service images in parallel (max PARALLEL at a time)
    _bp_service_imgs=()
    for _bp_img in "${_bp_targets[@]}"; do
      [[ -z "$(project_name "${_bp_img}")" ]] && continue
      [[ "${_bp_img}" == edpm/edpm-bootc-base ]] && continue
      _bp_service_imgs+=("${_bp_img}")
    done

    if [[ ${#_bp_service_imgs[@]} -gt 0 ]]; then
      echo "--- Building ${#_bp_service_imgs[@]} images (max ${PARALLEL} parallel) ---"
      declare -A _bp_pids=()       # pid -> image
      declare -A _bp_pid_heavy=()  # pid -> 1 for heavy images
      _bp_fail=0
      _bp_running=0
      _bp_heavy_running=0
      _bp_pending=("${_bp_service_imgs[@]}")
      _bp_deferred=""

      while [[ ${#_bp_pending[@]} -gt 0 || ${_bp_running} -gt 0 ]]; do
        # Start every eligible pending build while a slot is free. A heavy
        # build is only eligible when no other heavy build is running.
        while [[ ${#_bp_pending[@]} -gt 0 && ${_bp_running} -lt ${PARALLEL} ]]; do
          _bp_next=-1
          for _bp_i in "${!_bp_pending[@]}"; do
            if is_heavy_image "${_bp_pending[${_bp_i}]}" && [[ ${_bp_heavy_running} -gt 0 ]]; then
              continue
            fi
            _bp_next=${_bp_i}
            break
          done
          [[ ${_bp_next} -lt 0 ]] && break

          _bp_img="${_bp_pending[${_bp_next}]}"
          unset '_bp_pending['"${_bp_next}"']'

          _bp_heavy=0
          if is_heavy_image "${_bp_img}"; then
            _bp_heavy=1
            _bp_heavy_running=1
            echo "--- Starting heavy build ${_bp_img} (no other heavy build running) ---"
          fi

          _bp_log="${_bp_logdir}/${_bp_img//\//_}.log"
          (
            set -o pipefail
            build_image "${_bp_img}" 2>&1 |
              sed -u "s|^|[${_bp_img}] |" |
              tee "${_bp_log}"
          ) &
          _bp_pids[$!]="${_bp_img}"
          [[ ${_bp_heavy} -eq 1 ]] && _bp_pid_heavy[$!]=1
          ((_bp_running++)) || true
        done

        # Report each deferred heavy build once, for CI log visibility.
        if [[ ${_bp_heavy_running} -gt 0 ]]; then
          for _bp_img in "${_bp_pending[@]}"; do
            if is_heavy_image "${_bp_img}" && [[ "${_bp_deferred}" != *" ${_bp_img} "* ]]; then
              echo "--- Deferring heavy build ${_bp_img} until the running heavy build finishes ---"
              _bp_deferred+=" ${_bp_img} "
            fi
          done
        fi

        [[ ${_bp_running} -eq 0 ]] && break

        _bp_finished=""
        if wait -n -p _bp_finished "${!_bp_pids[@]}"; then
          if [[ -n "${_bp_pid_heavy[${_bp_finished}]:-}" ]]; then
            unset '_bp_pid_heavy['"${_bp_finished}"']'
            _bp_heavy_running=0
          fi
          unset '_bp_pids['"${_bp_finished}"']'
          ((_bp_running--)) || true
        else
          _bp_fail=1
          if [[ -n "${_bp_finished}" ]]; then
            [[ -n "${_bp_pid_heavy[${_bp_finished}]:-}" ]] && unset '_bp_pid_heavy['"${_bp_finished}"']'
            unset '_bp_pids['"${_bp_finished}"']'
          fi
          break
        fi
      done

      if [[ ${_bp_fail} -eq 1 ]]; then
        echo "ERROR: A build failed; stopping remaining builds" >&2
        for _bp_pid in "${!_bp_pids[@]}"; do
          kill "${_bp_pid}" 2>/dev/null || true
        done
        wait 2>/dev/null || true
        echo "Build logs are available in ${_bp_logdir}" >&2
        exit 1
      fi

      [[ -z "${BUILD_LOGS_DIR:-}" ]] && rm -rf "${_bp_logdir}"
      echo "=== All builds completed successfully ==="
    fi
    ;;
  push)
    _push_targets=($(resolve_targets "${TARGETS[@]}"))

    # Verify all images and tags exist before pushing any
    echo "--- Verifying all images exist locally ---"
    for img in "${_push_targets[@]}"; do
      verify_image_exists "${img}"
    done

    # All verified — push
    for img in "${_push_targets[@]}"; do
      push_image "${img}"
    done
    ;;
  refs)
    target_refs "${TARGETS[@]}"
    ;;
  resolve)
    resolve_targets_array "${TARGETS[@]}"
    printf '%s\n' "${_RESOLVED_TARGETS[@]}"
    ;;
  auto-detect)
    if [[ ${#TARGETS[@]} -eq 0 || "${TARGETS[0]}" == "all" ]]; then
      echo "Usage: $0 auto-detect <project-url-or-suffix> [stream]" >&2
      exit 1
    fi
    auto_detect "${TARGETS[0]}" "${TARGETS[1]:-}"
    ;;
  list-sources)
    if [[ ${#TARGETS[@]} -eq 0 || "${TARGETS[0]}" == "all" ]]; then
      echo "Usage: STREAM=<name> $0 list-sources <image-target>" >&2
      exit 1
    fi
    list_sources "${TARGETS[0]}" "${TARGETS[1]:-}"
    ;;
  sync-locks)
    sync_locks "${TARGETS[@]}" "${STREAM}"
    ;;
  prefetch-cargo)
    prefetch_cargo "${TARGETS[@]}"
    ;;
  update-sources)
    # PBR version calculation needs tags and history. Image builds stay
    # shallow; this command is the lock-refresh path, not the hot path.
    FULL_CLONE=1
    if [[ -n "${SKIP_HASH_UPDATE}" ]]; then
      echo "=== Skipping hash update (SKIP_HASH_UPDATE is set) ==="
      ensure_sources_for_targets "${TARGETS[@]}" "${STREAM}"
    fi
    update_sources "${TARGETS[@]}" "${STREAM}"

    # Generate lockfiles and metadata
    echo ""
    echo "=== Generating rpms.in.yaml files ==="
    generate_rpms_in_for_targets "${TARGETS[@]}"

    echo ""
    echo "=== Generating requirements.lock files ==="
    generate_locks_for_targets "${TARGETS[@]}" "${STREAM}"

    echo ""
    echo "=== Generating buildrequirements.lock files ==="
    generate_buildlocks_for_targets "${TARGETS[@]}" "${STREAM}"

    # Create un-streamed symlinks for the default stream
    if [[ "${STREAM}" == "${DEFAULT_STREAM}" ]]; then
      echo ""
      echo "=== Creating default stream symlinks (${DEFAULT_STREAM}) ==="
      _symlink_targets=($(resolve_targets "${TARGETS[@]}"))
      declare -A _symlink_seen
      for _s_img in "${_symlink_targets[@]}"; do
        _s_project="$(project_name "${_s_img}")"
        if [[ -z "${_s_project}" ]]; then
          [[ "${_s_img}" != "base" ]] && continue
          _s_project="base"
        fi
        [[ -n "${_symlink_seen[$_s_project]:-}" ]] && continue
        _symlink_seen["${_s_project}"]=1

        _s_pdir="${CONTAINERS_DIR}/${_s_project}"
        for _s_suffix in "${UPSTREAM_CONSTRAINTS}" "${CONSTRAINTS_FILE}" "${BUILD_CONSTRAINTS_FILE}"; do
          _s_streamed="${_s_pdir}/${_s_suffix}.${DEFAULT_STREAM}"
          if [[ -f "${_s_streamed}" ]]; then
            ln -sf "${_s_suffix}.${DEFAULT_STREAM}" "${_s_pdir}/${_s_suffix}"
            echo "  ${_s_pdir}/${_s_suffix} -> ${_s_suffix}.${DEFAULT_STREAM}"
          fi
        done
      done
    fi
    ;;
  update-lockfiles)
    echo "=== Generating rpms.in.yaml files ==="
    generate_rpms_in_for_targets "${TARGETS[@]}"

    echo ""
    echo "=== Regenerating requirements.lock files ==="
    regenerate_locks_for_targets "${TARGETS[@]}" "${STREAM}"

    echo ""
    echo "=== Regenerating buildrequirements.lock files ==="
    generate_buildlocks_for_targets "${TARGETS[@]}" "${STREAM}"

    # Create un-streamed symlinks for the default stream
    if [[ "${STREAM}" == "${DEFAULT_STREAM}" ]]; then
      echo ""
      echo "=== Creating default stream symlinks (${DEFAULT_STREAM}) ==="
      _symlink_targets=($(resolve_targets "${TARGETS[@]}"))
      declare -A _symlink_seen_ul
      for _s_img in "${_symlink_targets[@]}"; do
        _s_project="$(project_name "${_s_img}")"
        if [[ -z "${_s_project}" ]]; then
          [[ "${_s_img}" != "base" ]] && continue
          _s_project="base"
        fi
        [[ -n "${_symlink_seen_ul[$_s_project]:-}" ]] && continue
        _symlink_seen_ul["${_s_project}"]=1

        _s_pdir="${CONTAINERS_DIR}/${_s_project}"
        for _s_suffix in "${CONSTRAINTS_FILE}" "${BUILD_CONSTRAINTS_FILE}"; do
          _s_streamed="${_s_pdir}/${_s_suffix}.${DEFAULT_STREAM}"
          if [[ -f "${_s_streamed}" ]]; then
            ln -sf "${_s_suffix}.${DEFAULT_STREAM}" "${_s_pdir}/${_s_suffix}"
            echo "  ${_s_pdir}/${_s_suffix} -> ${_s_suffix}.${DEFAULT_STREAM}"
          fi
        done
      done
    fi
    ;;
  install-deps)
    SYSTEM_DEPS=(git buildah podman curl)
    echo "=== Installing system dependencies ==="
    echo "Packages: ${SYSTEM_DEPS[*]}"
    if command -v dnf &>/dev/null; then
      sudo dnf install -y "${SYSTEM_DEPS[@]}"
    elif command -v microdnf &>/dev/null; then
      sudo microdnf install -y "${SYSTEM_DEPS[@]}"
    elif command -v apt-get &>/dev/null; then
      sudo apt-get install -y "${SYSTEM_DEPS[@]}"
    else
      echo "ERROR: No supported package manager found (dnf, microdnf, yum, apt-get)" >&2
      exit 1
    fi

    echo ""
    echo "=== Done ==="
    ;;
  list)
    list_images
    ;;
  *)
    echo "Usage: STREAM=<name> $0 {build|build-parallel|push|refs|resolve|auto-detect|list-sources|sync-locks|prefetch-cargo|update-sources|update-lockfiles|install-deps|list} [target ...]"
    echo ""
    echo "Commands:"
    echo "  build              Build one or more images sequentially"
    echo "  build-parallel     Build images in parallel (max PARALLEL at once). Images with a"
    echo "                     containers/<project>/<image>/HEAVY marker never build at the same"
    echo "                     time as each other (memory-heavy builds)"
    echo "  push               Push previously built images to the registry"
    echo "  refs               Print full registry references (REGISTRY/NAMESPACE/IMAGE:TAG)"
    echo "                     for the given targets. Useful for CI scripts that need the"
    echo "                     exact image URIs produced by a build"
    echo "  resolve            Resolve target expressions to concrete image paths and print"
    echo "                     one per line. Accepts 'all', project names, image paths, or"
    echo "                     comma-separated unions. Used internally and by CI to expand"
    echo "                     shorthand into the canonical project/image list"
    echo "  auto-detect        Given an upstream project path (e.g. openstack/nova), print"
    echo "                     the container images whose sources.txt references that project"
    echo "  list-sources       Print pipe-delimited source records for a target:"
    echo "                     name|canonical_project|url|dest_dir"
    echo "  sync-locks         Relock current src/ trees against current constraints"
    echo "                     without advancing sources.txt pins. Used by speculative CI"
    echo "                     after staging Zuul checkouts."
    echo "  prefetch-cargo     Download locked Cargo dependencies into .tmp/cargo-home"
    echo "  update-sources     Fetch latest upstream commits and regenerate lockfiles"
    echo "  update-lockfiles   Regenerate lockfiles without advancing source pins"
    echo "  install-deps       Install system packages required for building (git, buildah,"
    echo "                     podman). Auto-detects the package manager (dnf/microdnf/apt)"
    echo "  list               List all discoverable images with their registry tags"
    echo ""
    echo "Images (discovered from containers/):"
    for dir_name in $(discover_images); do
      echo "  ${dir_name} → $(image_name "${dir_name}")"
    done
    echo ""
    echo "sources.txt format:"
    echo "  <stream> <name> <repo-url> <branch-to-follow> <pinned-hash> <version>"
    echo ""
    echo "Environment variables:"
    echo "  STREAM            Stream name (required for build)"
    echo "  REGISTRY          Container registry (default: localhost)"
    echo "  NAMESPACE         Registry namespace (default: openstack)"
    echo "  TAG               Image tag(s), comma-separated (default: latest)"
    echo "  IMAGE_PREFIX      Prefix for image names (default: openstack)"
    echo "  BASE_IMAGE        Base image for the base container"
    echo "  EDPM_BOOTC_BASE_IMAGE  Use an existing EDPM bootc base for the host image"
    echo "  BUILD_FLAGS       Additional whitespace-separated buildah bud options"
    echo "  BUILD_FLAGS_FILE  File with one buildah bud argument per line"
    echo "  CONSTRAINTS_FILE  Constraints/lockfile base name (default: requirements.lock)"
    echo "  BUILD_CONSTRAINTS_FILE  Build-requirements lockfile base name (default: buildrequirements.lock)"
    echo "  DEFAULT_STREAM    Default stream for un-streamed symlinks (default: master)"
    echo "  PARALLEL          Max concurrent builds and source clones (default: nproc)"
    echo "  BUILD_LOGS_DIR    Persist build-parallel logs to this directory"
    echo "  SKIP_HASH_UPDATE  Skip updating pinned hashes; regenerate locks only"
    echo "  FULL_CLONE        Fetch full git history for pin clones (default: shallow)"
    echo "  REQUIREMENTS_SRC  Directory with upper-constraints.txt for sync-locks"
    echo "  PIP_NO_BINARY     Pass PIP_NO_BINARY to container build (e.g., ':all:')"
    echo "  CARGO_NET_OFFLINE Set true to require cached Cargo dependencies during the build"
    echo "  PBR_VERSION_FROM_GIT  Let PBR calculate source versions from Git (default: false)"
    echo "  REGISTRY_AUTH_FILE  Registry authentication file for pushes"
    echo "  REGISTRY_CERT_DIR   Registry TLS certificate directory for pushes"
    echo "  LOCAL_PACKAGE_CACHE  Use optional local Proxpi and RPM caches (default: false)"
    echo "  LOCAL_PYPI_INDEX_URL  Proxpi index URL visible inside build containers"
    echo "  LOCAL_PYPI_TRUSTED_HOST  Trusted hostname for the local HTTP Python index"
    echo "  LOCAL_RPM_PROXY      Squid URL visible inside build containers"
    echo "  LOCAL_PYPI_HEALTH_URL  Host-side Proxpi readiness URL"
    echo "  LOCAL_RPM_HEALTH_URL  Host-side Squid URL used for its readiness check"
    echo "  BUILD_PIP_CONFIG_FILE  pip.conf mounted into build containers"
    echo "  BUILD_HTTP_PROXY     HTTP proxy for Buildah RUN steps"
    echo "  BUILD_HTTPS_PROXY    HTTPS proxy for Buildah RUN steps"
    echo "  BUILD_NO_PROXY       Proxy exclusions for Buildah RUN steps"
    echo "  SOURCE_CACHE         Retain bare Git source caches (default: false)"
    echo "  SOURCE_CACHE_DIR     Bare Git source-cache location (default: .tmp/source_cache)"
    echo ""
    echo "Source directories: containers/<project>/src/<name>/"
    echo "Overrides:          containers/<project>/src/overrides/<pkg>/"
    exit 1
    ;;
esac
