#!/bin/bash
set -euo pipefail

readonly kernel_args_list=("nvme_core.default_ps_max_latency_us=0" "pcie_aspm=off")
readonly kernel_args="${kernel_args_list[*]}"
readonly grub_defaults="/etc/default/grub"

opt_dry_run=false
opt_mode="add"
grub_update_command=()
temp_dir=""

parsed_lhs=""
parsed_quote=""
parsed_value=""
parsed_comment=""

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
Usage: suspend-freeze.sh [OPTIONS]

Adds NVMe and PCIe ASPM kernel parameters (nvme_core.default_ps_max_latency_us=0
pcie_aspm=off) to prevent freezes and unexpected restarts after long suspend.

Options:
  --dry-run      Preview planned changes without modifying the system
  --uninstall    Remove the added kernel parameters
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
        opt_mode="remove"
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

args_active_in_cmdline() {
  local arg
  local -a cmd_tokens=()

  [[ -r /proc/cmdline ]] || return 1
  read -ra cmd_tokens < /proc/cmdline || return 1

  for arg in "${kernel_args_list[@]}"; do
    if ! tokens_contain "$arg" "${cmd_tokens[@]+"${cmd_tokens[@]}"}"; then
      return 1
    fi
  done

  return 0
}

detect_grub_update_command() {
  local command config

  if command -v update-grub >/dev/null 2>&1; then
    grub_update_command=(update-grub)
    return 0
  fi

  for command in grub2-mkconfig grub-mkconfig; do
    if ! command -v "$command" >/dev/null 2>&1; then
      continue
    fi

    for config in /boot/grub2/grub.cfg /boot/grub/grub.cfg; do
      if [[ -f "$config" ]]; then
        grub_update_command=("$command" -o "$config")
        return 0
      fi
      if [[ "$opt_dry_run" == false ]] && run_root test -f "$config" 2>/dev/null; then
        grub_update_command=("$command" -o "$config")
        return 0
      fi
    done
  done

  fail "No supported GRUB update command/configuration found. Install grubby or configure the kernel arguments manually."
}

parse_grub_assignment() {
  local line="$1"
  local key raw_rhs
  local quoted_value="^[[:space:]]*([\"'])(.*)([\"'])[[:space:]]*(#.*)?$"

  if [[ ! "$line" =~ ^[[:space:]]*(GRUB_CMDLINE_LINUX_DEFAULT|GRUB_CMDLINE_LINUX)[[:space:]]*=(.*)$ ]]; then
    return 1
  fi

  key="${BASH_REMATCH[1]}"
  raw_rhs="${BASH_REMATCH[2]}"
  parsed_lhs="${line%%=*}"

  if [[ ! "$raw_rhs" =~ $quoted_value ]]; then
    echo "Error: Expected a quoted, single-line $key assignment." >&2
    return 1
  fi

  parsed_quote="${BASH_REMATCH[1]}"
  parsed_value="${BASH_REMATCH[2]}"
  parsed_comment="${BASH_REMATCH[4]:-}"

  if [[ "$parsed_quote" != "${BASH_REMATCH[3]}" ]]; then
    echo "Error: Mismatched quotes in $key." >&2
    return 1
  fi

  return 0
}

