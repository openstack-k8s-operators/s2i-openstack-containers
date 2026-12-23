#!/bin/bash
#
# Build the OpenShift client (oc) from the pinned upstream source tree and
# install it. The runtime stage adds kubectl as a symlink to oc; kubectl is
# not a separate program because oc selects its command set from argv[0]
# (see cmd/oc/oc.go).
#
# The version reported by `oc version` is derived from the release tag pinned
# in the image-level sources.txt (e.g. openshift-clients-4.22.0-202605222050
# yields 4.22.0-202605222050 by dropping the openshift-clients- prefix). The
# version column is unused for oc because update-sources rewrites non-Python
# versions to "-".
#
# Usage: build-openshift-client.sh [<source-dir> [<sources-file> [<stream>]]]
set -euo pipefail

src="${1:-/src/oc}"
sources_file="${2:-/source-versions/ironic-conductor.txt}"
stream="${3:-master}"

if [[ ! -f "${sources_file}" ]]; then
  echo "ERROR: sources file not found: ${sources_file}" >&2
  exit 1
fi

ref="$(awk -v stream="${stream}" \
  '$1 == stream && $2 == "oc" { print $4; exit }' "${sources_file}")"
if [[ -z "${ref}" ]]; then
  echo "ERROR: no 'oc' source entry for stream ${stream} in ${sources_file}" >&2
  exit 1
fi

# Only the release tag form carries the upstream release version. Anything
# else (e.g. a branch like release-4.22) has no version to derive, so fail
# loudly instead of building a client that reports the wrong version.
case "${ref}" in
  openshift-clients-*)
    version="${ref#openshift-clients-}"
    ;;
  *)
    echo "ERROR: 'oc' source ref '${ref}' in ${sources_file} (stream ${stream})" \
      "is not an openshift-clients-* release tag; cannot derive the version" >&2
    exit 1
    ;;
esac

if [[ -z "${version}" ]]; then
  echo "ERROR: derived an empty version from ref '${ref}' in ${sources_file}" \
    "(stream ${stream})" >&2
  exit 1
fi

cd "${src}"

# Dependencies are vendored, and GOTOOLCHAIN=local/GOPROXY=off make any
# attempt to reach the network (or silently pick a newer toolchain) fail
# instead of succeeding.
env GOTOOLCHAIN=local GOFLAGS=-mod=vendor GOPROXY=off CGO_ENABLED=1 \
  make oc \
    OS_GIT_VERSION="${version}"

install -m 0755 oc /usr/local/bin/oc
