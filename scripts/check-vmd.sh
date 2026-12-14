#!/bin/bash
set -euo pipefail

readonly vmd_driver_dir="${CHECK_VMD_DRIVER_DIR:-/sys/bus/pci/drivers/vmd}"
readonly pci_devices_dir="${CHECK_VMD_DEVICES_DIR:-/sys/bus/pci/devices}"

opt_quiet=false

fail() {
  echo "Error: $*" >&2
  exit 2
}

usage() {
  cat <<'EOF'
Usage: check-vmd.sh [OPTIONS]

Checks whether Intel VMD (Volume Management Device) is enabled.
The ASUS Vivobook generally works better with Intel VMD disabled in BIOS/UEFI.

Options:
  -q, --quiet    Suppress output (exit code only: 0 = disabled, 1 = enabled)
  -h, --help     Show this help message and exit
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -q|--quiet)
        opt_quiet=true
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

is_vmd_enabled() {
  local entry

  if [[ -d "$vmd_driver_dir" ]]; then
    for entry in "$vmd_driver_dir"/[0-9a-fA-F]*; do
      if [[ -e "$entry" ]]; then
        return 0
      fi
    done
  fi

  if [[ -d "$pci_devices_dir" ]]; then
    for entry in "$pci_devices_dir"/1000[0-9a-fA-F]:*; do
      if [[ -e "$entry" ]]; then
        return 0
      fi
    done
  fi

  if [[ "${CHECK_VMD_SKIP_LSPCI:-0}" != "1" ]] && command -v lspci >/dev/null 2>&1; then
    if lspci 2>/dev/null | grep -qi 'Volume Management Device'; then
      return 0
    fi
  fi

  return 1
}

main() {
  parse_args "$@"

  if is_vmd_enabled; then
    if [[ "$opt_quiet" == false ]]; then
      echo "[WARN] Intel VMD is ENABLED. Disable Intel VMD in BIOS/UEFI for better Vivobook stability and suspend/resume compatibility."
    fi
    exit 1
  fi

  if [[ "$opt_quiet" == false ]]; then
    echo "[OK] Intel VMD is disabled."
  fi
  exit 0
}

if [[ "${CHECK_VMD_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
