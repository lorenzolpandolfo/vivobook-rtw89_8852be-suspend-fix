#!/bin/bash
set -euo pipefail

readonly hook_dir="/usr/lib/systemd/system-sleep"
readonly hook_path="$hook_dir/fix-wifi.sh"
readonly wifi_module="rtw89_8852be"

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

Installs a systemd-sleep hook to unload and reload the rtw89_8852be Wi-Fi driver
across suspend/resume.

Options:
  --dry-run      Preview changes without modifying the system
  --uninstall    Remove the installed systemd-sleep hook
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

main() {
  parse_args "$@"

  if [[ "$opt_uninstall" == true ]]; then
    uninstall_hook
  else
    install_hook
  fi
}

if [[ "${WIFI_SLEEP_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
