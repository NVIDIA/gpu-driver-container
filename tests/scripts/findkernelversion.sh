#!/bin/bash

if [[ $# -lt 4 || $# -gt 5 ]]; then
	echo " KERNEL_FLAVOR DRIVER_BRANCH DIST LTS_KERNEL or KERNEL_FLAVOR DRIVER_BRANCH DIST LTS_KERNEL PLATFORM_SUFFIX are required"
	exit 1
fi

export KERNEL_FLAVOR="${1}"
export DRIVER_BRANCH="${2}"
export DIST="${3}"
export LTS_KERNEL="${4}"
export PLATFORM_SUFFIX="${5}"

export REGCTL_VERSION=v0.11.5
mkdir -p bin
curl -sSLo bin/regctl https://github.com/regclient/regclient/releases/download/${REGCTL_VERSION}/regctl-linux-amd64
chmod a+x bin/regctl
export PATH=$(pwd)/bin:${PATH}

# calculate kernel version of latest image
prefix="kernel-version-${DRIVER_BRANCH}-${LTS_KERNEL}"
suffix="${KERNEL_FLAVOR}-${DIST}"

PLATFORM="${PLATFORM_SUFFIX/-/}"
[ -z "$PLATFORM" ] && PLATFORM=amd64

artifact_dir="./kernel-version-artifacts"
KERNEL_VERSIONS_TO_TEST=()
for artifact_file in "$artifact_dir"/"${prefix}"*-"${suffix}".tar; do
    [[ -f "$artifact_file" ]] || continue
    tar -xf "$artifact_file" -C ./
    export $(grep -oE 'KERNEL_VERSION=[^ ]+' ./kernel_version.txt)
    rm -f kernel_version.txt

    if [[ "${INCLUDE_PUBLISHED_KERNELS:-}" == "true" ]]; then
        KERNEL_VERSIONS_TO_TEST+=("$KERNEL_VERSION")
        continue
    fi

    if regctl manifest inspect "nvcr.io/nvidia/driver:${DRIVER_BRANCH}-${KERNEL_VERSION}-${DIST}" --platform="linux/${PLATFORM}" > /dev/null 2>&1 ||
        regctl manifest inspect "ghcr.io/nvidia/driver:${DRIVER_BRANCH}-${KERNEL_VERSION}-${DIST}" --platform="linux/${PLATFORM}" > /dev/null 2>&1; then
        continue
    fi
    KERNEL_VERSIONS_TO_TEST+=("$KERNEL_VERSION")
done
