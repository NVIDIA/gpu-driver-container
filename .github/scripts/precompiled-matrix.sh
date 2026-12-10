#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE=$1

selected_driver_branch=${SELECTED_DRIVER_BRANCH:-all}
selected_dist=${SELECTED_DIST:-all}
selected_kernel_flavor=${SELECTED_KERNEL_FLAVOR:-all}
mapfile -t pinned_kernel_versions < <(tr -s ',[:space:]' '\n' <<<"${PINNED_KERNEL_VERSIONS:-}" | awk 'NF && !seen[$0]++')

exit_with_error() {
  echo "::error::$1" >&2
  exit 1
}

# Same rule as a GitHub matrix exclude: a key the rule leaves out matches any value.
list_supported_builds() {
  jq -c '
    .exclude_precompiled_build_matrix as $exclude_rules
    | [{driver_branch: .driver_branch[], flavor: .kernel_flavors[], dist: .dist[], lts_kernel: .lts_kernel[]}]
    | map(select(. as $build | any($exclude_rules[]; all(to_entries[]; $build[.key] == .value)) | not))
  ' "$CONFIG_FILE"
}

filter_builds_by_selection() {
  local supported_builds=$1
  jq -c \
    --arg driver_branch "$selected_driver_branch" \
    --arg dist "$selected_dist" \
    --arg flavor "$selected_kernel_flavor" '
    map(select(
      ($driver_branch == "all" or .driver_branch == $driver_branch) and
      ($dist == "all" or .dist == $dist) and
      ($flavor == "all" or .flavor == $flavor)
    ))
  ' <<<"$supported_builds"
}

builds_for_pinned_kernels() {
  local selected_builds=$1 kernel_version builds_for_kernel pinned_builds='[]'
  shift
  for kernel_version in "$@"; do
    if [[ ! "$kernel_version" =~ ^([0-9]+\.[0-9]+)\.[0-9]+-[0-9]+-(.+)$ ]]; then
      exit_with_error "kernel ${kernel_version} is not a kernel version like 6.8.0-1040-aws"
    fi
    builds_for_kernel=$(jq -c \
      --arg lts_kernel "${BASH_REMATCH[1]}" \
      --arg flavor "${BASH_REMATCH[2]}" \
      --arg kernel_version "$kernel_version" '
      map(select(.lts_kernel == $lts_kernel and .flavor == $flavor) | . + {pinned_kernel_version: $kernel_version})
    ' <<<"$selected_builds")
    if [[ "$builds_for_kernel" == "[]" ]]; then
      exit_with_error "kernel ${kernel_version} matches no build of the selected driver branch, dist and kernel flavor"
    fi
    pinned_builds=$(jq -c --argjson builds_for_kernel "$builds_for_kernel" '. + $builds_for_kernel' <<<"$pinned_builds")
  done
  echo "$pinned_builds"
}

print_outputs() {
  local build_matrix=$1
  echo "build_matrix=$build_matrix"
  echo "driver_branch=$(jq -c 'map(.driver_branch) | unique' <<<"$build_matrix")"
  echo "kernel_flavors=$(jq -c 'map(.flavor) | unique' <<<"$build_matrix")"
  echo "dist=$(jq -c 'map(.dist) | unique' <<<"$build_matrix")"
  echo "lts_kernel=$(jq -c 'map(.lts_kernel) | unique' <<<"$build_matrix")"
  echo "has_pinned_kernels=$(jq 'any(.[]; has("pinned_kernel_version"))' <<<"$build_matrix")"
  echo "exclude_build_matrix_pairs=$(jq -c '.exclude_build_matrix_pairs' "$CONFIG_FILE")"
  echo "exclude_precompiled_e2e_matrix=$(jq -c '.exclude_precompiled_e2e_matrix' "$CONFIG_FILE")"
  echo "platforms=$(jq -c '.platforms' "$CONFIG_FILE")"
}

supported_builds=$(list_supported_builds)
selected_builds=$(filter_builds_by_selection "$supported_builds")
build_matrix=$selected_builds
if [[ ${#pinned_kernel_versions[@]} -gt 0 ]]; then
  if [[ "$selected_dist" == all ]]; then
    exit_with_error "kernel-versions needs one dist, not all"
  fi
  build_matrix=$(builds_for_pinned_kernels "$selected_builds" "${pinned_kernel_versions[@]}")
fi
if [[ "$build_matrix" == "[]" ]]; then
  exit_with_error "nothing to build for this selection"
fi
print_outputs "$build_matrix"
