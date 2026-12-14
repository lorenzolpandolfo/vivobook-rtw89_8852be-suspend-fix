#!/bin/bash
set -euo pipefail

readonly repo_raw_base="https://raw.githubusercontent.com/lorenzolpandolfo/vivobook-rtw89_8852be-suspend-fix/main"

if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
else
  script_dir=""
fi

readonly patch_ids=(wifi-fix suspend-fix howdy-setup)
readonly patch_names=(
  "Wi-Fi resume fix (rtw89_8852be + D3cold)"
  "Long-suspend resume fix (NVMe & PCIe D3cold)"
  "Howdy facial authentication (Fedora + GNOME)"
)
readonly patch_scripts=(
  "wifi-sleep.sh"
  "suspend-freeze.sh"
  "howdy-setup.sh"
)

opt_install=false
last_status=""
last_detail=""
cursor_hidden=false

fail() {
  echo "Error: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: run.sh [OPTIONS]

Checks applied Vivobook patches or interactively selects patches to install.

Options:
  -i, --install    Open interactive menu to select and install patches
  -h, --help       Show this help message and exit

Without -i, checks and prints the status of all patches and Intel VMD.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -i|--install)
        opt_install=true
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

restore_cursor() {
  if [[ "$cursor_hidden" == true ]]; then
    printf '\033[?25h'
    cursor_hidden=false
  fi
}

run_repo_script() {
  local script_name="$1"

  if [[ -n "$script_dir" && -f "$script_dir/scripts/$script_name" ]]; then
    bash "$script_dir/scripts/$script_name"
  else
    command -v curl >/dev/null 2>&1 || fail "curl is required to fetch $script_name."
    bash -c "$(curl -fsSL "$repo_raw_base/scripts/$script_name")"
  fi
}

resolve_current_user() {
  if [[ "$EUID" -eq 0 && -n "${SUDO_USER:-}" ]]; then
    printf '%s\n' "$SUDO_USER"
  else
    printf '%s\n' "${USER:-$(id -un)}"
  fi
}

