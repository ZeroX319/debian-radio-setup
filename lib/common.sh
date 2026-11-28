#!/usr/bin/env bash
# Shared helpers for the RF-OS setup installer.
# Sourced by install.sh; not meant to be executed directly.
#
# Several variables assigned here (REAL_USER, OS_VERSION_ID, OS_CODENAME,
# DISTRO_FAMILY, PROFILE_VERIFY_*) are intentionally consumed by install.sh,
# lib/hooks.sh, or lib/verify.sh rather than within this file itself. ShellCheck
# checks each file in isolation and cannot see that cross-file usage, so SC2034
# is disabled for the whole file instead of adding noise at every assignment.
# shellcheck disable=SC2034

# --- Logging -----------------------------------------------------------------

if [[ -t 1 ]] && command -v tput >/dev/null 2>&1 && [[ "$(tput colors 2>/dev/null || echo 0)" -ge 8 ]]; then
  C_RESET="$(tput sgr0)"
  C_RED="$(tput setaf 1)"
  C_GREEN="$(tput setaf 2)"
  C_YELLOW="$(tput setaf 3)"
  C_BLUE="$(tput setaf 4)"
  C_BOLD="$(tput bold)"
else
  C_RESET="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_BOLD=""
fi

log_info()    { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
log_success() { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
log_warn()    { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
log_error()   { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
log_section() { printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
die()         { log_error "$*"; exit 1; }

# run_cmd wraps every command that mutates system state so --dry-run can
# intercept it in one place instead of sprinkling conditionals everywhere.
run_cmd() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '%s[dry-run]%s would run: %s\n' "$C_YELLOW" "$C_RESET" "$*"
    return 0
  fi
  "$@"
}

# --- Privilege detection -----------------------------------------------------

detect_privilege() {
  if [[ $EUID -eq 0 ]]; then
    SUDO=""
    REAL_USER="${SUDO_USER:-root}"
  else
    command -v sudo >/dev/null 2>&1 || die "sudo is required but not installed."
    SUDO="sudo"
    REAL_USER="${USER:-$(id -un)}"
  fi
}

prime_sudo() {
  if [[ -n "${SUDO:-}" && "${DRY_RUN:-0}" != "1" ]]; then
    # Probe with a real (but harmless) command first: on some systems sudoers has
    # overlapping rules where 'sudo -v' (no command) matches a password-required
    # rule while actual commands match a later NOPASSWD rule. Checking with a real
    # command avoids a spurious prompt/failure in that case, and only falls back
    # to an interactive 'sudo -v' when passwordless access genuinely isn't available.
    if ! $SUDO -n true 2>/dev/null; then
      log_info "Authenticating with sudo (you may be prompted for your password)..."
      $SUDO -v
    fi
  fi
}

# run_as_real_user executes a command as the non-root user who invoked the
# script, even when the script itself is running under sudo/root. Used for
# things like volk_profile, which writes to the invoking user's home directory.
run_as_real_user() {
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    run_cmd su - "$SUDO_USER" -c "$*"
  else
    run_cmd "$@"
  fi
}

# --- OS / architecture detection ---------------------------------------------

detect_os() {
  if [[ ! -r /etc/os-release ]]; then
    die "Cannot detect OS: /etc/os-release is missing or unreadable."
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_ID_LIKE="${ID_LIKE:-}"
  OS_VERSION_ID="${VERSION_ID:-}"
  OS_CODENAME="${VERSION_CODENAME:-}"

  case "$OS_ID" in
    debian|parrot)
      DISTRO_FAMILY="debian"
      ;;
    *)
      if [[ "$OS_ID_LIKE" == *debian* ]]; then
        DISTRO_FAMILY="debian"
        log_warn "Unrecognized distribution '$OS_ID' treated as Debian-like (ID_LIKE=$OS_ID_LIKE)."
      else
        die "Unsupported distribution: $OS_ID. This installer supports Debian and ParrotOS."
      fi
      ;;
  esac
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)   ARCH="amd64" ;;
    aarch64|arm64)  ARCH="arm64" ;;
    armv7l|armhf)   ARCH="armhf" ;;
    *)              die "Unsupported architecture: $machine" ;;
  esac
}

