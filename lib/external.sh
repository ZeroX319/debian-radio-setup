#!/usr/bin/env bash
# Installation logic for external (non-apt) tool recipes declared in
# external/*.conf and referenced from profiles via EXTERNAL_TOOLS. Sourced by
# install.sh; not meant to be executed directly.
#
# Recipes are resolved (deduplicated, architecture-gated, and their apt
# prerequisites folded into the main package list) by resolve_profile_packages()
# in lib/common.sh; this file only handles the actual download/install step,
# which runs after install_packages() so apt prerequisites are already in place.
#
# Three recipe TYPEs are supported:
#   github_release  download a single asset from the repo's latest release
#   pipx            install a Python package into an isolated venv via pipx,
#                   from PyPI or from a git URL, exposing its commands globally
#   git_clone       check out a source tree that has no packaging at all and
#                   generate a launcher for it

# Root directory for git_clone-type checkouts. Kept separate from /usr/local,
# which only ever receives the small generated launchers and single-file
# release binaries, so every source tree lives in one predictable place.
EXTERNAL_CLONE_ROOT="/opt/rf-tools"

# ensure_pipx installs pipx on demand, only when a pipx-type recipe is actually
# requested. It is deliberately not part of any profile's REQUIRED/OPTIONAL list,
# so users who never select a pipx-type tool (for example, only wifit3, which is
# a plain binary download) never pay for it.
ensure_pipx() {
  if command -v pipx >/dev/null 2>&1; then
    return 0
  fi
  if ! pkg_available pipx; then
    log_warn "pipx is not available for $OS_ID/$ARCH; cannot install pipx-type external tools."
    return 1
  fi
  log_info "Installing pipx (needed for pipx-type external tools)..."
  # $SUDO is intentionally unquoted; see the note in apt_update() in lib/common.sh.
  # shellcheck disable=SC2086
  run_cmd $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -q pipx
}

_install_external_github_release() {
  local name="$1"
  local repo="${EXTERNAL_REPOS[$name]}"
  local asset="${EXTERNAL_ASSETS[$name:$ARCH]:-}"
  local install_name="${EXTERNAL_INSTALL_NAMES[$name]}"
  local dest="/usr/local/bin/$install_name"

  if [[ -z "$asset" ]]; then
    log_warn "external tool '$name' has no release asset declared for $ARCH; skipping."
    _add_skipped_external "$name" "no $ARCH asset"
    return 0
  fi

  # GitHub's "latest release" convenience URL redirects (302) to the current
  # release's asset without needing an API call or auth token, so it avoids
  # GitHub's unauthenticated API rate limit entirely.
  local url="https://github.com/$repo/releases/latest/download/$asset"
  log_info "Downloading $name ($repo, latest release, asset '$asset')..."

  local tmp
  tmp="$(mktemp)"
  if ! run_cmd curl -fsSL -o "$tmp" "$url"; then
    log_warn "Failed to download $name from $url; skipping."
    _add_skipped_external "$name" "download failed"
    rm -f "$tmp"
    return 0
  fi
  # curl -f already fails on HTTP errors, but guard against a zero-byte body
  # slipping through anyway (e.g. an unexpected empty 200 response).
  if [[ "${DRY_RUN:-0}" != "1" && ! -s "$tmp" ]]; then
    log_warn "Downloaded file for $name is empty; skipping."
    _add_skipped_external "$name" "empty download"
    rm -f "$tmp"
    return 0
  fi
  run_cmd chmod +x "$tmp"
  # $SUDO is intentionally unquoted; see the note in apt_update() in lib/common.sh.
  # shellcheck disable=SC2086
  if ! run_cmd $SUDO install -m 0755 "$tmp" "$dest"; then
    log_warn "Failed to install $name to $dest; skipping."
    _add_skipped_external "$name" "install failed"
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  log_success "Installed $name to $dest."
}

