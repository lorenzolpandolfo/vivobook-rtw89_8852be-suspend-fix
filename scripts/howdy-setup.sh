#!/bin/bash
set -euo pipefail

readonly copr_repo="alvarogarinf/howdy"
readonly pam_module_path="/usr/lib64/security/pam_howdy.so"
readonly pam_howdy_line="auth        sufficient    pam_howdy.so"
readonly howdy_config="/etc/howdy/config.ini"
readonly pam_sudo="/etc/pam.d/sudo"
readonly pam_sudo_vendor="/usr/lib/pam.d/sudo"
readonly pam_gdm="/etc/pam.d/gdm-password"
readonly pam_gdm_vendor="/usr/lib/pam.d/gdm-password"

opt_device=""
opt_no_confirmation=""
opt_user=""
opt_skip_install=false
opt_skip_enroll=false
opt_dry_run=false

target_user=""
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
Usage: howdy-setup.sh [OPTIONS]

Automates Howdy 3.0.0 facial authentication setup on Fedora with GNOME:
  - Installs howdy and howdy-selinux from COPR (alvarogarinf/howdy)
  - Detects the IR camera and updates /etc/howdy/config.ini
  - Configures /etc/pam.d/sudo and /etc/pam.d/gdm-password with pam_howdy.so
  - Verifies the howdy SELinux module and face model permissions (0644)

Options:
  --device <path>               Override camera device path
  --no-confirmation <true|false>
                                Set core.no_confirmation in config.ini
  --user <username>             Target user for enrollment and model permissions
  --skip-install                Skip COPR/DNF package installation
  --skip-enroll                 Skip interactive face enrollment (howdy add)
  --dry-run                     Show planned changes without modifying files
  -h, --help                    Show this help message and exit
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --device)
        [[ $# -ge 2 ]] || fail "--device requires a path argument."
        opt_device="$2"
        shift 2
        ;;
      --no-confirmation)
        [[ $# -ge 2 ]] || fail "--no-confirmation requires true or false."
        case "$2" in
          true|false)
            opt_no_confirmation="$2"
            ;;
          *)
            fail "--no-confirmation must be 'true' or 'false' (got '$2')."
            ;;
        esac
        shift 2
        ;;
      --user)
        [[ $# -ge 2 ]] || fail "--user requires a username argument."
        opt_user="$2"
        shift 2
        ;;
      --skip-install)
        opt_skip_install=true
        shift
        ;;
      --skip-enroll)
        opt_skip_enroll=true
        shift
        ;;
      --dry-run)
        opt_dry_run=true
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

resolve_target_user() {
  if [[ -n "$opt_user" ]]; then
    target_user="$opt_user"
  elif [[ "$EUID" -eq 0 && -n "${SUDO_USER:-}" ]]; then
    target_user="$SUDO_USER"
  else
    target_user="${USER:-$(id -un)}"
  fi

  if [[ -z "$target_user" || "$target_user" == "root" ]]; then
    fail "Could not determine a non-root user. Run without root or pass --user <username>."
  fi

  id "$target_user" >/dev/null 2>&1 || fail "User '$target_user' does not exist."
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

selinux_is_active() {
  command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null || echo Disabled)" != "Disabled" ]]
}

get_ini_value() {
  local key="$1"
  local line val

  [[ -f "$howdy_config" ]] || return 1

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=(.*)$ ]]; then
      val="${BASH_REMATCH[1]}"
      val="${val#"${val%%[![:space:]]*}"}"
      val="${val%"${val##*[![:space:]]}"}"
      printf '%s\n' "$val"
      return 0
    fi
  done < "$howdy_config"

  return 1
}

ensure_howdy_installed() {
  local need_install=false
  local packages=(howdy)

  if [[ "$opt_skip_install" == true ]]; then
    info "Skipping package installation (--skip-install)."
    return 0
  fi

  if ! rpm -q howdy >/dev/null 2>&1 || [[ ! -f "$pam_module_path" ]]; then
    need_install=true
  fi

  if selinux_is_active; then
    packages+=(howdy-selinux)
    if ! rpm -q howdy-selinux >/dev/null 2>&1; then
      need_install=true
    fi
  fi

  if [[ "$need_install" == false ]]; then
    info "Howdy packages and $pam_module_path are already installed."
    return 0
  fi

  command -v dnf >/dev/null 2>&1 || fail "dnf is required to install Howdy on Fedora."

  info "Enabling COPR repository $copr_repo and installing ${packages[*]}..."
  run_root dnf copr enable -y "$copr_repo"
  run_root dnf install -y "${packages[@]}"

  if [[ "$opt_dry_run" == false && ! -f "$pam_module_path" ]]; then
    fail "Expected $pam_module_path after installation, but it was not found."
  fi
}

