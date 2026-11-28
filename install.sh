#!/usr/bin/env bash
# RF-OS setup script: installs a DragonOS-like core RF/SDR tool set on Debian
# or ParrotOS (ARM64 or AMD64) using native distribution packages.
#
# Package selection lives in profiles/*.conf, not in this file, so day-to-day
# maintenance usually means editing a profile rather than touching this script.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/external.sh
source "$SCRIPT_DIR/lib/external.sh"
# shellcheck source=lib/hooks.sh
source "$SCRIPT_DIR/lib/hooks.sh"
# shellcheck source=lib/verify.sh
source "$SCRIPT_DIR/lib/verify.sh"

DRY_RUN=0
ASSUME_YES=0
SKIP_VOLK=0
SKIP_APT_UPDATE=0
SKIP_VERIFY=0
ALLOW_MISSING_REQUIRED=0
UPDATE_EXTERNAL=0
SELECT_ALL=0
LIST_PROFILES=0
VERIFY_ONLY=0
declare -a CLI_PROFILES=()
declare -a SELECTED_PROFILES=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Install a DragonOS-like core RF/SDR tool set on Debian or ParrotOS (ARM64/AMD64).

Options:
  -p, --profile NAME           Select a profile (repeatable). See --list-profiles.
  -a, --all                    Select every available profile.
  -y, --yes                    Non-interactive: skip confirmation prompts, use defaults.
  -n, --dry-run                Show what would happen without changing the system.
      --no-volk                Skip running volk_profile after the GNU Radio profile installs.
      --no-apt-update          Skip 'apt-get update' before resolving packages.
      --no-verify              Skip post-install verification.
      --allow-missing-required Downgrade missing required packages to warnings instead of aborting.
      --update-external        Reinstall or refresh external (non-apt) tools even if already present.
                               For github_release recipes this re-fetches whatever is tagged 'latest';
                               for git_clone recipes it fast-forwards the checkout in /opt/rf-tools;
                               for pipx recipes pinned to a specific version or tag it just reinstalls
                               that same pinned version (useful for repairing a broken install, not for
                               tracking upstream -- bump the recipe's PIP_SPEC for that).
      --list-profiles          List available profiles and exit.
      --verify-only            Verify selected (or all) profiles against what is already installed, then exit.
  -h, --help                   Show this help message and exit.

If no profile flags are given and stdin is a terminal, you will be prompted to
pick profiles interactively. The 'base' profile is always included automatically
unless you explicitly select profiles without it.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--profile)
        [[ $# -ge 2 ]] || die "--profile requires a value."
        CLI_PROFILES+=("$2")
        shift 2
        ;;
      -a|--all)                   SELECT_ALL=1; shift ;;
      -y|--yes)                   ASSUME_YES=1; shift ;;
      -n|--dry-run)               DRY_RUN=1; shift ;;
      --no-volk)                  SKIP_VOLK=1; shift ;;
      --no-apt-update)            SKIP_APT_UPDATE=1; shift ;;
      --no-verify)                SKIP_VERIFY=1; shift ;;
      --allow-missing-required)   ALLOW_MISSING_REQUIRED=1; shift ;;
      --update-external)          UPDATE_EXTERNAL=1; shift ;;
      --list-profiles)            LIST_PROFILES=1; shift ;;
      --verify-only)              VERIFY_ONLY=1; shift ;;
      -h|--help)                  usage; exit 0 ;;
      *)                          die "Unknown option: $1 (see --help)" ;;
    esac
  done
}

list_profiles() {
  log_section "Available profiles"
  local name
  for name in "${PROFILE_ORDER[@]}"; do
    printf '  %-16s %s\n' "$name" "${PROFILE_DESCRIPTIONS[$name]}"
  done
}

