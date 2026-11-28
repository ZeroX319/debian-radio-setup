#!/usr/bin/env bash
# Post-install hooks invoked by install.sh after a profile's packages are installed.
# Each hook name must match a POST_INSTALL value declared in a profile .conf file;
# a profile may declare several, space-separated, and they run in declared order.

# _reload_udev_rules reloads and re-triggers udev so newly installed device
# permission rules take effect without a reboot. $SUDO is intentionally unquoted
# throughout this file: it is empty when running as root, and an unquoted empty
# expansion collapses to zero arguments instead of passing "" as a command name
# to run_cmd. A failed reload must never abort the whole install (set -e is
# active), so it is diagnosed and, when fixable, offered as a choice rather than
# treated as fatal.
_reload_udev_rules() {
  local purpose="${1:-device}"
  log_info "Reloading udev rules so $purpose permissions take effect..."
  # shellcheck disable=SC2086
  if run_cmd $SUDO udevadm control --reload-rules 2>/dev/null; then
    # shellcheck disable=SC2086
    run_cmd $SUDO udevadm trigger 2>/dev/null || \
      log_warn "udevadm trigger failed; device permission changes may not apply until the next reboot."
  else
    diagnose_udev_failure
  fi
}

# _ensure_group_membership adds REAL_USER to a device-access group, tolerating
# both a missing group (some minimal images have no plugdev or dialout) and a
# failed usermod, since neither should abort the rest of the install.
_ensure_group_membership() {
  local group="$1" hint="${2:-device access}"
  if ! getent group "$group" >/dev/null 2>&1; then
    log_warn "$group group not found on this system; skipping group membership change."
    return 0
  fi
  if id -nG "$REAL_USER" 2>/dev/null | tr ' ' '\n' | grep -qx "$group"; then
    log_info "User '$REAL_USER' is already in the $group group."
    return 0
  fi
  log_info "Adding '$REAL_USER' to the $group group (log out and back in for this to take effect)."
  # shellcheck disable=SC2086
  run_cmd $SUDO usermod -aG "$group" "$REAL_USER" || \
    log_warn "Failed to add '$REAL_USER' to the $group group; $hint may require sudo until this is resolved."
}

sdr_hardware_post_install() {
  _reload_udev_rules "SDR device"
  _ensure_group_membership plugdev "SDR device access"

  log_info "USRP FPGA images are not downloaded automatically. If you use USRP hardware, run: sudo uhd_images_downloader"
  log_info "bladeRF FX3/FPGA images are non-free and not bundled by Debian, but the downloader is already installed. If you use bladeRF hardware, run: bladeRF-install-firmware"
}

# diagnose_udev_failure explains why 'udevadm control --reload-rules' failed and,
# when the cause is something the installer can actually fix (udev not installed,
# or systemd-udevd simply not started), offers to fix it instead of aborting.
diagnose_udev_failure() {
  local udev_installed=0 udevd_running=0 fixable=0

  if dpkg -s udev >/dev/null 2>&1; then
    udev_installed=1
  fi
  if pgrep -x systemd-udevd >/dev/null 2>&1; then
    udevd_running=1
  fi

  if [[ $udev_installed -eq 0 ]]; then
    log_warn "The 'udev' package is not installed."
    fixable=1
  elif [[ $udevd_running -eq 0 ]]; then
    log_warn "The 'udev' package is installed, but systemd-udevd is not currently running."
    if command -v systemctl >/dev/null 2>&1; then
      local condition_result
      condition_result="$(systemctl show systemd-udevd.service -p ConditionResult --value 2>/dev/null)"
      if [[ "$condition_result" == "no" ]]; then
        log_warn "systemd reports a start condition for systemd-udevd.service is unmet (for example, a read-only /sys mount, which is common in isolated VMs or containers). This is an environment restriction the installer cannot fix; device permission rules may not take effect until udev can run, or may apply automatically after a reboot on unrestricted hardware."
        fixable=0
      else
        fixable=1
      fi
    else
      fixable=1
    fi
  else
    log_warn "systemd-udevd appears to be running, but 'udevadm control --reload-rules' still failed."
    fixable=1
  fi

  if [[ $fixable -eq 0 ]]; then
    return 0
  fi

  if [[ "${ASSUME_YES:-0}" == "1" || ! -t 0 ]]; then
    attempt_udev_fix
  else
    printf '%s' "Attempt to install/start udev now so SDR device permissions take effect, or continue with just this warning? [Y/n] "
    local reply
    read -r reply
    if [[ "${reply,,}" != "n" ]]; then
      attempt_udev_fix
    else
      log_warn "Skipping the udev fix per your choice. SDR device access may require sudo until udev is running; you can rerun this installer or reload udev rules manually later."
    fi
  fi
}

attempt_udev_fix() {
  if ! dpkg -s udev >/dev/null 2>&1; then
    log_info "Installing the udev package..."
    # shellcheck disable=SC2086
    run_cmd $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q udev || \
      log_warn "Failed to install the udev package."
  fi

  if command -v systemctl >/dev/null 2>&1 && ! pgrep -x systemd-udevd >/dev/null 2>&1; then
    log_info "Starting systemd-udevd..."
    # shellcheck disable=SC2086
    run_cmd $SUDO systemctl start systemd-udevd || \
      log_warn "Failed to start systemd-udevd."
  fi

  # shellcheck disable=SC2086
  if run_cmd $SUDO udevadm control --reload-rules 2>/dev/null; then
    log_success "udev rules reloaded successfully after the fix."
    # shellcheck disable=SC2086
    run_cmd $SUDO udevadm trigger 2>/dev/null || true
  else
    log_warn "udev rules still could not be reloaded after attempting a fix. This is likely an environment restriction (for example, a read-only /sys mount in an isolated VM); SDR device access may require sudo until this is resolved, or may start working after a reboot on unrestricted hardware."
  fi
}

