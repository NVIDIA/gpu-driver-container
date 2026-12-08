#!/usr/bin/env bash
# Exercise a configured GDS + GDRCopy driver Pod on an OpenShift QA node.
# The crio and kubelet cases require SSH access to restart the named service.
set -euo pipefail

if [[ $# -ne 6 ]]; then
    echo "Usage: $0 {cuda|doca|both|crio|kubelet} NODE GPU_NAMESPACE GPU_SELECTOR DOCA_NAMESPACE DOCA_SELECTOR" >&2
    exit 2
fi
mode=$1 node=$2 gpu_ns=$3 gpu_selector=$4 doca_ns=$5 doca_selector=$6
case "$mode" in cuda|doca|both|crio|kubelet) ;; *) exit 2 ;; esac

# Select by node as well as labels so deletions cannot fan out to a DaemonSet.
pod() {
    local ns=$1 selector=$2
    oc get pods --request-timeout=20s -n "$ns" -l "$selector" --field-selector "spec.nodeName=$node" -o json |
        jq -er '[.items[] | select(.metadata.deletionTimestamp == null)] |
            select(length == 1) | .[0] |
            select(.status.phase == "Running" and
                   any(.status.conditions[]?; .type == "Ready" and .status == "True")) |
            [.metadata.name, .metadata.uid] | @tsv'
}

gpu=$(pod "$gpu_ns" "$gpu_selector")
doca=$(pod "$doca_ns" "$doca_selector")
old_gpu=${gpu#*$'\t'}
old_doca=${doca#*$'\t'}

check_gds() {
    local gpu_pod=$1 require_reuse=$2
    oc exec --pod-running-timeout=20s -n "$gpu_ns" "$gpu_pod" -c nvidia-fs-ctr -- bash -ec '
        shared=/mnt/shared-nvidia-driver-toolkit
        root=${NVIDIA_DRIVER_ROOT:-/run/nvidia/driver}
        [[ "$root$shared" -ef "$shared" ]]
        [[ "$(< /sys/module/nvidia_fs/version)" == "$GDS_VERSION" ]]
        if [[ "$1" == true ]]; then
            digest=$(< /run/nvidia/nvidia-driver.state)
            [[ -n "$digest" && "$(< "$shared/dir_prepared")" == "reuse $digest" ]]
        fi
        major=$(awk '\''$2 == "nvidia-fs" {print $1; exit}'\'' /proc/devices)
        [[ "$major" =~ ^[0-9]+$ ]]
        for minor in {0..15}; do
            node="$root/dev/nvidia-fs$minor"
            printf -v expected "%x:%x" "$major" "$minor"
            [[ -c "$node" && "$(stat -c "%t:%T" "$node")" == "$expected" ]]
            [[ "/dev/nvidia-fs$minor" -ef "$node" ]]
            exec 3<>"/dev/nvidia-fs$minor"
            exec 3>&-
        done
    ' bash "$require_reuse"
}

# Establish that this is the four-container configuration from the report.
gpu_name=${gpu%$'\t'*}
oc get pod --request-timeout=20s -n "$gpu_ns" "$gpu_name" -o json |
    jq -e '([.spec.containers[].name] | sort) ==
        (["nvidia-driver-ctr","nvidia-fs-ctr","nvidia-gdrcopy-ctr","openshift-driver-toolkit-ctr"] | sort)' >/dev/null
check_gds "$gpu_name" false

delete_pod() {
    oc delete pod -n "$1" "$2" --force --grace-period=0 --wait=false
}
require_reuse=true
case "$mode" in
    cuda) delete_pod "$gpu_ns" "$gpu_name" ;;
    doca) delete_pod "$doca_ns" "${doca%$'\t'*}" ;;
    both)
        delete_pod "$gpu_ns" "$gpu_name" & gpu_delete=$!
        delete_pod "$doca_ns" "${doca%$'\t'*}" & doca_delete=$!
        wait "$gpu_delete"
        wait "$doca_delete"
        ;;
    crio|kubelet)
        ssh -o BatchMode=yes -- "$node" sudo -n systemctl restart "$mode"
        require_reuse=false  # runtime restarts may retain the same Pod and its build
        ;;
esac

deadline=$((SECONDS + ${TIMEOUT_SECONDS:-900}))
while (( SECONDS < deadline )); do
    if gpu=$(pod "$gpu_ns" "$gpu_selector") && doca=$(pod "$doca_ns" "$doca_selector"); then
        new_gpu=${gpu#*$'\t'}
        new_doca=${doca#*$'\t'}
        # The reported DOCA-only trigger serializes DOCA recovery and replaces the
        # CUDA pod. Checking its UID prevents an early pass on the original pod.
        if [[ "$require_reuse" == false || "$new_gpu" != "$old_gpu" ]] &&
           [[ "$mode" != both && "$mode" != doca || "$new_doca" != "$old_doca" ]] &&
           check_gds "${gpu%$'\t'*}" "$require_reuse"; then
            echo "PASS $mode on $node, driver Pod ${gpu%$'\t'*} ($new_gpu)"
            exit 0
        fi
    fi
    sleep 5
done
echo "Driver and DOCA Pods did not recover with usable GDS devices after $mode on $node" >&2
exit 1
