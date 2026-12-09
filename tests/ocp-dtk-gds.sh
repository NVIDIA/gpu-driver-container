#!/usr/bin/env bash
# Run the RHEL DTK entrypoints in a disposable container. The installer and
# compiler produce fixture objects. No host drivers or devices are required.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
modules=$(mktemp -d)
trap 'rm -rf "$modules"' EXIT
chmod 755 "$modules"
for name in nvidia nvidia_uvm nvidia_modeset; do
    mkdir -p "$modules/$name"
    echo 0 > "$modules/$name/refcnt"
done
echo 595.71.05 > "$modules/nvidia/version"

docker run --rm -i --network none --cap-drop ALL \
    -v "$repo:/repo:ro" -v "$modules:/sys/module:ro" \
    --entrypoint timeout "${DTK_TEST_IMAGE:-registry.access.redhat.com/ubi9/ubi:9.6}" -k 5 120 bash -se <<'CASES'
set -u
shared=/mnt/shared-nvidia-driver-toolkit
root=/lib/modules/$(uname -r)
export DRIVER_CONFIG_DIGEST=123456 DRIVER_VERSION=595.71.05 TARGETARCH=amd64
export GDS_ENABLED=true GDRCOPY_ENABLED=false
export PATH=/stubs:/usr/local/bin:$PATH
mkdir -p "/usr/src/kernels/$(uname -r)" "$root/kernel/drivers/video" "$shared" /drivers /stubs /run/nvidia /usr/src/nvidia-test
chmod u+w /usr/bin
touch "$root/vmlinuz" "$root/modules.dep" /tmp/install.sh /usr/local/bin/{extract-vmlinux,vgpu-util} /usr/bin/unzboot
touch /usr/src/nvidia-test/nv-p2p.c

cat > "/drivers/NVIDIA-Linux-x86_64-$DRIVER_VERSION.run" <<'RUNFILE'
#!/bin/sh
set -eu
test "$1" = -x
tree=${0##*/}
tree=${tree%.run}
test "$tree" = "NVIDIA-Linux-x86_64-${DRIVER_VERSION}${TEST_RUNFILE_SUFFIX:-}"
mkdir -p "$tree/kernel-open/nvidia" "$tree/kernel/nvidia"
echo open > "$tree/kernel-open/flavor"
echo proprietary > "$tree/kernel/flavor"
touch "$tree/kernel-open/nvidia/nv-p2p.c" "$tree/kernel/nvidia/nv-p2p.c"
RUNFILE
cp "/drivers/NVIDIA-Linux-x86_64-$DRIVER_VERSION.run" /tmp/test-runfile
cp /tmp/test-runfile "/drivers/NVIDIA-Linux-x86_64-$DRIVER_VERSION-grid.run"
cat > /usr/local/bin/vgpu-util <<'STUB'
#!/bin/sh
test "$1" = count || exit 1
echo "NUM_OF_VGPU_DEVICES=${TEST_VGPU_COUNT:-0}"
STUB
chmod +x /usr/local/bin/vgpu-util

cat > /usr/local/bin/nvidia-driver <<'STUB'
#!/bin/bash
echo "$1" >> /tmp/driver-actions
if [[ "$1" == build ]]; then
    echo fixture > "/lib/modules/$(uname -r)/kernel/drivers/video/nvidia.ko"
fi
STUB
cat > /stubs/cat <<'STUB'
#!/bin/bash
if [[ "$1" == /proc/driver/nvidia/version ]]; then
    exec /usr/bin/cat /tmp/nvidia-version
fi
exec /usr/bin/cat "$@"
STUB
cat > /stubs/make <<'STUB'
#!/bin/bash
set -eu
case "$2" in
    /usr/src/nvidia-"$DRIVER_VERSION")
        [[ "$1" == -C && "${!#}" == modules && " $* " == *" NV_KERNEL_MODULES=nvidia "* ]]
        [[ " $* " == *" KERNEL_UNAME=$(uname -r) "* && "$(< "$2/flavor")" == "$TEST_KERNEL_FLAVOR" ]]
        [[ "/lib/modules/$(uname -r)/build" -ef "/usr/src/kernels/$(uname -r)" ]]
        echo gpu-inputs >> /tmp/driver-actions
        echo fixture-gpu > "$2/nvidia.ko" ;;
    */gds-nvidia-fs/src)
        test -s "/lib/modules/$(uname -r)/updates/dkms/nvidia.ko"
        if [[ ! -f /tmp/omit-object ]]; then echo fixture-nvfs > "$2/nvidia-fs.ko"; fi ;;
    */gdrcopy) mkdir -p "$2/src/gdrdrv"; echo fixture-gdrdrv > "$2/src/gdrdrv/gdrdrv.ko" ;;
    *) exit 9 ;;