get_howdy_ini_value() {
  local key="$1"
  local config="/etc/howdy/config.ini"
  local line val

  [[ -f "$config" ]] || return 1

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=(.*)$ ]]; then
      val="${BASH_REMATCH[1]}"
      val="${val#"${val%%[![:space:]]*}"}"
      val="${val%"${val##*[![:space:]]}"}"
      printf '%s\n' "$val"
      return 0
    fi
  done < "$config"

  return 1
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

file_has_cmdline_arg() {
  local file="$1"
  local arg="$2"
  local escaped="${arg//./\\.}"

  [[ -r "$file" ]] && grep -Eq "(^|[[:space:]\"'])${escaped}([[:space:]\"']|$)" "$file"
}

check_wifi_fix() {
  local hook="/usr/lib/systemd/system-sleep/fix-wifi.sh"
  local udev_rule="/etc/udev/rules.d/99-vivobook-wifi-d3cold.rules"
  local -a missing=()

  if ! { [[ -x "$hook" ]] && grep -q 'rtw89_8852be' "$hook" 2>/dev/null; }; then
    missing+=("sleep-hook")
  fi

  if ! { [[ -r "$udev_rule" ]] && grep -q 'd3cold_allowed' "$udev_rule" 2>/dev/null; }; then
    missing+=("udev-d3cold")
  fi

  if [[ ${#missing[@]} -eq 0 ]]; then
    last_status="applied"
    last_detail="sleep hook and D3cold udev rule active"
  elif [[ ${#missing[@]} -eq 2 ]]; then
    last_status="not_applied"
    last_detail="sleep hook and D3cold udev rule not found"
  else
    last_status="partial"
    last_detail="missing: ${missing[*]}"
  fi
}

check_suspend_fix() {
  local arg
  local udev_rule="/etc/udev/rules.d/99-vivobook-nvme-d3cold.rules"
  local kernel_cmdline="/etc/kernel/cmdline"
  local grub_cfg="/etc/default/grub"
  local -a required_args=("nvme_core.default_ps_max_latency_us=0" "pcie_aspm=off" "nvme.noacpi=1")
  local -a cmd_tokens=()
  local -a missing_active=()
  local -a missing_items=()
  local active_count=0
  local configured_count=0
  local udev_ok=false

  if [[ -r /proc/cmdline ]]; then
    read -ra cmd_tokens < /proc/cmdline || true
  fi

  for arg in "${required_args[@]}"; do
    if tokens_contain "$arg" "${cmd_tokens[@]+"${cmd_tokens[@]}"}"; then
      active_count=$((active_count + 1))
    else
      missing_active+=("$arg")
    fi

    if file_has_cmdline_arg "$kernel_cmdline" "$arg" || file_has_cmdline_arg "$grub_cfg" "$arg"; then
      configured_count=$((configured_count + 1))
    fi
  done

  if [[ -r "$udev_rule" ]] && grep -q 'd3cold_allowed' "$udev_rule" 2>/dev/null; then
    udev_ok=true
  fi

  if [[ "$active_count" -eq ${#required_args[@]} && "$udev_ok" == true ]]; then
    last_status="applied"
    last_detail="kernel args and D3cold udev rule active"
    return
  fi

  if [[ "$configured_count" -eq ${#required_args[@]} && "$udev_ok" == true ]]; then
    last_status="pending"
    last_detail="configured; reboot required for kernel args"
    return
  fi

  if [[ "$active_count" -eq 0 && "$configured_count" -eq 0 && "$udev_ok" == false ]]; then
    last_status="not_applied"
    last_detail="kernel args and D3cold udev rule not found"
    return
  fi

  missing_items=("${missing_active[@]+"${missing_active[@]}"}")
  if [[ "$udev_ok" == false ]]; then
    missing_items+=("udev-d3cold")
  fi

  last_status="partial"
  last_detail="missing: ${missing_items[*]}"
}

check_howdy_setup() {
  local current_user device_path
  local passed=0
  local total=0
  local -a missing=()

  current_user=$(resolve_current_user)

  total=$((total + 1))
  if rpm -q howdy >/dev/null 2>&1 && [[ -f /usr/lib64/security/pam_howdy.so ]]; then
    passed=$((passed + 1))
  else
    missing+=("package")
  fi

  total=$((total + 1))
  if [[ -r /etc/pam.d/sudo ]] && grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_howdy\.so([[:space:]]|$)' /etc/pam.d/sudo; then
    passed=$((passed + 1))
  else
    missing+=("pam-sudo")
  fi

  if [[ -f /etc/pam.d/gdm-password || -f /usr/lib/pam.d/gdm-password ]]; then
    total=$((total + 1))
    if [[ -r /etc/pam.d/gdm-password ]] && grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_howdy\.so([[:space:]]|$)' /etc/pam.d/gdm-password; then
      passed=$((passed + 1))
    else
      missing+=("pam-gdm")
    fi
  fi

  total=$((total + 1))
  device_path=$(get_howdy_ini_value "device_path" || true)
  if [[ -n "$device_path" && "$device_path" != "none" ]]; then
    passed=$((passed + 1))
  else
    missing+=("camera-config")
  fi

  total=$((total + 1))
  if [[ -s "/etc/howdy/models/${current_user}.dat" ]]; then
    passed=$((passed + 1))
  else
    missing+=("face-model")
  fi

  if [[ "$passed" -eq "$total" ]]; then
    last_status="applied"
    last_detail="PAM, camera, and face model ready"
  elif [[ "$passed" -eq 0 ]]; then
    last_status="not_applied"
    last_detail="not installed or configured"
  else
    last_status="partial"
    last_detail="missing: ${missing[*]}"
  fi
}

check_patch_by_id() {
  local id="$1"

  case "$id" in
    wifi-fix)
      check_wifi_fix
      ;;
    suspend-fix)
      check_suspend_fix
      ;;
    howdy-setup)
      check_howdy_setup
      ;;
    *)
      fail "Unknown patch id: $id"
      ;;
  esac
}

check_vmd_status() {
  local entry

  if [[ -n "$script_dir" && -f "$script_dir/scripts/check-vmd.sh" ]]; then
    bash "$script_dir/scripts/check-vmd.sh" --quiet
    return $?
  fi

  if [[ -d /sys/bus/pci/drivers/vmd ]]; then
    for entry in /sys/bus/pci/drivers/vmd/[0-9a-fA-F]*; do
      [[ -e "$entry" ]] && return 1
    done
  fi

  if [[ -d /sys/bus/pci/devices ]]; then
    for entry in /sys/bus/pci/devices/1000[0-9a-fA-F]:*; do
      [[ -e "$entry" ]] && return 1
    done
  fi

  if command -v lspci >/dev/null 2>&1 && lspci 2>/dev/null | grep -qi 'Volume Management Device'; then
    return 1
  fi

  return 0
}

format_status_tag() {
  case "$1" in
    applied)     printf '[APPLIED]       ' ;;
    pending)     printf '[PENDING REBOOT]' ;;
    partial)     printf '[PARTIAL]       ' ;;
    not_applied) printf '[NOT APPLIED]   ' ;;
    *)           printf '[UNKNOWN]       ' ;;
  esac
}

print_status() {
  local show_hint="${1:-true}"
  local i tag

  echo "Vivobook patch status:"
  echo ""

  for ((i = 0; i < ${#patch_ids[@]}; i++)); do
    check_patch_by_id "${patch_ids[i]}"
    tag=$(format_status_tag "$last_status")
    printf '  %s %-46s (%s)\n' "$tag" "${patch_names[i]}" "$last_detail"
  done

  echo ""
  if check_vmd_status; then
    echo "  [OK]            Intel VMD (BIOS)                               (disabled)"
  else
    echo "  [WARN]          Intel VMD (BIOS)                               (enabled - disable in BIOS/UEFI)"
  fi

  if [[ "$show_hint" == true ]]; then
    echo ""
    echo "Run './run.sh -i' to interactively select and install patches."
  fi
}

draw_menu() {
  local cursor="$1"
  local i pointer box
  shift
  local -a states=("$@")
  local count=${#patch_ids[@]}

  printf 'Select patches (↑/↓: move, Space: toggle, a: all, Enter: install, q: quit):\033[K\n'
  printf '\033[K\n'

  for ((i = 0; i < count; i++)); do
    if [[ "$i" -eq "$cursor" ]]; then
      pointer=">"
    else
      pointer=" "
    fi

    if [[ "${states[i]}" -eq 1 ]]; then
      box="[*]"
    else
      box="[ ]"
    fi

    printf '%s %s %s [%s]\033[K\n' "$pointer" "$box" "${patch_names[i]}" "${menu_statuses[i]}"
  done
}

select_patches_tui() {
  local count=${#patch_ids[@]}
  local cursor=0
  local menu_lines=$((2 + count))
  local i key seq any_unselected
  local -a selected=()
  local -a chosen_indices=()

  if [[ ! -t 0 || ! -t 1 ]]; then
    fail "Interactive mode (-i) requires a TTY terminal."
  fi

  menu_statuses=()
  for ((i = 0; i < count; i++)); do
    check_patch_by_id "${patch_ids[i]}"
    menu_statuses+=("${last_status//_/ }")
    selected+=(0)
  done

  trap restore_cursor EXIT INT TERM
  printf '\033[?25l'
  cursor_hidden=true

  draw_menu "$cursor" "${selected[@]}"

  while true; do
    IFS= read -rsn1 key || break

    case "$key" in
      "")
        break
        ;;
      " ")
        selected[cursor]=$((1 - selected[cursor]))
        ;;
      k|K)
        cursor=$(( (cursor - 1 + count) % count ))
        ;;
      j|J)
        cursor=$(( (cursor + 1) % count ))
        ;;
      a|A)
        any_unselected=false
        for ((i = 0; i < count; i++)); do
          if [[ "${selected[i]}" -eq 0 ]]; then
            any_unselected=true
            break
          fi
        done
        for ((i = 0; i < count; i++)); do
          if [[ "$any_unselected" == true ]]; then
            selected[i]=1
          else
            selected[i]=0
          fi
        done
        ;;
      q|Q)
        restore_cursor
        echo "Cancelled."
        exit 0
        ;;
      $'\e')
        IFS= read -rsn2 -t 0.05 seq || seq=""
        case "$seq" in
          "[A"|"OA")
            cursor=$(( (cursor - 1 + count) % count ))
            ;;
          "[B"|"OB")
            cursor=$(( (cursor + 1) % count ))
            ;;
          "")
            restore_cursor
            echo "Cancelled."
            exit 0
            ;;
        esac
        ;;
    esac

    printf '\033[%dA' "$menu_lines"
    draw_menu "$cursor" "${selected[@]}"
  done

  restore_cursor
  echo ""

  for ((i = 0; i < count; i++)); do
    if [[ "${selected[i]}" -eq 1 ]]; then
      chosen_indices+=("$i")
    fi
  done

  if [[ ${#chosen_indices[@]} -eq 0 ]]; then
    echo "No patches selected."
    exit 0
  fi

  for i in "${chosen_indices[@]}"; do
    echo "==> Running ${patch_names[i]} (${patch_scripts[i]})..."
    run_repo_script "${patch_scripts[i]}"
    echo ""
  done

  print_status false
}

main() {
  parse_args "$@"

  if [[ "$opt_install" == true ]]; then
    select_patches_tui
  else
    print_status true
  fi
}

if [[ "${RUN_SH_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