# --- apt helpers -------------------------------------------------------------

apt_update() {
  if [[ "${SKIP_APT_UPDATE:-0}" == "1" ]]; then
    log_warn "Skipping apt-get update (--no-apt-update)."
    return 0
  fi
  log_info "Refreshing package index..."
  # $SUDO is intentionally unquoted: it is empty when running as root, and an
  # unquoted empty expansion collapses to zero arguments instead of passing ""
  # as a command name to run_cmd.
  # shellcheck disable=SC2086
  run_cmd $SUDO apt-get update -q
}

pkg_available() {
  local pkg="$1" candidate
  candidate="$(apt-cache policy "$pkg" 2>/dev/null | awk '/^  Candidate:/{print $2; exit}')"
  [[ -n "$candidate" && "$candidate" != "(none)" ]]
}

# --- Profile loading ----------------------------------------------------------

declare -gA PROFILE_DESCRIPTIONS=()
declare -gA PROFILE_REQUIRED=()
declare -gA PROFILE_OPTIONAL=()
declare -gA PROFILE_EXTERNAL_TOOLS=()
declare -gA PROFILE_HOOKS=()
declare -gA PROFILE_VERIFY_COMMANDS=()
declare -gA PROFILE_VERIFY_PACKAGES=()
declare -gA PROFILE_VERIFY_SOAPY=()
declare -gA PROFILE_VERIFY_PYMODULES=()
declare -ga PROFILE_ORDER=()