gnuradio_post_install() {
  if [[ "${SKIP_VOLK:-0}" == "1" ]]; then
    log_warn "Skipping volk_profile (--no-volk)."
    return 0
  fi

  if ! command -v volk_profile >/dev/null 2>&1; then
    log_warn "volk_profile is not on PATH; skipping. It is provided by the libvolk-bin package."
    return 0
  fi

  if [[ "${ASSUME_YES:-0}" != "1" && -t 0 ]]; then
    printf '%s' "Run volk_profile now? It benchmarks VOLK kernels against this CPU and can take several minutes. [Y/n] "
    local reply
    read -r reply
    if [[ "${reply,,}" == "n" ]]; then
      log_warn "Skipping volk_profile. Run it later with: volk_profile"
      return 0
    fi
  fi

  log_info "Running volk_profile as '$REAL_USER' (this may take several minutes)..."
  run_as_real_user volk_profile
}

rfcat_post_install() {
  if ! command -v rfcat >/dev/null 2>&1; then
    log_warn "rfcat is not on PATH; skipping udev rules and group setup. It is provided by the 'rfcat' external tool recipe (see external/rfcat.conf) and may have failed to install, or this may be a dry run."
    return 0
  fi

  # rfcat ships its own udev rules in its source tree, but they are not included
  # in the pipx-installed package (its setup.py declares no package_data), so
  # fetch them directly from the same tag/branch the recipe installs from.
  local rules_url="https://raw.githubusercontent.com/atlas0fd00m/rfcat/master/etc/udev/rules.d/20-rfcat.rules"
  local rules_dest="/etc/udev/rules.d/20-rfcat.rules"

  log_info "Fetching rfcat udev rules from $rules_url..."
  local tmp
  tmp="$(mktemp)"
  if run_cmd curl -fsSL -o "$tmp" "$rules_url" && [[ "${DRY_RUN:-0}" == "1" || -s "$tmp" ]]; then
    # $SUDO is intentionally unquoted throughout: it is empty when running as root,
    # and an unquoted empty expansion collapses to zero arguments instead of
    # passing "" as a command name to run_cmd.
    # shellcheck disable=SC2086
    run_cmd $SUDO install -m 0644 "$tmp" "$rules_dest" || \
      log_warn "Failed to install rfcat udev rules to $rules_dest."
  else
    log_warn "Failed to download rfcat udev rules; skipping. You can fetch them manually later from $rules_url."
  fi
  rm -f "$tmp"

  _reload_udev_rules "rfcat/YARD Stick One device"

  # rfcat's rules assign GROUP="dialout", not the plugdev group used by the
  # sdr-hardware profile, so this is a separate membership check.
  _ensure_group_membership dialout "rfcat dongle access"

  log_info "rfcat firmware flashing (CC-Bootloader, SDCC, .hex files) is not automated here, matching this installer's scope for other devices' firmware. Prebuilt firmware images are published as release assets at https://github.com/atlas0fd00m/rfcat/releases if you need to flash a YARD Stick One or similar dongle yourself."
}

whad_post_install() {
  if ! command -v winstall >/dev/null 2>&1; then
    log_warn "winstall is not on PATH; skipping WHAD udev rule setup. It is provided by the 'whad' external tool recipe (see external/whad.conf) and may have failed to install, or this may be a dry run."
    return 0
  fi

  # WHAD ships its udev rules inside the installed package
  # (whad/resources/rules/*.rules) and its own 'winstall' helper copies them to
  # /usr/lib/udev/rules.d/40-<device>.rules and reloads udev, so this uses the
  # upstream mechanism instead of fetching rule files over the network the way
  # rfcat_post_install has to.
  #
  # Scoped to 'yardstickone' deliberately rather than 'all': several other
  # entries in WHAD's device list install serial-port capabilities by shelling
  # out to usermod with os.getlogin(), which can fail when there is no
  # controlling terminal -- exactly the situation under sudo in a
  # non-interactive install. Users with other WHAD hardware can add those rules
  # themselves with 'sudo winstall --rules <device>'.
  log_info "Installing WHAD's udev rules for the YARD Stick One (winstall --rules yardstickone)..."
  # winstall requires root and exits non-zero when its own udev reload fails,
  # which is common in VMs where systemd-udevd is not running, so a failure here
  # is a warning rather than an aborted install.
  # $SUDO is intentionally unquoted; see the note in apt_update() in lib/common.sh.
  # shellcheck disable=SC2086
  run_cmd $SUDO winstall --rules yardstickone || \
    log_warn "winstall did not complete (its udev reload may have failed in this environment). Re-run it later with: sudo winstall --rules yardstickone"

  # WHAD's yardstickone.rules assigns GROUP="dialout", the same group rfcat's
  # rules use, so the membership requirement is identical. Doing it here too
  # keeps WHAD self-sufficient when it is installed without the rfcat profile.
  _ensure_group_membership dialout "WHAD/YARD Stick One access"

  log_info "WHAD firmware flashing is not automated here (that would be 'winstall --flash'). WHAD lists the YARD Stick One with no custom-firmware requirement, unlike its nRF52840 and CrazyRadio entries, so a stock rfcat-firmware YS1 works as-is."
}