_install_external_pipx() {
  local name="$1"
  local pip_spec="${EXTERNAL_PIP_SPECS[$name]}"
  local tool_name="${EXTERNAL_TOOL_NAMES[$name]}"

  if ! ensure_pipx; then
    _add_skipped_external "$name" "pipx unavailable"
    return 0
  fi

  log_info "Installing $name via pipx ($pip_spec)..."
  # --force only matters when the tool is already installed and the caller asked
  # to refresh it anyway (see install_external_tools); for a pinned git tag or a
  # PyPI version this reinstalls the same version, it does not track upstream.
  local -a force_flag=()
  if [[ "${UPDATE_EXTERNAL:-0}" == "1" ]]; then
    force_flag=(--force)
  fi
  # Per-recipe extra pipx flags, word-split into separate arguments. Used by
  # recipes whose upstream packaging needs help, for example urh, whose setup.py
  # imports Cython while resolving build requirements -- something a PEP 517
  # isolated build environment cannot satisfy, so it needs Cython visible from
  # the system site-packages instead.
  local -a pipx_extra=()
  if [[ -n "${EXTERNAL_PIPX_ARGS[$name]:-}" ]]; then
    read -r -a pipx_extra <<< "${EXTERNAL_PIPX_ARGS[$name]}"
  fi
  # --global installs the command into /usr/local/bin (and the venv itself into
  # /opt/pipx) instead of pipx's default per-user ~/.local/bin. This is
  # deliberate, not just a style preference: on a fresh Debian install,
  # ~/.local/bin is not on PATH unconditionally -- it is only added by the
  # standard ~/.profile snippet 'if [ -d "$HOME/.local/bin" ]; then PATH=...',
  # and only when that directory already exists at the moment a login shell
  # starts. Since pipx creates ~/.local/bin for the first time during this very
  # install, install.sh's own already-running process (whose PATH was fixed when
  # it launched, before that directory existed) can never see it within the same
  # session -- so this script's own post-install hook and verification step,
  # which run in that same session rather than a freshly launched shell, would
  # incorrectly report the tool as missing even after a completely successful
  # pipx install. /usr/local/bin has no such chicken-and-egg problem: it already
  # exists and is already on PATH for every shell context, login or not. Using
  # --global also requires sudo, consistent with every other system-mutating step
  # in this script, and puts pipx-type tools in the same place as the other
  # external tool types, keeping all three consistent with each other and with
  # the installer's system-wide design.
  # $SUDO is intentionally unquoted; see the note in apt_update() in lib/common.sh.
  # shellcheck disable=SC2086
  if ! run_cmd $SUDO pipx install --global "${force_flag[@]}" "${pipx_extra[@]}" "$pip_spec"; then
    log_warn "Failed to install $name via pipx; skipping."
    _add_skipped_external "$name" "pipx install failed"
    return 0
  fi
  log_success "Installed $name via pipx (expected command: $tool_name)."
}