load_profiles() {
  local profile_dir="$1"
  local file name
  [[ -d "$profile_dir" ]] || die "Profile directory not found: $profile_dir"
  shopt -s nullglob
  local -a files=("$profile_dir"/*.conf)
  shopt -u nullglob
  [[ ${#files[@]} -gt 0 ]] || die "No profile files found in $profile_dir"

  # Sort by filename so numeric prefixes (00-, 10-, ...) control ordering.
  local sorted
  while IFS= read -r sorted; do
    file="$sorted"
    name="$(basename "$file" .conf)"
    name="${name#*-}" # strip leading sort prefix, e.g. "00-base" -> "base"
    _load_one_profile "$name" "$file"
    PROFILE_ORDER+=("$name")
  done < <(printf '%s\n' "${files[@]}" | sort)
}

_load_one_profile() {
  local name="$1" file="$2"
  local DESCRIPTION="" REQUIRED="" OPTIONAL="" EXTERNAL_TOOLS="" POST_INSTALL=""
  local VERIFY_COMMANDS="" VERIFY_PACKAGES="" VERIFY_SOAPY="" VERIFY_PYMODULES=""
  # shellcheck disable=SC1090
  source "$file"
  [[ -n "$DESCRIPTION" ]] || die "Profile '$name' ($file) is missing a DESCRIPTION."
  PROFILE_DESCRIPTIONS["$name"]="$DESCRIPTION"
  PROFILE_REQUIRED["$name"]="$REQUIRED"
  PROFILE_OPTIONAL["$name"]="$OPTIONAL"
  PROFILE_EXTERNAL_TOOLS["$name"]="${EXTERNAL_TOOLS:-}"
  PROFILE_HOOKS["$name"]="${POST_INSTALL:-}"
  PROFILE_VERIFY_COMMANDS["$name"]="${VERIFY_COMMANDS:-}"
  PROFILE_VERIFY_PACKAGES["$name"]="${VERIFY_PACKAGES:-}"
  PROFILE_VERIFY_SOAPY["$name"]="${VERIFY_SOAPY:-}"
  PROFILE_VERIFY_PYMODULES["$name"]="${VERIFY_PYMODULES:-}"
}

profile_exists() {
  [[ -n "${PROFILE_DESCRIPTIONS[$1]+x}" ]]
}

# --- External (non-apt) tool recipe loading -----------------------------------
# Recipes live in external/*.conf, one file per tool that cannot be installed
# through apt at all: GitHub release binaries, Python tools published only to
# PyPI or to a git repository, or a source tree that has to be checked out and
# run in place. Like profiles, they are plain Bash variable assignments sourced
# into function-local variables. The single exception is a git_clone recipe's
# RUN field, which is emitted verbatim into the small launcher script the
# installer generates in /usr/local/bin and is therefore interpreted by /bin/sh
# when that launcher is executed -- never by the installer itself. Recipes are
# trusted, reviewed repository content, exactly like the profiles that reference
# them.

declare -gA EXTERNAL_DESCRIPTIONS=()
declare -gA EXTERNAL_TYPES=()
declare -gA EXTERNAL_REPOS=()
declare -gA EXTERNAL_REFS=()
declare -gA EXTERNAL_RUN_CMDS=()
declare -gA EXTERNAL_INSTALL_NAMES=()
declare -gA EXTERNAL_PIP_SPECS=()
declare -gA EXTERNAL_PIPX_ARGS=()
declare -gA EXTERNAL_TOOL_NAMES=()
declare -gA EXTERNAL_APT_PREREQS=()
# Space-separated allow-list of the architectures a recipe supports; empty means
# every architecture this installer supports. Needed for tools whose upstream
# publishes nothing usable on some architectures, so those architectures get a
# clear one-line skip instead of a long, doomed build attempt.
declare -gA EXTERNAL_ARCHES=()
# Keyed by "<recipe>:<arch>" (e.g. "wifit3:arm64") rather than one array per
# architecture, so adding support for another arch later does not require
# declaring a whole new associative array.
declare -gA EXTERNAL_ASSETS=()

load_external_recipes() {
  local recipe_dir="$1"
  # Not fatal if the directory does not exist yet: an install with no external
  # tools at all is still valid, and profiles that don't declare EXTERNAL_TOOLS
  # never touch this.
  [[ -d "$recipe_dir" ]] || return 0
  shopt -s nullglob
  local -a files=("$recipe_dir"/*.conf)
  shopt -u nullglob
  local file name
  for file in "${files[@]}"; do
    name="$(basename "$file" .conf)"
    _load_one_external_recipe "$name" "$file"
  done
}

_load_one_external_recipe() {
  local name="$1" file="$2"
  local DESCRIPTION="" TYPE="" REPO="" REF="" RUN="" INSTALL_NAME="" ARCHES=""
  local PIP_SPEC="" PIPX_ARGS="" TOOL_NAME="" APT_PREREQS=""
  local ASSET_amd64="" ASSET_arm64="" ASSET_armhf=""
  # shellcheck disable=SC1090
  source "$file"
  [[ -n "$DESCRIPTION" ]] || die "External recipe '$name' ($file) is missing a DESCRIPTION."
  [[ -n "$TYPE" ]] || die "External recipe '$name' ($file) is missing a TYPE."
  case "$TYPE" in
    github_release)
      [[ -n "$REPO" ]] || die "External recipe '$name' ($file) is TYPE=github_release but missing a REPO."
      ;;
    pipx)
      [[ -n "$PIP_SPEC" ]] || die "External recipe '$name' ($file) is TYPE=pipx but missing a PIP_SPEC."
      ;;
    git_clone)
      [[ -n "$REPO" ]] || die "External recipe '$name' ($file) is TYPE=git_clone but missing a REPO."
      [[ -n "$RUN" ]] || die "External recipe '$name' ($file) is TYPE=git_clone but missing a RUN."
      ;;
    *)
      die "External recipe '$name' ($file) has unknown TYPE='$TYPE' (expected github_release, pipx, or git_clone)."
      ;;
  esac
  EXTERNAL_DESCRIPTIONS["$name"]="$DESCRIPTION"
  EXTERNAL_TYPES["$name"]="$TYPE"
  EXTERNAL_REPOS["$name"]="${REPO:-}"
  EXTERNAL_REFS["$name"]="${REF:-}"
  EXTERNAL_RUN_CMDS["$name"]="${RUN:-}"
  EXTERNAL_INSTALL_NAMES["$name"]="${INSTALL_NAME:-$name}"
  EXTERNAL_ARCHES["$name"]="${ARCHES:-}"
  EXTERNAL_PIP_SPECS["$name"]="${PIP_SPEC:-}"
  EXTERNAL_PIPX_ARGS["$name"]="${PIPX_ARGS:-}"
  EXTERNAL_TOOL_NAMES["$name"]="${TOOL_NAME:-$name}"
  EXTERNAL_APT_PREREQS["$name"]="${APT_PREREQS:-}"
  # Explicit if-statements rather than '[[ ... ]] && ...' one-liners: when a bare
  # '&&' short-circuit is the last statement in a function, a false test makes the
  # function itself return non-zero, which 'set -e' treats as a fatal error at the
  # call site (this is not an issue for the same idiom used mid-function elsewhere,
  # since later statements reset the exit status -- but these three lines are the
  # very end of the function, so they need the safer form). An if-statement with no
  # else branch always returns 0 when its condition is false.
  if [[ -n "$ASSET_amd64" ]]; then EXTERNAL_ASSETS["$name:amd64"]="$ASSET_amd64"; fi
  if [[ -n "$ASSET_arm64" ]]; then EXTERNAL_ASSETS["$name:arm64"]="$ASSET_arm64"; fi
  if [[ -n "$ASSET_armhf" ]]; then EXTERNAL_ASSETS["$name:armhf"]="$ASSET_armhf"; fi
}

external_recipe_exists() {
  [[ -n "${EXTERNAL_DESCRIPTIONS[$1]+x}" ]]
}

# external_recipe_supports_arch reports whether a recipe applies to the detected
# $ARCH. A recipe with no ARCHES field applies everywhere.
external_recipe_supports_arch() {
  local name="$1" allowed arch
  allowed="${EXTERNAL_ARCHES[$name]:-}"
  [[ -z "$allowed" ]] && return 0
  for arch in $allowed; do
    [[ "$arch" == "$ARCH" ]] && return 0
  done
  return 1
}

# --- Package resolution -------------------------------------------------------

declare -ga PACKAGES_TO_INSTALL=()
declare -ga SKIPPED_PACKAGES=()
declare -ga MISSING_REQUIRED=()
declare -ga EXTERNAL_TOOLS_TO_INSTALL=()
declare -ga SKIPPED_EXTERNAL_TOOLS=()

# _add_skipped_external records why an external tool was not installed, for the
# final summary. Deduplicated because the same tool can be skipped more than
# once when several profiles reference it (for example, two profiles both
# referencing a recipe that does not support this architecture).
_add_skipped_external() {
  local tool="$1" reason="$2" entry existing
  entry="$tool ($reason)"
  for existing in "${SKIPPED_EXTERNAL_TOOLS[@]}"; do
    [[ "$existing" == "$entry" ]] && return 0
  done
  SKIPPED_EXTERNAL_TOOLS+=("$entry")
}

_add_package() {
  local pkg="$1" existing
  for existing in "${PACKAGES_TO_INSTALL[@]}"; do
    [[ "$existing" == "$pkg" ]] && return 0
  done
  PACKAGES_TO_INSTALL+=("$pkg")
}

resolve_profile_packages() {
  local name="$1" pkg tool existing already
  local -a required=() optional=() external_tools=() prereqs=()
  [[ -n "${PROFILE_REQUIRED[$name]:-}" ]] && read -r -a required <<< "${PROFILE_REQUIRED[$name]}"
  [[ -n "${PROFILE_OPTIONAL[$name]:-}" ]] && read -r -a optional <<< "${PROFILE_OPTIONAL[$name]}"
  [[ -n "${PROFILE_EXTERNAL_TOOLS[$name]:-}" ]] && read -r -a external_tools <<< "${PROFILE_EXTERNAL_TOOLS[$name]}"

  log_section "Profile: $name"
  log_info "${PROFILE_DESCRIPTIONS[$name]}"

  for pkg in "${required[@]}"; do
    if pkg_available "$pkg"; then
      _add_package "$pkg"
      log_info "required: $pkg"
    else
      MISSING_REQUIRED+=("$name/$pkg")
      log_error "required package '$pkg' is not available for $OS_ID/$ARCH."
    fi
  done

  for pkg in "${optional[@]}"; do
    if pkg_available "$pkg"; then
      _add_package "$pkg"
      log_info "optional: $pkg"
    else
      SKIPPED_PACKAGES+=("$name/$pkg")
      log_warn "optional package '$pkg' skipped (not available for $OS_ID/$ARCH)."
    fi
  done

  for tool in "${external_tools[@]}"; do
    if ! external_recipe_exists "$tool"; then
      die "Profile '$name' references unknown external tool '$tool' (no matching file in external/)."
    fi
    # Gate on architecture before resolving apt prerequisites, so an unsupported
    # architecture does not install build/runtime libraries for a tool it will
    # never get.
    if ! external_recipe_supports_arch "$tool"; then
      log_warn "external tool '$tool' skipped (not supported on $ARCH; see external/$tool.conf)."
      _add_skipped_external "$tool" "unsupported on $ARCH"
      continue
    fi
    # Deduplicate across profiles the same way determine_selected_profiles() does
    # for CLI-selected profiles: only resolve a recipe's apt prerequisites the
    # first time it is seen, so two profiles referencing the same tool don't log
    # the same prerequisite twice.
    already=0
    for existing in "${EXTERNAL_TOOLS_TO_INSTALL[@]}"; do
      if [[ "$existing" == "$tool" ]]; then
        already=1
        break
      fi
    done
    [[ $already -eq 1 ]] && continue
    EXTERNAL_TOOLS_TO_INSTALL+=("$tool")
    log_info "external tool: $tool (${EXTERNAL_TYPES[$tool]})"

    prereqs=()
    [[ -n "${EXTERNAL_APT_PREREQS[$tool]:-}" ]] && read -r -a prereqs <<< "${EXTERNAL_APT_PREREQS[$tool]}"
    for pkg in "${prereqs[@]}"; do
      if pkg_available "$pkg"; then
        _add_package "$pkg"
        log_info "required (apt prerequisite for external tool '$tool'): $pkg"
      else
        MISSING_REQUIRED+=("external:$tool/$pkg")
        log_error "required package '$pkg' (apt prerequisite for external tool '$tool') is not available for $OS_ID/$ARCH."
      fi
    done
  done
}

install_packages() {
  if [[ ${#PACKAGES_TO_INSTALL[@]} -eq 0 ]]; then
    log_warn "No packages resolved to install."
    return 0
  fi
  log_section "Installing ${#PACKAGES_TO_INSTALL[@]} package(s)"
  # $SUDO is intentionally unquoted; see the note in apt_update().
  # shellcheck disable=SC2086
  run_cmd $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${PACKAGES_TO_INSTALL[@]}"
}

run_profile_hooks() {
  local name hook
  local -a hooks=()
  for name in "${SELECTED_PROFILES[@]}"; do
    hook="${PROFILE_HOOKS[$name]:-}"
    [[ -n "$hook" ]] || continue
    # POST_INSTALL may name several space-separated hooks, run in the order they
    # are declared: a profile can now cover more than one external tool without
    # needing a wrapper function that just calls the others.
    hooks=()
    read -r -a hooks <<< "$hook"
    log_section "Post-install hook: $name"
    for hook in "${hooks[@]}"; do
      if declare -F "$hook" >/dev/null 2>&1; then
        "$hook"
      else
        log_warn "Profile '$name' declares hook '$hook', but no such function is defined."
      fi
    done
  done
}
