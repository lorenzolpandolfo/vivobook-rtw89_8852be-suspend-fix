#!/bin/bash
set -euo pipefail

readonly hook_dir="/usr/lib/systemd/system-sleep"
readonly hook_path="$hook_dir/fix-wifi.sh"
readonly wifi_module="rtw89_8852be"
readonly wifi_pci_vendor="0x10ec"
readonly wifi_pci_device="0xb852"
readonly udev_rules_dir="/etc/udev/rules.d"
readonly udev_rule_path="$udev_rules_dir/99-vivobook-wifi-d3cold.rules"

opt_dry_run=false
opt_uninstall=false
temp_dir=""

info() {
  echo "==> $*"
}

warn() {
  echo "Warning: $*" >&2
}

fail() {
  echo "Error: $*" >&2
  exit 1
}

cleanup() {
  if [[ -n "$temp_dir" && -d "$temp_dir" ]]; then
    rm -rf -- "$temp_dir"
  fi
}
trap cleanup EXIT

ensure_temp_dir() {
  if [[ -z "$temp_dir" ]]; then
    temp_dir=$(mktemp -d)
  fi
}

usage() {
  cat <<'EOF'
Usage: wifi-sleep.sh [OPTIONS]

Installs a systemd-sleep hook (fix-wifi.sh) to unload and reload the
rtw89_8852be Wi-Fi driver across suspend/resume, and installs a udev rule
(/etc/udev/rules.d/99-vivobook-wifi-d3cold.rules) disabling PCIe D3cold for
the Realtek RTL8852BE Wi-Fi adapter and its parent Root Port.

Options:
  --dry-run      Preview changes without modifying the system
  --uninstall    Remove the installed systemd-sleep hook and udev rule
  -h, --help     Show this help message and exit
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)
        opt_dry_run=true
        shift
        ;;
      --uninstall)
        opt_uninstall=true
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        fail "Unknown option: $1 (use --help for usage)."
        ;;
    esac
  done
}