detect_camera_device() {
  local p target name current_device
  local fallback=""
  local -a candidates=()

  if [[ -n "$opt_device" ]]; then
    if [[ ! -e "$opt_device" ]]; then
      if [[ "$opt_dry_run" == true ]]; then
        warn "Specified device $opt_device does not exist."
      else
        fail "Specified camera device does not exist: $opt_device"
      fi
    fi
    printf '%s\n' "$opt_device"
    return 0
  fi

  for p in /dev/v4l/by-path/*-usb-*-video-index0 /dev/v4l/by-path/*-video-index0; do
    [[ -e "$p" ]] || continue
    candidates+=("$p")
  done

  for p in "${candidates[@]}"; do
    if [[ -z "$fallback" ]]; then
      fallback="$p"
    fi

    target=$(basename "$(readlink -f "$p")")
    if [[ -r "/sys/class/video4linux/$target/name" ]]; then
      name=$(<"/sys/class/video4linux/$target/name")
      if [[ "${name,,}" =~ (^|[^a-z])(ir|infrared)([^a-z]|$) ]]; then
        printf '%s\n' "$p"
        return 0
      fi
    fi
  done

  current_device=$(get_ini_value "device_path" || true)
  if [[ -n "$current_device" && "$current_device" != "none" && -e "$current_device" ]]; then
    printf '%s\n' "$current_device"
    return 0
  fi

  if [[ -n "$fallback" ]]; then
    warn "No dedicated IR camera detected; falling back to $fallback. Verify with 'sudo howdy test'."
    printf '%s\n' "$fallback"
    return 0
  fi

  fail "No V4L camera device found under /dev/v4l/by-path/. Connect a camera or pass --device <path>."
}

configure_howdy() {
  local selected_device current_device current_nc

  selected_device=$(detect_camera_device)
  info "Selected camera device: $selected_device"

  if [[ ! -f "$howdy_config" ]]; then
    if [[ "$opt_dry_run" == true ]]; then
      info "[dry-run] Would configure device_path=$selected_device in $howdy_config"
      return 0
    fi
    fail "Configuration file not found: $howdy_config"
  fi

  current_device=$(get_ini_value "device_path" || true)
  if [[ "$current_device" != "$selected_device" ]]; then
    info "Updating device_path in $howdy_config..."
    run_root howdy -U "$target_user" set device_path "$selected_device"
  else
    info "device_path is already set to $selected_device."
  fi

  if [[ -n "$opt_no_confirmation" ]]; then
    current_nc=$(get_ini_value "no_confirmation" || true)
    if [[ "$current_nc" != "$opt_no_confirmation" ]]; then
      info "Updating no_confirmation to $opt_no_confirmation in $howdy_config..."
      run_root howdy -U "$target_user" set no_confirmation "$opt_no_confirmation"
    else
      info "no_confirmation is already set to $opt_no_confirmation."
    fi
  fi
}

check_authselect_safety() {
  local current_profile

  if ! command -v authselect >/dev/null 2>&1; then
    return 0
  fi

  current_profile=$(authselect current 2>/dev/null || true)
  if [[ "$current_profile" == *with-pam-u2f-2fa* ]]; then
    fail "authselect has with-pam-u2f-2fa enabled. Adding 'auth sufficient pam_howdy.so' would bypass your mandatory second factor."
  fi
}

render_pam_file() {
  local pam_file="$1"
  local line
  local -a original=()
  local -a filtered=()
  local -a auth_lines=()
  local has_legacy=false
  local has_selinux_permit=false
  local has_auth=false
  local inserted=false
  local already_placed=false
  local howdy_count=0

  while IFS= read -r line || [[ -n "$line" ]]; do
    original+=("$line")
    if [[ "$line" =~ ^[[:space:]]*auth[[:space:]].*pam_python\.so.*howdy ]]; then
      has_legacy=true
      continue
    fi
    if [[ "$line" =~ ^[[:space:]]*auth[[:space:]].*pam_howdy\.so ]]; then
      howdy_count=$((howdy_count + 1))
      auth_lines+=("$line")
      continue
    fi

    if [[ "$line" =~ ^[[:space:]]*auth[[:space:]] ]]; then
      has_auth=true
      auth_lines+=("$line")
      if [[ "$line" =~ pam_selinux_permit\.so ]]; then
        has_selinux_permit=true
      fi
    fi

    filtered+=("$line")
  done < "$pam_file"

  if [[ "$has_auth" == false ]]; then
    fail "No 'auth' lines found in $pam_file; refusing to modify."
  fi

  if [[ "$has_legacy" == false && "$howdy_count" -eq 1 ]]; then
    if [[ "$has_selinux_permit" == false && "${auth_lines[0]}" =~ ^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_howdy\.so([[:space:]]|$) ]]; then
      already_placed=true
    elif [[ "$has_selinux_permit" == true && "${#auth_lines[@]}" -ge 2 && "${auth_lines[0]}" =~ pam_selinux_permit\.so && "${auth_lines[1]}" =~ ^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_howdy\.so([[:space:]]|$) ]]; then
      already_placed=true
    fi
  fi

  if [[ "$already_placed" == true ]]; then
    printf '%s\n' "${original[@]}"
    return 0
  fi

  for line in "${filtered[@]}"; do
    if [[ "$inserted" == false && "$has_selinux_permit" == false && "$line" =~ ^[[:space:]]*auth[[:space:]] ]]; then
      printf '%s\n' "$pam_howdy_line"
      inserted=true
    fi

    printf '%s\n' "$line"

    if [[ "$inserted" == false && "$has_selinux_permit" == true && "$line" =~ ^[[:space:]]*auth[[:space:]].*pam_selinux_permit\.so ]]; then
      printf '%s\n' "$pam_howdy_line"
      inserted=true
    fi
  done
}

configure_pam_file() {
  local pam_file="$1"
  local vendor_file="${2:-}"
  local source_file=""
  local tmp_file

  if [[ -f "$pam_file" ]]; then
    source_file="$pam_file"
  elif [[ -n "$vendor_file" && -f "$vendor_file" ]]; then
    source_file="$vendor_file"
  else
    fail "PAM file not found: $pam_file"
  fi

  ensure_temp_dir
  tmp_file="$temp_dir/$(basename "$pam_file").rendered"

  render_pam_file "$source_file" > "$tmp_file"

  if [[ ! -s "$tmp_file" ]] || ! grep -q 'pam_howdy\.so' "$tmp_file"; then
    fail "Rendered PAM output for $pam_file is invalid."
  fi

  if [[ -f "$pam_file" ]] && cmp -s "$pam_file" "$tmp_file"; then
    info "$pam_file is already configured."
    return 0
  fi

  if [[ "$opt_dry_run" == true ]]; then
    if [[ "$source_file" != "$pam_file" ]]; then
      info "[dry-run] Would create $pam_file from $source_file:"
    else
      info "[dry-run] Would update $pam_file:"
    fi
    diff -u "$source_file" "$tmp_file" || true
    return 0
  fi

  if [[ "$source_file" != "$pam_file" ]]; then
    info "Creating $pam_file from $source_file..."
    run_root install -m 0644 "$tmp_file" "$pam_file"
  else
    info "Updating $pam_file..."
    run_root tee "$pam_file" < "$tmp_file" >/dev/null
  fi
}

verify_selinux() {
  if ! selinux_is_active; then
    return 0
  fi

  if [[ "$opt_dry_run" == true ]]; then
    info "[dry-run] Would verify SELinux module 'howdy' via: semodule -l"
    return 0
  fi

  if run_root semodule -l | grep -qx "howdy"; then
    info "SELinux module 'howdy' is loaded."
  else
    warn "SELinux module 'howdy' was not found. Reinstall it with: sudo dnf reinstall -y howdy-selinux"
    warn "If GDM or sudo fails under SELinux, inspect denials with: sudo ausearch -m avc -ts recent"
  fi
}

ensure_face_enrolled() {
  local model_path="/etc/howdy/models/${target_user}.dat"
  local current_mode

  if [[ ! -s "$model_path" ]]; then
    if [[ "$opt_skip_enroll" == true ]]; then
      info "Skipping face enrollment (--skip-enroll)."
    elif [[ "$opt_dry_run" == true ]]; then
      info "[dry-run] Would enroll face for '$target_user' via: howdy -U $target_user add"
    elif [[ -t 0 ]]; then
      info "No face model found for '$target_user'. Starting enrollment..."
      run_root howdy -U "$target_user" add
    else
      warn "Non-interactive shell: run 'sudo howdy -U $target_user add && sudo chmod 0644 $model_path' manually."
    fi
  else
    info "Face model already exists at $model_path."
  fi

  if [[ -f "$model_path" ]]; then
    current_mode=$(stat -c '%a' "$model_path")
    if [[ "$current_mode" != "644" ]]; then
      info "Fixing permissions on $model_path ($current_mode -> 644)..."
      run_root chmod 0644 "$model_path"
    fi
  fi
}

main() {
  parse_args "$@"
  resolve_target_user

  ensure_howdy_installed
  configure_howdy
  check_authselect_safety
  configure_pam_file "$pam_sudo" "$pam_sudo_vendor"

  if [[ -f "$pam_gdm" || -f "$pam_gdm_vendor" ]]; then
    configure_pam_file "$pam_gdm" "$pam_gdm_vendor"
  else
    warn "$pam_gdm (and $pam_gdm_vendor) not found; skipping GDM configuration."
  fi

  verify_selinux
  ensure_face_enrolled

  info "Howdy setup complete."
  info "Test in a NEW terminal with 'sudo -i' (keep another root shell open while testing), or run 'sudo howdy test'."
}

if [[ "${HOWDY_SETUP_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