render_grub_defaults() {
  local mode="$1"
  local input_file="${2:-$grub_defaults}"
  local line target_key="" new_val arg token
  local has_default=false
  local has_linux=false
  local -a lines=()
  local -a linux_tokens=()
  local -a tokens=()
  local -a kept=()

  while IFS= read -r line || [[ -n "$line" ]]; do
    lines+=("$line")
    if [[ "$line" =~ ^[[:space:]]*GRUB_CMDLINE_LINUX_DEFAULT[[:space:]]*= ]]; then
      has_default=true
    elif [[ "$line" =~ ^[[:space:]]*GRUB_CMDLINE_LINUX[[:space:]]*= ]]; then
      has_linux=true
      if parse_grub_assignment "$line" 2>/dev/null; then
        read -ra linux_tokens <<< "$parsed_value" || true
      fi
    fi
  done < "$input_file"

  if [[ "$mode" == "add" ]]; then
    if [[ "$has_default" == true ]]; then
      target_key="GRUB_CMDLINE_LINUX_DEFAULT"
    elif [[ "$has_linux" == true ]]; then
      target_key="GRUB_CMDLINE_LINUX"
    fi
  fi

  if [[ ${#lines[@]} -gt 0 ]]; then
    for line in "${lines[@]}"; do
      if [[ "$mode" == "add" && -n "$target_key" && "$line" =~ ^[[:space:]]*${target_key}[[:space:]]*= ]]; then
        parse_grub_assignment "$line" || return 1
        tokens=()
        read -ra tokens <<< "$parsed_value" || true

        for arg in "${kernel_args_list[@]}"; do
          if tokens_contain "$arg" "${tokens[@]+"${tokens[@]}"}"; then
            continue
          fi
          if [[ "$target_key" == "GRUB_CMDLINE_LINUX_DEFAULT" ]] && tokens_contain "$arg" "${linux_tokens[@]+"${linux_tokens[@]}"}"; then
            continue
          fi
          tokens+=("$arg")
        done

        new_val="${tokens[*]+"${tokens[*]}"}"
        printf '%s=%s%s%s%s\n' "$parsed_lhs" "$parsed_quote" "$new_val" "$parsed_quote" "${parsed_comment:+ $parsed_comment}"
      elif [[ "$mode" == "remove" && "$line" =~ ^[[:space:]]*(GRUB_CMDLINE_LINUX_DEFAULT|GRUB_CMDLINE_LINUX)[[:space:]]*= ]]; then
        parse_grub_assignment "$line" || return 1
        tokens=()
        kept=()
        read -ra tokens <<< "$parsed_value" || true

        for token in "${tokens[@]+"${tokens[@]}"}"; do
          if ! tokens_contain "$token" "${kernel_args_list[@]}"; then
            kept+=("$token")
          fi
        done

        new_val="${kept[*]+"${kept[*]}"}"
        printf '%s=%s%s%s%s\n' "$parsed_lhs" "$parsed_quote" "$new_val" "$parsed_quote" "${parsed_comment:+ $parsed_comment}"
      else
        printf '%s\n' "$line"
      fi
    done
  fi

  if [[ "$mode" == "add" && -z "$target_key" ]]; then
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="%s"\n' "$kernel_args"
  fi
}

apply_grub_fallback() {
  local mode="$1"
  local tmp_file

  [[ -f "$grub_defaults" ]] || fail "$grub_defaults was not found. Install grubby or configure the kernel arguments manually."

  ensure_temp_dir
  tmp_file="$temp_dir/grub.rendered"
  render_grub_defaults "$mode" "$grub_defaults" > "$tmp_file" || fail "Could not update GRUB defaults."

  if cmp -s "$grub_defaults" "$tmp_file"; then
    info "$grub_defaults is already up to date."
    return 0
  fi

  if [[ "$opt_dry_run" == true ]]; then
    info "[dry-run] Would update $grub_defaults:"
    diff -u "$grub_defaults" "$tmp_file" || true
    return 0
  fi

  detect_grub_update_command
  info "Updating $grub_defaults..."
  run_root tee "$grub_defaults" < "$tmp_file" >/dev/null
  info "Regenerating GRUB configuration..."
  run_root "${grub_update_command[@]}"
}

main() {
  parse_args "$@"

  if command -v grubby >/dev/null 2>&1; then
    if [[ "$opt_mode" == "remove" ]]; then
      info "Removing kernel parameters via grubby..."
      run_root grubby --update-kernel=ALL --remove-args="$kernel_args"
    else
      info "Ensuring kernel parameters are present via grubby..."
      run_root grubby --update-kernel=ALL --args="$kernel_args"
    fi
  else
    apply_grub_fallback "$opt_mode"
  fi

  if [[ "$opt_dry_run" == true ]]; then
    info "Dry-run complete; no changes were made."
    return 0
  fi

  if [[ "$opt_mode" == "remove" ]]; then
    info "Kernel parameters removed. Restart the notebook for the change to take effect."
  elif args_active_in_cmdline; then
    info "Kernel parameters are configured and already active in the current boot."
  else
    info "Kernel parameters added. Restart the notebook for the change to take effect."
  fi
}

if [[ "${SUSPEND_FREEZE_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