run_root() {
  if [[ "$opt_dry_run" == true ]]; then
    info "[dry-run] $*"
    return 0
  fi

  if [[ "$EUID" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

render_hook() {
  cat <<'EOF'
#!/bin/bash
set -u

PATH="/usr/sbin:/usr/bin:/sbin:/bin"
readonly wifi_module="rtw89_8852be"

unload_module() {
  local attempt

  if [[ ! -d "/sys/module/${wifi_module}" ]]; then
    return 0
  fi

  for attempt in 1 2 3; do
    if modprobe -r "$wifi_module"; then
      return 0
    fi
    sleep 0.2
  done

  echo "fix-wifi: failed to unload ${wifi_module} before sleep" >&2
  return 0
}

load_module() {
  if [[ -d "/sys/module/${wifi_module}" ]]; then
    return 0
  fi

  if ! modprobe "$wifi_module"; then
    echo "fix-wifi: failed to reload ${wifi_module} after resume" >&2
  fi
}

case "${1:-}" in
  pre)
    unload_module
    ;;
  post)
    load_module
    ;;
esac
EOF
}

install_hook() {
  local tmp_file current_mode

  command -v modprobe >/dev/null 2>&1 || fail "modprobe command not found."

  if ! modinfo "$wifi_module" >/dev/null 2>&1; then
    warn "Kernel module '$wifi_module' was not found for $(uname -r); installing hook anyway."
  fi

  if [[ ! -d "$hook_dir" ]]; then
    info "Creating $hook_dir..."
    run_root mkdir -p "$hook_dir"
  fi

  ensure_temp_dir
  tmp_file="$temp_dir/fix-wifi.sh"
  render_hook > "$tmp_file"
  bash -n "$tmp_file" || fail "Generated hook failed syntax check."

  if [[ -f "$hook_path" ]] && cmp -s "$hook_path" "$tmp_file"; then
    current_mode=$(stat -c '%a' "$hook_path")
    if [[ "$current_mode" != "755" ]]; then
      info "Fixing permissions on $hook_path ($current_mode -> 755)..."
      run_root chmod 0755 "$hook_path"
    else
      info "$hook_path is already up to date."
    fi
    return 0
  fi

  if [[ "$opt_dry_run" == true ]]; then
    if [[ -f "$hook_path" ]]; then
      info "[dry-run] Would update $hook_path:"
      diff -u "$hook_path" "$tmp_file" || true
    else
      info "[dry-run] Would create $hook_path (0755):"
      cat "$tmp_file"
    fi
    return 0
  fi

  info "Installing $hook_path..."
  run_root tee "$hook_path" < "$tmp_file" >/dev/null
  run_root chmod 0755 "$hook_path"

  if command -v restorecon >/dev/null 2>&1; then
    run_root restorecon "$hook_path" >/dev/null 2>&1 || true
  fi

  info "fix-wifi.sh installed successfully! You may suspend the system to test it."
}

uninstall_hook() {
  if [[ -e "$hook_path" ]]; then
    info "Removing $hook_path..."
    run_root rm -f -- "$hook_path"
  else
    info "$hook_path is not installed."
  fi
}

tokens_contain() {
  local needle="$1"
  local item
  shift

  for item in "$@"; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done

  return 1
}

collect_wifi_pci_devices() {
  local dev drv vendor_id device_id real_dev parent
  local -a devices=()

  for dev in /sys/bus/pci/devices/*; do
    [[ -e "$dev" ]] || continue

    drv=""
    if [[ -L "$dev/driver" ]]; then
      drv=$(basename "$(readlink -f "$dev/driver")")
    fi

    vendor_id=""
    device_id=""
    [[ -r "$dev/vendor" ]] && vendor_id=$(<"$dev/vendor")
    [[ -r "$dev/device" ]] && device_id=$(<"$dev/device")

    if [[ "$drv" != "$wifi_module" && ( "$vendor_id" != "$wifi_pci_vendor" || "$device_id" != "$wifi_pci_device" ) ]]; then
      continue
    fi

    real_dev=$(readlink -f "$dev")
    [[ -r "$real_dev/vendor" && -r "$real_dev/device" && -e "$real_dev/d3cold_allowed" ]] || continue

    parent=$(dirname "$real_dev")
    if [[ -r "$parent/vendor" && -r "$parent/device" && -e "$parent/d3cold_allowed" ]]; then
      if ! tokens_contain "$parent" "${devices[@]+"${devices[@]}"}"; then
        devices+=("$parent")
      fi
    fi

    if ! tokens_contain "$real_dev" "${devices[@]+"${devices[@]}"}"; then
      devices+=("$real_dev")
    fi
  done

  if [[ ${#devices[@]} -eq 0 ]]; then
    return 1
  fi

  printf '%s\n' "${devices[@]}"
}

render_wifi_udev_rules() {
  local dev pair vendor_id device_id
  local -a devices=()
  local -a pairs=()

  mapfile -t devices < <(collect_wifi_pci_devices || true)
  for dev in "${devices[@]+"${devices[@]}"}"; do
    vendor_id=$(<"$dev/vendor")
    device_id=$(<"$dev/device")
    pair="${vendor_id}:${device_id}"
    if ! tokens_contain "$pair" "${pairs[@]+"${pairs[@]}"}"; then
      pairs+=("$pair")
    fi
  done

  if [[ ${#pairs[@]} -eq 0 ]]; then
    warn "RTL8852BE PCIe device not detected; installing fallback udev rule for ${wifi_pci_vendor}:${wifi_pci_device} (Root Port not auto-detected)."
    pairs+=("${wifi_pci_vendor}:${wifi_pci_device}")
  fi

  echo "# Disable PCIe D3cold for Realtek RTL8852BE Wi-Fi and its Root Port (s2idle suspend fix)"
  for pair in "${pairs[@]}"; do
    vendor_id="${pair%%:*}"
    device_id="${pair#*:}"
    printf 'ACTION=="add|change", SUBSYSTEM=="pci", ATTR{vendor}=="%s", ATTR{device}=="%s", ATTR{d3cold_allowed}="0"\n' "$vendor_id" "$device_id"
  done
}

wifi_d3cold_pending() {
  local dev val
  local -a devices=()

  mapfile -t devices < <(collect_wifi_pci_devices || true)
  for dev in "${devices[@]+"${devices[@]}"}"; do
    [[ -r "$dev/d3cold_allowed" ]] || continue
    val=$(<"$dev/d3cold_allowed")
    if [[ "$val" != "0" ]]; then
      return 0
    fi
  done

  return 1
}

reload_pci_udev() {
  if ! command -v udevadm >/dev/null 2>&1; then
    warn "udevadm command not found; reload PCI udev rules manually or reboot."
    return 0
  fi

  info "Reloading and triggering PCI udev rules..."
  run_root udevadm control --reload-rules
  run_root udevadm trigger --subsystem-match=pci
}

install_wifi_udev_rule() {
  local tmp_file current_mode

  ensure_temp_dir
  tmp_file="$temp_dir/99-vivobook-wifi-d3cold.rules"
  render_wifi_udev_rules > "$tmp_file"

  if [[ -f "$udev_rule_path" ]] && cmp -s "$udev_rule_path" "$tmp_file"; then
    current_mode=$(stat -c '%a' "$udev_rule_path")
    if [[ "$current_mode" != "644" ]]; then
      info "Fixing permissions on $udev_rule_path ($current_mode -> 644)..."
      run_root chmod 0644 "$udev_rule_path"
    else
      info "$udev_rule_path is already up to date."
    fi
    if wifi_d3cold_pending; then
      reload_pci_udev
    fi
    return 0
  fi

  if [[ "$opt_dry_run" == true ]]; then
    if [[ -f "$udev_rule_path" ]]; then
      info "[dry-run] Would update $udev_rule_path:"
      diff -u "$udev_rule_path" "$tmp_file" || true
    else
      info "[dry-run] Would create $udev_rule_path (0644):"
      cat "$tmp_file"
    fi
    reload_pci_udev
    return 0
  fi

  if [[ ! -d "$udev_rules_dir" ]]; then
    info "Creating $udev_rules_dir..."
    run_root mkdir -p "$udev_rules_dir"
  fi

  info "Installing $udev_rule_path..."
  run_root tee "$udev_rule_path" < "$tmp_file" >/dev/null
  run_root chmod 0644 "$udev_rule_path"

  if command -v restorecon >/dev/null 2>&1; then
    run_root restorecon "$udev_rule_path" >/dev/null 2>&1 || true
  fi

  reload_pci_udev
}

uninstall_wifi_udev_rule() {
  if [[ -e "$udev_rule_path" ]]; then
    info "Removing $udev_rule_path..."
    run_root rm -f -- "$udev_rule_path"
    if command -v udevadm >/dev/null 2>&1; then
      info "Reloading udev rules..."
      run_root udevadm control --reload-rules
    fi
    info "Reboot to restore default PCIe D3cold state (d3cold_allowed=1) for Wi-Fi devices."
  else
    info "$udev_rule_path is not installed."
  fi
}

main() {
  parse_args "$@"

  if [[ "$opt_uninstall" == true ]]; then
    uninstall_hook
    uninstall_wifi_udev_rule
  else
    install_hook
    install_wifi_udev_rule
  fi
}

if [[ "${WIFI_SLEEP_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