_install_external_git_clone() {
  local name="$1"
  local repo="${EXTERNAL_REPOS[$name]}"
  local ref="${EXTERNAL_REFS[$name]:-}"
  local install_name="${EXTERNAL_INSTALL_NAMES[$name]}"
  local dest_dir="$EXTERNAL_CLONE_ROOT/$name"
  local launcher="/usr/local/bin/$install_name"

  if ! command -v git >/dev/null 2>&1; then
    log_warn "git is not installed; cannot check out external tool '$name'."
    _add_skipped_external "$name" "git not installed"
    return 0
  fi

  if [[ -d "$dest_dir" ]]; then
    if [[ "${UPDATE_EXTERNAL:-0}" != "1" ]]; then
      log_info "Source tree for $name already exists at $dest_dir; leaving it as-is. Re-run with --update-external to refresh it."
    else
      log_info "Refreshing the $name source tree at $dest_dir..."
      # --ff-only so a checkout with local modifications or diverged history is
      # reported instead of silently discarded; the existing tree stays usable
      # either way, so this is never fatal.
      # $SUDO is intentionally unquoted; see the note in apt_update() in lib/common.sh.
      # shellcheck disable=SC2086
      run_cmd $SUDO git -C "$dest_dir" pull --ff-only || \
        log_warn "Could not fast-forward $dest_dir (local modifications or diverged history?); keeping the existing checkout."
    fi
  else
    # Built separately rather than inlined as ${ref:+...}: quotes inside that
    # expansion are processed as quotes, so an embedded '$ref' would print
    # literally instead of expanding.
    local ref_note=""
    if [[ -n "$ref" ]]; then
      ref_note=", ref '$ref'"
    fi
    log_info "Cloning $name (https://github.com/$repo$ref_note) into $dest_dir..."
    local -a clone_args=(clone --depth 1)
    if [[ -n "$ref" ]]; then
      clone_args+=(--branch "$ref")
    fi
    clone_args+=("https://github.com/$repo.git" "$dest_dir")
    # shellcheck disable=SC2086
    run_cmd $SUDO mkdir -p "$EXTERNAL_CLONE_ROOT"
    # shellcheck disable=SC2086
    if ! run_cmd $SUDO git "${clone_args[@]}"; then
      log_warn "Failed to clone $name from $repo; skipping."
      _add_skipped_external "$name" "clone failed"
      return 0
    fi
  fi

  # The launcher is written to a temp file and installed with 'install -m 0755',
  # the same pattern _install_external_github_release uses, so the only system
  # mutation still flows through run_cmd and is therefore skipped by --dry-run.
  # RUN is emitted verbatim and executed by /bin/sh from the checkout directory;
  # trailing arguments given to the launcher are appended after it.
  local tmp
  tmp="$(mktemp)"
  {
    printf '#!/bin/sh\n'
    printf '# Generated by rf-os-setup-script for the "%s" external tool recipe (TYPE=git_clone).\n' "$name"
    printf '# Upstream: https://github.com/%s\n' "$repo"
    printf '# Checkout: %s (refresh with: install.sh --update-external)\n' "$dest_dir"
    printf 'cd %s || exit 1\n' "$dest_dir"
    printf 'exec %s "$@"\n' "${EXTERNAL_RUN_CMDS[$name]}"
  } > "$tmp"
  # shellcheck disable=SC2086
  if ! run_cmd $SUDO install -m 0755 "$tmp" "$launcher"; then
    log_warn "Failed to install the $name launcher at $launcher; skipping."
    _add_skipped_external "$name" "launcher install failed"
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  log_success "Installed the $name launcher at $launcher (source tree: $dest_dir)."
}

install_external_tools() {
  if [[ ${#EXTERNAL_TOOLS_TO_INSTALL[@]} -eq 0 ]]; then
    return 0
  fi
  log_section "Installing ${#EXTERNAL_TOOLS_TO_INSTALL[@]} external (non-apt) tool(s)"
  local name cmd
  for name in "${EXTERNAL_TOOLS_TO_INSTALL[@]}"; do
    # For github_release and git_clone recipes we control the installed filename
    # directly, so INSTALL_NAME is authoritative. For pipx recipes, pipx decides
    # which commands the package exposes; TOOL_NAME is only our expectation of
    # the primary command, used for the idempotence check and verification.
    case "${EXTERNAL_TYPES[$name]}" in
      github_release|git_clone) cmd="${EXTERNAL_INSTALL_NAMES[$name]}" ;;
      *)                        cmd="${EXTERNAL_TOOL_NAMES[$name]}" ;;
    esac

    if command -v "$cmd" >/dev/null 2>&1 && [[ "${UPDATE_EXTERNAL:-0}" != "1" ]]; then
      log_info "external tool '$name' is already installed (command '$cmd' found on PATH); skipping. Re-run with --update-external to reinstall or refresh it anyway."
      continue
    fi

    case "${EXTERNAL_TYPES[$name]}" in
      github_release) _install_external_github_release "$name" ;;
      pipx)           _install_external_pipx "$name" ;;
      git_clone)      _install_external_git_clone "$name" ;;
      *)              log_warn "Unknown external tool type '${EXTERNAL_TYPES[$name]}' for '$name'; skipping." ;;
    esac
  done
}