select_profiles_interactive() {
  log_section "Select profiles to install"
  local i name
  for i in "${!PROFILE_ORDER[@]}"; do
    printf '  %2d) %-16s %s\n' "$((i + 1))" "${PROFILE_ORDER[$i]}" "${PROFILE_DESCRIPTIONS[${PROFILE_ORDER[$i]}]}"
  done
  printf '   a) all profiles\n'
  printf '\nEnter numbers separated by spaces, "a" for all, or press Enter for the recommended set:\n> '

  local reply
  read -r reply
  reply="${reply,,}"

  if [[ "$reply" == "a" ]]; then
    SELECTED_PROFILES=("${PROFILE_ORDER[@]}")
    return 0
  fi

  if [[ -z "$reply" ]]; then
    local -a recommended=(base gnuradio sdr-hardware decoders ham-radio wireless analysis)
    local -a filtered=()
    for name in "${PROFILE_ORDER[@]}"; do
      local sel
      for sel in "${recommended[@]}"; do
        if [[ "$name" == "$sel" ]]; then
          filtered+=("$name")
          break
        fi
      done
    done
    SELECTED_PROFILES=("${filtered[@]}")
    return 0
  fi

  local -A seen=()
  local choice
  for choice in $reply; do
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#PROFILE_ORDER[@]} )); then
      name="${PROFILE_ORDER[$((choice - 1))]}"
      if [[ -z "${seen[$name]+x}" ]]; then
        SELECTED_PROFILES+=("$name")
        seen["$name"]=1
      fi
    else
      log_warn "Ignoring invalid selection: $choice"
    fi
  done

  [[ ${#SELECTED_PROFILES[@]} -gt 0 ]] || die "No valid profiles selected."
}

determine_selected_profiles() {
  if [[ $SELECT_ALL -eq 1 ]]; then
    SELECTED_PROFILES=("${PROFILE_ORDER[@]}")
    return 0
  fi

  if [[ ${#CLI_PROFILES[@]} -gt 0 ]]; then
    local name existing already
    for name in "${CLI_PROFILES[@]}"; do
      profile_exists "$name" || die "Unknown profile: $name (see --list-profiles)"
      already=0
      for existing in "${SELECTED_PROFILES[@]}"; do
        if [[ "$existing" == "$name" ]]; then
          already=1
          break
        fi
      done
      [[ $already -eq 0 ]] && SELECTED_PROFILES+=("$name")
    done
    return 0
  fi

  if [[ -t 0 && $ASSUME_YES -ne 1 ]]; then
    select_profiles_interactive
    return 0
  fi

  die "No profiles selected. Use --profile NAME (repeatable), --all, or run interactively from a terminal."
}

ensure_base_profile() {
  local name
  for name in "${SELECTED_PROFILES[@]}"; do
    [[ "$name" == "base" ]] && return 0
  done
  if profile_exists base; then
    log_info "Auto-including the 'base' profile (compilers and shared utilities)."
    SELECTED_PROFILES=("base" "${SELECTED_PROFILES[@]}")
  fi
}

confirm_before_install() {
  [[ "$ASSUME_YES" -eq 1 || "$DRY_RUN" -eq 1 ]] && return 0
  [[ -t 0 ]] || return 0

  log_section "Ready to install"
  log_info "Profiles: ${SELECTED_PROFILES[*]}"
  log_info "Resolved packages: ${#PACKAGES_TO_INSTALL[@]}"
  if [[ ${#EXTERNAL_TOOLS_TO_INSTALL[@]} -gt 0 ]]; then
    log_info "External (non-apt) tools: ${EXTERNAL_TOOLS_TO_INSTALL[*]}"
  fi
  printf '%s' "Proceed? [Y/n] "
  local reply
  read -r reply
  if [[ "${reply,,}" == "n" ]]; then
    die "Cancelled by user."
  fi
}

main() {
  parse_args "$@"
  detect_os
  detect_arch
  detect_privilege
  load_profiles "$SCRIPT_DIR/profiles"
  load_external_recipes "$SCRIPT_DIR/external"

  log_info "Detected $OS_ID ${OS_VERSION_ID:-} (${OS_CODENAME:-unknown codename}) on $ARCH."

  if [[ $LIST_PROFILES -eq 1 ]]; then
    list_profiles
    exit 0
  fi

  determine_selected_profiles
  ensure_base_profile

  if [[ $VERIFY_ONLY -eq 1 ]]; then
    if verify_selected_profiles; then
      exit 0
    else
      exit 1
    fi
  fi

  prime_sudo
  apt_update

  local name
  for name in "${SELECTED_PROFILES[@]}"; do
    resolve_profile_packages "$name"
  done

  if [[ ${#MISSING_REQUIRED[@]} -gt 0 ]]; then
    log_error "Missing required packages:"
    for name in "${MISSING_REQUIRED[@]}"; do
      log_error "  - $name"
    done
    if [[ $ALLOW_MISSING_REQUIRED -ne 1 ]]; then
      die "Aborting. Re-run with --allow-missing-required to install everything else anyway."
    fi
    log_warn "Continuing despite missing required packages (--allow-missing-required)."
  fi

  confirm_before_install
  install_packages
  install_external_tools
  run_profile_hooks

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "Skipping verification: --dry-run does not change the system, so there is nothing to verify."
  elif [[ $SKIP_VERIFY -ne 1 ]]; then
    verify_selected_profiles || log_warn "Verification reported failures; see the output above."
  fi

  log_section "Done"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "Dry run complete. Profiles that would be installed: ${SELECTED_PROFILES[*]}"
  else
    log_info "Profiles installed: ${SELECTED_PROFILES[*]}"
  fi
  log_info "Packages resolved: ${#PACKAGES_TO_INSTALL[@]}"
  if [[ ${#SKIPPED_PACKAGES[@]} -gt 0 ]]; then
    log_warn "Skipped optional packages (unavailable on $OS_ID/$ARCH): ${SKIPPED_PACKAGES[*]}"
  fi
  if [[ ${#SKIPPED_EXTERNAL_TOOLS[@]} -gt 0 ]]; then
    log_warn "Skipped external (non-apt) tools: ${SKIPPED_EXTERNAL_TOOLS[*]}"
  fi
}

main "$@"
