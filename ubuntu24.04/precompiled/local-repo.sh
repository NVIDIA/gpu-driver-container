#!/usr/bin/env bash

set -eu

LOCAL_REPO_DIR=/usr/local/repos
DRIVER_ARCH=${TARGETARCH/amd64/x86_64} && DRIVER_ARCH=${DRIVER_ARCH/arm64/aarch64}
DRIVER_RUN_FILE=NVIDIA-Linux-$DRIVER_ARCH-$DRIVER_VERSION

download_apt_with_dep () {
  local package_name="$1"
  local package_version
  if [ $# -gt 1 ] && [ -n "$2" ]; then
      package_version="$2"
      apt-get download "${package_name}=${package_version}"
  else
      apt-get download "${package_name}"
  fi

  dependent_pkgs=$(apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances "$package_name" | grep "^\w" | grep -v "$package_name" | sort -u)
  if [ -n "$dependent_pkgs" ]; then
      apt-get download $dependent_pkgs
  fi
}

nvlink5_pkgs_download() {
  if [ "$DRIVER_BRANCH" -ge "570" ]; then
    download_apt_with_dep nvlsm
    download_apt_with_dep infiniband-diags
  fi
}

nvsdm_download() {
  if [ "$TARGETARCH" = "amd64" ]; then
    if [ "$DRIVER_BRANCH" -ge "580" ]; then
       download_apt_with_dep libnvsdm ${DRIVER_VERSION}*
    elif [ "$DRIVER_BRANCH" -ge "560" ]; then
       download_apt_with_dep libnvsdm-${DRIVER_BRANCH} ${DRIVER_VERSION}*
    fi
  fi
}

fabricmanager_download() {
  if [ "$DRIVER_BRANCH" -ge "620" ]; then
    download_apt_with_dep nvidia-fabricmanager-direct
  elif [ "$DRIVER_BRANCH" -ge "580" ]; then
    download_apt_with_dep nvidia-fabricmanager ${DRIVER_VERSION}*
  else
    download_apt_with_dep nvidia-fabricmanager-${DRIVER_BRANCH} ${DRIVER_VERSION}*
  fi
}

nscq_download() {
  if [ "$DRIVER_BRANCH" -ge "580" ]; then
     download_apt_with_dep libnvidia-nscq ${DRIVER_VERSION}*
  else
    download_apt_with_dep libnvidia-nscq-${DRIVER_BRANCH} ${DRIVER_VERSION}*
  fi
}

imex_download() {
  if [ "$DRIVER_BRANCH" -ge "620" ]; then
    download_apt_with_dep nvidia-imex-direct
  elif [ "$DRIVER_BRANCH" -ge "580" ]; then
    download_apt_with_dep nvidia-imex ${DRIVER_VERSION}*
  elif [ "$DRIVER_BRANCH" -ge "550" ]; then
    download_apt_with_dep nvidia-imex-${DRIVER_BRANCH} ${DRIVER_VERSION}*
  fi
}

download_driver_package_deps () {
  apt-get update
  pushd ${LOCAL_REPO_DIR}

  # From R620, fabric manager and IMEX ship as -direct packages versioned independently of the
  # driver. nvidia-driver-pinning pins them and their libraries to the versions matching the driver.
  if [ "$DRIVER_BRANCH" -ge "620" ]; then
    apt-get install -y --no-install-recommends "nvidia-driver-pinning-${DRIVER_VERSION}"
  fi

  # From R615, Ubuntu publishes only the open kernel modules, so the proprietary modules package and
  # the objects package it is linked from are only downloaded for older branches.
  if [ "$DRIVER_BRANCH" -lt "615" ]; then
    download_apt_with_dep linux-objects-nvidia-${DRIVER_BRANCH}-server-${KERNEL_VERSION}
    download_apt_with_dep linux-modules-nvidia-${DRIVER_BRANCH}-server-${KERNEL_VERSION}
  fi

  # linux-signatures-nvidia (secure boot signatures) is not available for arm64
  if [ "$TARGETARCH" = "amd64" ]; then
    download_apt_with_dep linux-signatures-nvidia-${KERNEL_VERSION}
  fi

  download_apt_with_dep linux-modules-nvidia-${DRIVER_BRANCH}-server-open-${KERNEL_VERSION}
  download_apt_with_dep nvidia-utils-${DRIVER_BRANCH}-server
  download_apt_with_dep nvidia-headless-no-dkms-${DRIVER_BRANCH}-server
  # From R615, nvidia-headless-no-dkms depends on its -open variant, which download_apt_with_dep
  # filters out of the dependency list because its name contains the parent package name.
  if [ "$DRIVER_BRANCH" -ge "615" ]; then
    download_apt_with_dep nvidia-headless-no-dkms-${DRIVER_BRANCH}-server-open
  fi
  download_apt_with_dep libnvidia-decode-${DRIVER_BRANCH}-server
  download_apt_with_dep libnvidia-extra-${DRIVER_BRANCH}-server
  download_apt_with_dep libnvidia-encode-${DRIVER_BRANCH}-server
  # libnvidia-fbc1 (FrameBuffer Capture) is not available for arm64
  if [ "$TARGETARCH" = "amd64" ]; then
    download_apt_with_dep libnvidia-fbc1-${DRIVER_BRANCH}-server
  fi
  download_apt_with_dep libnvidia-gl-${DRIVER_BRANCH}-server

  fabricmanager_download
  nscq_download
  nvlink5_pkgs_download
  imex_download
  nvsdm_download

  ls -al .
  popd
}

build_local_apt_repo () {
  pushd ${LOCAL_REPO_DIR}
  dpkg-scanpackages . /dev/null | gzip -9c | tee Packages.gz > /dev/null
  echo "deb [trusted=yes] file:${LOCAL_REPO_DIR} ./" > /etc/apt/sources.list
  popd
  apt-get update
}

fetch_nvidia_installer () {
  curl -fSsl -O $BASE_URL/$DRIVER_VERSION/$DRIVER_RUN_FILE.run
  chmod +x $DRIVER_RUN_FILE.run
  sh $DRIVER_RUN_FILE.run -x
  mv $DRIVER_RUN_FILE/nvidia-installer /usr/bin/
  rm -rf $DRIVER_RUN_FILE
  rm $DRIVER_RUN_FILE.run
}

if [ "$1" = "download_driver_package_deps" ]; then
  download_driver_package_deps
elif [ "$1" = "build_local_apt_repo" ]; then
  build_local_apt_repo
elif [ "$1" = "fetch_nvidia_installer" ]; then
  fetch_nvidia_installer
else
  echo "Unknown function: $1"
  exit 1
fi