esac
STUB
printf '#!/bin/bash\ntype -P "$1"\n' > /stubs/which
printf '#!/bin/bash\necho "builtin test"\n' > /stubs/modprobe
printf '#!/bin/bash\nexec /usr/bin/sleep 0.05\n' > /stubs/sleep
chmod +x /stubs/* /usr/local/bin/nvidia-driver

start_toolkit() {
    "$shared/ocp_dtk_entrypoint" dtk-build-driver > /tmp/toolkit.log 2>&1 &
    toolkit_pid=$!
}
stop_toolkit() {
    kill "$toolkit_pid"
    wait "$toolkit_pid" || true
}
await_file() {
    for ((i=0; i<200; i++)); do
        if [[ -f "$1" ]]; then return; fi
        /usr/bin/sleep 0.05
    done
    cat /tmp/toolkit.log >&2
    return 1
}
reset_pod() {
    rm -rf "$shared"
    if [[ -L "$root/build" ]]; then rm "$root/build"; fi
    mkdir "$shared"
    : > /tmp/driver-actions
}
for scenario in rhel8:grid-only rhel9:passthrough rhel10:mixed-guest rhel10:mixed-passthrough; do
    variant=${scenario%%:*}
    cp /tmp/test-runfile "/drivers/NVIDIA-Linux-x86_64-$DRIVER_VERSION.run"
    export DRIVER_TYPE=passthrough TEST_RUNFILE_SUFFIX="" TEST_VGPU_COUNT=0
    case "${scenario#*:}" in
        grid-only)
            export DRIVER_TYPE=vgpu TEST_RUNFILE_SUFFIX=-grid TEST_VGPU_COUNT=1
            rm "/drivers/NVIDIA-Linux-x86_64-$DRIVER_VERSION.run" ;;
        mixed-guest) export DRIVER_TYPE=vgpu TEST_RUNFILE_SUFFIX=-grid TEST_VGPU_COUNT=1 ;;
        mixed-passthrough) export DRIVER_TYPE=vgpu ;;
    esac
    if [[ "$variant" == rhel8 ]]; then
        export TEST_KERNEL_FLAVOR=proprietary
        echo "NVRM version: NVIDIA UNIX x86_64 Kernel Module  $DRIVER_VERSION" > /tmp/nvidia-version
    else
        export TEST_KERNEL_FLAVOR=open
        echo "NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  $DRIVER_VERSION" > /tmp/nvidia-version
    fi
    cp "/repo/$variant/"{ocp_dtk_entrypoint,common.sh} /usr/local/bin/
    reset_pod
    echo "$DRIVER_CONFIG_DIGEST" > /run/nvidia/nvidia-driver.state
    GDS_ENABLED=false ocp_dtk_entrypoint nv-ctr-run-with-dtk >/tmp/driver.log 2>&1
    [[ "$(cat /tmp/driver-actions)" == init && ! -e "$shared/dir_prepared" ]]

    # Both sidecars are configured. Only GDRCopy initially requests a build.
    export GDRCOPY_ENABLED=true
    ocp_dtk_entrypoint nv-ctr-run-with-dtk >/tmp/driver.log 2>&1
    [[ "$(< "$shared/dir_prepared")" == "reuse $DRIVER_CONFIG_DIGEST" ]]
    [[ -s "$shared/env" && -x "$shared/ocp_dtk_entrypoint" ]]
    start_toolkit
    await_file "$shared/driver_build_started"
    [[ ! -f "$shared/driver_built" && ! -f "$shared/nvidia_fs_built" ]]
    mkdir "$shared/gdrcopy"
    touch "$shared/gdrcopy/Makefile"
    await_file "$shared/gdrcopy_built"
    [[ -s "$shared/gdrcopy/src/gdrdrv/gdrdrv.ko" && ! -e "$shared/nvidia_fs_built" ]]

    # A later GDS container restart needs a build in the same Pod.
    mkdir -p "$shared/gds-nvidia-fs/src"
    touch "$shared/gds-nvidia-fs/src/Makefile"
    await_file "$shared/nvidia_fs_built"
    [[ "$(< "$shared/gds-nvidia-fs/src/nvidia-fs.ko")" == fixture-nvfs ]]
    [[ "$(< /tmp/driver-actions)" == $'init\ninit\ngpu-inputs' ]]
    [[ "$(< "$root/updates/dkms/nvidia.ko")" == fixture-gpu ]]
    stop_toolkit

    # Reject a stale completion file and a compiler that produced no object.
    rm "$shared/gds-nvidia-fs/src/nvidia-fs.ko"
    touch /tmp/omit-object
    start_toolkit
    if wait "$toolkit_pid"; then exit 1; fi
    [[ ! -e "$shared/nvidia_fs_built" ]]
    rm /tmp/omit-object
    start_toolkit
    await_file "$shared/nvidia_fs_built"
    [[ -s "$shared/gds-nvidia-fs/src/nvidia-fs.ko" ]]
    stop_toolkit

    # Cold paths still test a clean toolkit filesystem in this single container.
    rm -rf "$root/updates/dkms"
    for state in changed missing; do
        reset_pod
        if [[ "$state" == changed ]]; then
            echo old > /run/nvidia/nvidia-driver.state
        else
            rm -f /run/nvidia/nvidia-driver.state
        fi
        export GDRCOPY_ENABLED=false
        ocp_dtk_entrypoint nv-ctr-run-with-dtk >/tmp/driver.log 2>&1 &
        driver_pid=$!
        await_file "$shared/dir_prepared"
        [[ "$(< "$shared/dir_prepared")" == "build $DRIVER_CONFIG_DIGEST" ]]
        mkdir -p "$shared/gds-nvidia-fs/src"
        touch "$shared/gds-nvidia-fs/src/Makefile"
        start_toolkit
        await_file "$shared/nvidia_fs_built"
        wait "$driver_pid"
        [[ "$(cat /tmp/driver-actions)" == $'build\nload' ]]
        stop_toolkit
    done
    echo "PASS $scenario"
done
CASES
