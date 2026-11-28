#!/usr/bin/env bash
# Software-only post-install verification. These checks do not require any SDR
# hardware to be attached; they only confirm binaries, packages, Python modules,
# and SoapySDR module registration are present.

VERIFY_FAILURES=0

check_command() {
  local cmd="$1"
  if command -v "$cmd" >/dev/null 2>&1; then
    log_success "command present: $cmd"
  else
    log_error "command missing: $cmd"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi
}

check_package() {
  local pkg="$1"
  if dpkg -s "$pkg" >/dev/null 2>&1; then
    log_success "package installed: $pkg"
  else
    log_error "package not installed: $pkg"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi
}

check_python_module() {
  local mod="$1"
  if python3 -c "import $mod" >/dev/null 2>&1; then
    log_success "python module importable: $mod"
  else
    log_error "python module not importable: $mod"
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
  fi
}

check_soapy_module() {
  local driver="$1"
  if ! command -v SoapySDRUtil >/dev/null 2>&1; then
    log_warn "SoapySDRUtil not found; cannot check SoapySDR module '$driver'."
    return 0
  fi
  # 'SoapySDRUtil --info' prints an authoritative "Available factories..." line listing
  # every registered driver name, without needing a device attached (unlike
  # '--probe=driver=X', which tries to open actual hardware). Match against that line
  # specifically rather than grepping the whole output, which also includes version
  # banners and module file paths that can produce false matches or miss real ones.
  local factories
  factories="$(SoapySDRUtil --info 2>/dev/null | awk -F'\\.\\.\\. ' '/^Available factories/{print $2; exit}')"
  if [[ -z "$factories" ]]; then
    log_warn "Could not read SoapySDR's available-factories list; cannot confirm module '$driver'."
    return 0
  fi
  if [[ ",${factories// /}," == *",${driver},"* ]]; then
    log_success "soapy module registered: $driver"
  else
    log_warn "soapy module not registered: $driver (available factories: $factories)"
  fi
}

# _external_was_skipped reports whether an external tool was recorded as skipped
# during this run's install phase. Skip reasons are stored as "<tool> (<reason>)".
_external_was_skipped() {
  local tool="$1" entry
  for entry in "${SKIPPED_EXTERNAL_TOOLS[@]}"; do
    [[ "$entry" == "$tool ("* ]] && return 0
  done
  return 1
}

check_volk_configured() {
  local home_dir="$HOME"
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    home_dir="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  fi
  local volk_config="$home_dir/.volk/volk_config"
  if [[ -f "$volk_config" ]]; then
    log_success "volk_profile has been run (config present at $volk_config)"
  else
    log_warn "volk_profile has not been run yet (no config at $volk_config). Run 'volk_profile' as your normal user to optimize GNU Radio performance."
  fi
}

verify_profile() {
  local name="$1" item cmd
  local -a cmds=() pkgs=() soapy=() pymods=() external_tools=()
  [[ -n "${PROFILE_VERIFY_COMMANDS[$name]:-}" ]] && read -r -a cmds <<< "${PROFILE_VERIFY_COMMANDS[$name]}"
  [[ -n "${PROFILE_VERIFY_PACKAGES[$name]:-}" ]] && read -r -a pkgs <<< "${PROFILE_VERIFY_PACKAGES[$name]}"
  [[ -n "${PROFILE_VERIFY_SOAPY[$name]:-}" ]] && read -r -a soapy <<< "${PROFILE_VERIFY_SOAPY[$name]}"
  [[ -n "${PROFILE_VERIFY_PYMODULES[$name]:-}" ]] && read -r -a pymods <<< "${PROFILE_VERIFY_PYMODULES[$name]}"
  [[ -n "${PROFILE_EXTERNAL_TOOLS[$name]:-}" ]] && read -r -a external_tools <<< "${PROFILE_EXTERNAL_TOOLS[$name]}"

  log_section "Verify: $name"

  for item in "${cmds[@]}"; do
    check_command "$item"
  done
  for item in "${pkgs[@]}"; do
    check_package "$item"
  done
  for item in "${soapy[@]}"; do
    check_soapy_module "$item"
  done
  for item in "${pymods[@]}"; do
    check_python_module "$item"
  done
  # External (non-apt) tools are verified by PATH lookup only, folded into this
  # same per-profile section so their commands don't also need to be restated in
  # VERIFY_COMMANDS. This never actually executes the tool: rfcat drops into an
  # interactive IPython shell, wifit3 is a full-screen TUI, and urh starts a Qt
  # GUI, so running any of them for real (especially without their hardware
  # attached, or without a display) could hang an otherwise non-interactive
  # verification pass. check_python_module is deliberately not used for pipx-type
  # tools either, since pipx installs them into an isolated venv that the system
  # python3 cannot import from, which would report a false failure even after a
  # completely successful install.
  for item in "${external_tools[@]}"; do
    if ! external_recipe_exists "$item"; then
      log_warn "Profile '$name' references unknown external tool '$item'; cannot verify it."
      continue
    fi
    # A recipe that does not support this architecture was never installed, so
    # reporting its command as missing would be a false failure. This check uses
    # only the loaded recipe data, so it also works for --verify-only, which runs
    # before package resolution and therefore before SKIPPED_EXTERNAL_TOOLS is
    # populated.
    if ! external_recipe_supports_arch "$item"; then
      log_warn "external tool '$item' is not supported on $ARCH; not verified."
      continue
    fi
    # After a real install, a tool that was skipped for any other reason (no
    # release asset for this arch, failed download, failed clone) has already
    # been reported as a warning in the summary; don't also count it as a
    # verification failure.
    if _external_was_skipped "$item"; then
      log_warn "external tool '$item' was skipped during install; not verified. See the warnings above."
      continue
    fi
    # For github_release and git_clone recipes the installer controls the
    # installed filename, so INSTALL_NAME is authoritative. For pipx recipes the
    # package decides which commands it exposes, so TOOL_NAME is our expectation.
    case "${EXTERNAL_TYPES[$item]}" in
      github_release|git_clone) cmd="${EXTERNAL_INSTALL_NAMES[$item]}" ;;
      *)                        cmd="${EXTERNAL_TOOL_NAMES[$item]}" ;;
    esac
    check_command "$cmd"
  done

  if [[ "$name" == "gnuradio" ]]; then
    check_volk_configured
  fi
}

verify_selected_profiles() {
  local name
  VERIFY_FAILURES=0
  for name in "${SELECTED_PROFILES[@]}"; do
    verify_profile "$name"
  done

  log_section "Verification summary"
  if [[ $VERIFY_FAILURES -eq 0 ]]; then
    log_success "All verification checks passed."
  else
    log_error "$VERIFY_FAILURES verification check(s) failed."
  fi
  [[ $VERIFY_FAILURES -eq 0 ]]
}
