# Debian Radio Setup Script

Installs a DragonOS-like core RF/SDR tool set on Debian or ParrotOS, on ARM64 or AMD64,
using packages from the distribution's own repositories wherever possible.

## Quick start

```bash
./install.sh                 # interactive: pick profiles from a menu
./install.sh --all           # install every profile, non-interactively
./install.sh -p gnuradio -p sdr-hardware   # install specific profiles
./install.sh --dry-run --all               # show what would happen, change nothing
./install.sh --verify-only --all           # re-check an existing install
```

Run it as your normal user (not root); it will use `sudo` when needed. If your user
does not have passwordless sudo, you will be prompted once at the start.

## Options

```
-p, --profile NAME           Select a profile (repeatable)
-a, --all                    Select every available profile
-y, --yes                    Non-interactive; skip confirmation prompts
-n, --dry-run                Show commands without running them
    --no-volk                Skip running volk_profile after GNU Radio installs
    --no-apt-update          Skip 'apt-get update' before resolving packages
    --no-verify              Skip post-install verification
    --allow-missing-required Warn instead of aborting when a required package is unavailable
    --update-external        Reinstall/refresh external (non-apt) tools even if already present
    --list-profiles          List profiles and exit
    --verify-only            Verify installed profiles and exit
-h, --help                   Show usage
```

## Profiles

Package selection lives in `profiles/*.conf`, one file per profile, ordered by filename
prefix. Each file is plain Bash variable assignments:

```bash
DESCRIPTION="..."
REQUIRED="pkg1 pkg2 ..."     # abort if any of these are unavailable
OPTIONAL="pkg3 pkg4 ..."     # skipped silently if unavailable
EXTERNAL_TOOLS="name1 name2" # optional; recipes in external/*.conf, see below
POST_INSTALL="hook1 hook2"   # optional; function(s) in lib/hooks.sh, run in order
VERIFY_COMMANDS="cmd1 cmd2"  # binaries checked after install
VERIFY_PACKAGES="pkg1 pkg2"  # packages checked after install
VERIFY_SOAPY="rtlsdr hackrf" # SoapySDR modules checked after install
VERIFY_PYMODULES="gnuradio"  # Python modules checked after install
```

Current profiles: `base`, `gnuradio`, `sdr-hardware`, `decoders`, `ham-radio`,
`wireless`, `analysis`, `plutosdr`, `rfcat`. `base` is always included automatically alongside
whatever else you select, since it provides compilers and shared utilities other
profiles need.

To add or change a tool, edit the relevant `profiles/*.conf` file. To add a whole new
category, add a new numbered `.conf` file; `install.sh` discovers profiles automatically.

## External (non-apt) tools

Some useful tools are not packaged for Debian or ParrotOS at all — for example,
`wifit3` is only distributed as a prebuilt binary attached to its GitHub releases,
`rfcat` (the host tool for YARD Stick One and similar CC1111-based dongles) only
gained real Python 3 support in its `v3.0.0` GitHub release, which was never
published to PyPI or packaged for Debian, and `rfcat-web` is a static web app with no
packaging whatsoever. Profiles can reference these tools with an `EXTERNAL_TOOLS`
field pointing at recipes in `external/*.conf`:

```bash
DESCRIPTION="..."
TYPE="github_release"           # or "pipx", or "git_clone"
ARCHES="amd64 arm64"            # optional, any type; omit to mean every arch
APT_PREREQS="pkg1 pkg2"         # optional, any type: system-level apt packages
                                # the tool needs (e.g. libusb-1.0-0 for rfcat)

# TYPE="github_release"
REPO="owner/name"
ASSET_amd64="..."               # one per supported arch
ASSET_arm64="..."
ASSET_armhf="..."               # omit if the project doesn't publish this arch
INSTALL_NAME="..."              # defaults to the recipe name

# TYPE="pipx"
PIP_SPEC="name==1.2.3"          # any pip spec: a PyPI name, or git+https://...@tag
PIPX_ARGS="--system-site-packages"  # optional extra flags passed to 'pipx install'
TOOL_NAME="..."                 # expected primary command; defaults to recipe name

# TYPE="git_clone"
REPO="owner/name"
REF="v1.2.3"                    # optional branch/tag; default: the repo's default branch
RUN="python3 -m http.server 8080"  # argv run from the checkout; launcher appends "$@"
INSTALL_NAME="..."              # launcher name created in /usr/local/bin
```

`github_release` recipes download whichever asset matches the current architecture
from the project's *latest* GitHub release (using GitHub's
`releases/latest/download/<asset>` redirect, so no API token or rate limit is
involved) and install it to `/usr/local/bin/<INSTALL_NAME>`. If a recipe declares no
asset for the current architecture, that tool is skipped with a warning rather than
failing the install — the same graceful-degradation behavior used for unavailable
`OPTIONAL` apt packages.

`pipx` recipes install a Python tool with [pipx](https://pipx.pypa.io/), which puts
each tool in its own isolated virtualenv instead of the system Python — this
sidesteps Debian's PEP 668 "externally-managed-environment" restriction that blocks
plain `pip install`. `PIP_SPEC` is any pip requirement specifier, so it can be a
plain PyPI name (`whad==1.2.18`) or a git URL pinned to a tag
(`git+https://github.com/atlas0fd00m/rfcat.git@v3.0.0`); pinning either way keeps
installs reproducible, and advancing a version is a deliberate recipe edit. pipx is
invoked with `--global` (via `sudo`), so the resulting commands land in
`/usr/local/bin` — the same place the other external tool types go — rather than
pipx's default per-user `~/.local/bin`, which is not on `PATH` unconditionally on a
fresh Debian install and would not be visible to this script's own post-install hook
or verification step within the very same session that created it. `PIPX_ARGS` adds
per-recipe flags for the cases where upstream packaging needs help (see `urh` below).
`pipx` itself is installed on demand (via apt) only when a `pipx`-type tool is
actually requested; it is not pulled in for profiles that only use other types.

`git_clone` recipes are for tools with no packaging at all. The source tree is
checked out (`git clone --depth 1`, optionally at `REF`) into
`/opt/rf-tools/<recipe name>`, and a small `/bin/sh` launcher is generated at
`/usr/local/bin/<INSTALL_NAME>` that `cd`s into the checkout and `exec`s `RUN` with
any arguments you pass appended after it. `RUN` is emitted verbatim into that
launcher and interpreted by `/bin/sh` when the launcher runs — never by the installer
itself — so it may use shell expansion. Quote it with single quotes in the recipe if
you want that expansion to happen at launch time rather than when the installer
sources the recipe, which is how `rfcat-web`'s `RF_WEB_PORT` override works.

`ARCHES` restricts a recipe to the architectures where it can actually work. An
unsupported architecture gets a one-line skip in the summary, installs none of that
recipe's `APT_PREREQS`, and makes verification warn instead of reporting a false
failure.

`APT_PREREQS` are folded into the same single `apt-get install` call used for regular
profile packages, so declaring them here (rather than in a profile's own
`REQUIRED`/`OPTIONAL` list) keeps a tool's system-level dependencies tied to the
recipe itself, not to whichever profile happens to reference it.

External tools are skipped if their command is already on `PATH`, matching the
idempotent behavior of the rest of the installer. Pass `--update-external` to
reinstall or refresh them anyway: for `github_release` recipes this re-fetches
whatever is currently tagged "latest" upstream (useful for fast-moving projects like
`wifit3`); for `git_clone` recipes it fast-forwards the checkout with
`git pull --ff-only`, which reports rather than discards local modifications or
diverged history; for `pipx` recipes it passes `--force`, which reinstalls the same
pinned version (useful for repairing a broken install — advancing to a newer version
means editing the recipe's `PIP_SPEC` deliberately, not something `--update-external`
does on its own).

Download or install failures for external tools are logged as warnings and listed in
the final summary, never fatal — a transient network problem reaching GitHub should
not abort an otherwise-successful install of everything else.

### Current external recipes

- `wifit3` (`github_release`, `wireless` profile) — USB-only Wi-Fi auditor shipped as
  prebuilt release binaries; no `armhf` asset is published, so it is skipped there.
- `rfcat` (`pipx`, pinned git tag, `rfcat` profile) — the CC1111 host tool itself,
  plus `rfcat_server`, `rfcat_bootloader` and `rfcat_msfrelay`. Note that upstream's
  `v3.0.0` tag ships a `VERSION` file containing `2.0.1`, so pipx reports
  "installed package rfcat 2.0.1"; the pinned tag is still what got installed.
- `whad` (`pipx` from PyPI, `rfcat` profile) — the WHAD wireless-hacking framework,
  which lists the YARD Stick One among its supported peripherals. One install exposes
  22 commands (`whadup`, `wsniff`, `winject`, `wplay`, `wshark`, `wdump`, `wextract`,
  `wfilter`, `wserver`, `winstall`, `wanalyze`, the `wble-*`/`wuni-*` tools and
  `wzb-enddevice`). `whadup` needs an attached WHAD-compatible device and prints
  `[e] Device not found` without one, so use `wsniff --help` to confirm the install on
  a machine with no hardware plugged in. (`winstall --list` is not a substitute: it
  ends with an unguarded `os.listdir("/sys/class/bluetooth")` and dies with
  `FileNotFoundError` on hosts with no Bluetooth subsystem, which is most VMs.)
- `rfox` (`pipx` from PyPI, `rfcat` profile) — a unified rfcat CLI for sweeping,
  scanning, capture/replay to pcap, Manchester/PWM decoding, CRC identification,
  rolling-code diffing and fuzzing, with presets for EV1527, PT2262, Keeloq, 315 MHz
  key fobs, 868 MHz SRD, 915 MHz ISM and 433 MHz TPMS. It depends on the `rfcat-py3`
  fork, which ships its own `rfcat`, `rfcat_server`, `rfcat_bootloader` and
  `rfcat_msfrelay` scripts. That is not a conflict with the pinned `rfcat` recipe:
  pipx only exposes the apps of the package it was asked to install, so those scripts
  stay inside `/opt/pipx/venvs/rfox/bin` and `/usr/local/bin/rfcat` keeps pointing at
  the `rfcat` recipe's venv. Verified with both installed side by side.
- `rfcat-web` (`git_clone`, `rfcat` profile) — a browser-native YS1 console over
  WebUSB. The launcher serves the checkout on `127.0.0.1:8080`; override the port with
  `RF_WEB_PORT=9000 rfcat-web`, or expose it on the network with
  `rfcat-web --bind 0.0.0.0`. Two constraints shape how you use it: WebUSB only talks
  to USB devices attached to the machine *running the browser*, and it requires a
  secure origin (browsers treat `http://localhost` as secure). So if the checkout
  lives in a headless VM, plug the dongle into the host, serve from the VM, and open
  the forwarded `localhost` URL in the host's Chrome or Edge.
- `urh` (`pipx` from PyPI, `analysis` profile) — Universal Radio Hacker, the
  heavyweight of the set. On `amd64` pip uses a prebuilt wheel; on `arm64` there is no
  wheel, so it compiles URH's Cython/C++ device backends from the source
  distribution, which takes several minutes on a first install and needs the
  toolchain and Cython listed in `APT_PREREQS`. It also needs `PIPX_ARGS`: URH's
  `setup.py` imports Cython while pip is still resolving build requirements, so a
  normal PEP 517 isolated build dies with "You need Cython to build URH's
  extensions!" before compiling anything. `--system-site-packages` makes the system
  Cython/NumPy visible inside the venv and `--pip-args=--no-build-isolation` makes pip
  build against that environment. `urh` itself is a Qt GUI and needs a display (or X11
  forwarding); `urh_cli` works headlessly. `armhf` is excluded.

Deliberately not packaged: TI's SmartRF Studio is Windows-only; AndrewMohawk's
RfCatHelpers has not been touched since 2017, predates Python 3, ships a jammer
script, and is superseded by `rfox`; and DaikonTools-for-Yardstick-One is a set of
unmaintained loose scripts that `import rflib`, so they would need to run against the
`rfcat` recipe's venv interpreter rather than the system Python — a wiring cost that
is not worth it for workflows `rfcat` and `rfox` already cover.

`wifit3` handles its own one-time hardware setup (udev rules and a modprobe blocklist
for whichever specific Wi-Fi adapter is in use) interactively via `pkexec`/`sudo` the
first time you launch it and click START — that's wifit3's own flow, not something
this installer automates, since it's specific to the adapter you plug in. `rfcat`'s
udev rules and `dialout` group setup *are* automated, via the `rfcat` profile's
post-install hook (see Device permissions below).

To add a new external tool, drop a new `<name>.conf` file in `external/` following the
format above and reference it from one or more profiles' `EXTERNAL_TOOLS` field. No
changes to `install.sh` or the `lib/` scripts are needed.

## Repository policy

Ubuntu PPAs (HackRF PPA, MyriadRF/SDR-Enthusiasts PPAs, DragonOS's FocalX PPA) are not
used, and should not be added, on Debian or ParrotOS:

- PPAs are built against Ubuntu's library versions (glibc, Qt, Boost, libstdc++) and can
  break `apt` dependency resolution or silently downgrade/upgrade unrelated system
  libraries when mixed into Debian.
- DragonOS's own FocalX PPA (`alphafox02/focalx_ppa`) is documented as x86_64-only and
  tied to a specific Ubuntu release, so it does not satisfy the ARM64 requirement.
- Debian's own repositories already package the core stack this installer targets
  (GNU Radio 3.10, VOLK, SoapySDR and its modules, GQRX, rtl-sdr, HackRF, bladeRF,
  LimeSuite, Airspy, UHD, rtl_433, readsb, SatDump, Wireshark, aircrack-ng, fldigi,
  WSJT-X, JS8Call, QSSTV, Gpredict, Chirp, CubicSDR, and more), for both `amd64` and
  `arm64`.

If a tool you need is genuinely not in Debian's repositories, add it to a profile's
`OPTIONAL` list first; the installer detects availability per package with
`apt-cache policy` and skips what is missing rather than failing the whole install.
If a tool is not packaged for Debian/ParrotOS at all (for example, it is only
distributed as a GitHub release binary, or only published to a git repository rather
than PyPI), use the `EXTERNAL_TOOLS` mechanism described above instead of trying to
force it into a profile's `REQUIRED`/`OPTIONAL` apt lists.

## Device permissions

After the `sdr-hardware` profile installs, its hook reloads udev rules and adds your
user to the `plugdev` group so SDR devices are usable without `sudo`. Log out and back
in (or reboot) for the group change to take effect.

Two device families need a one-time firmware/FPGA download that the installer does not
do automatically, because the images are non-free and cannot be redistributed by Debian:

- USRP: run `sudo uhd_images_downloader` if you use USRP hardware.
- bladeRF: run `bladeRF-install-firmware` if you use bladeRF hardware (the downloader
  tool itself is already installed as part of the `bladerf` package; it fetches FX3
  firmware and FPGA bitstreams directly from nuand.com).

Everything else (HackRF, RTL-SDR, LimeSDR, Airspy, AirspyHF) has its firmware/udev
rules fully handled by the packages themselves, with no extra download step needed.

ADALM-Pluto-compatible devices (PlutoSDR, PlutoSky R2, ANTSDR, LibreSDR, and similar)
are covered by the separate `plutosdr` profile, not `sdr-hardware`. These devices use
Analog Devices' libiio/IIO protocol rather than SoapySDR, so SoapySDR-based tools
already installed elsewhere (GQRX, CubicSDR, inspectrum, SoapySDRUtil) will not see
them. Use GNU Radio Companion's built-in PlutoSDR/IIO blocks (already available via the
`gnuradio` profile, since `libgnuradio-iio` is pulled in as a dependency), or the
`iio_info`/`iio_attr` command-line tools from the `plutosdr` profile, to interact with
these devices. Firmware for these boards is managed by the vendor's own tooling (for
example, `fw_update -t pluto` for PlutoSDR-family devices, or SD-card/QSPI flashing per
the vendor's manual) and is outside the scope of this installer.

YARD Stick One and other CC1111-based dongles supported by `rfcat` (covered by the
separate `rfcat` profile, installed via the external-tool mechanism rather than apt)
use the `dialout` group rather than `plugdev`, and their udev rules ship in rfcat's
own source tree rather than in the pipx-installed package. The `rfcat` profile's
post-install hook fetches those rules directly from rfcat's GitHub repository,
installs them to `/etc/udev/rules.d/`, reloads udev using the same diagnosis logic
described below, and adds your user to the `dialout` group. The same profile runs a
second hook for WHAD, which uses WHAD's own `winstall --rules yardstickone` helper to
copy the rules WHAD ships inside its package to
`/usr/lib/udev/rules.d/40-yardstickone.rules`. The two rule files cover the same
CC1111 VID/PIDs and the same `dialout` group, so having both is harmless; WHAD's hook
also handles `dialout` membership itself, so WHAD works even when installed without
`rfcat`. Flashing or updating the
dongle's own firmware (via CC-Bootloader and SDCC) is an interactive,
hardware-attached procedure and is not automated here, matching the scope decision
for USRP/bladeRF/PlutoSDR firmware above; prebuilt firmware images are published as
release assets on rfcat's GitHub releases page
(https://github.com/atlas0fd00m/rfcat/releases) if you want to do this yourself.

If reloading udev rules fails, the installer diagnoses why instead of aborting:

- If the `udev` package is missing, or `systemd-udevd` is installed but simply not
  started, it offers to install/start it (prompting first, unless `--yes` is set).
- If systemd reports an unmet start condition for `systemd-udevd.service` (for example,
  a read-only `/sys` mount, which is common in isolated VMs such as OrbStack machines
  configured with extra isolation, or in containers), that is an environment restriction
  the installer cannot fix. It logs a clear warning and continues rather than failing;
  device permissions may start working after a reboot, or on hardware without that
  restriction.

A failed udev reload is never fatal to the rest of the install either way.

## VOLK

`volk_profile` benchmarks VOLK's SIMD kernels against the actual CPU and writes the
result to `~/.volk/volk_config`, which GNU Radio reads at runtime. It is offered as a
prompt after the `gnuradio` profile installs (skippable with `--no-volk` or by
answering "n"). It is always run as the invoking user, never as root, so the config
file lands in the right home directory.

## Verification

Verification is software-only: it checks for installed packages, executables on `PATH`,
importable Python modules, and SoapySDR module registration. It does not require any
SDR hardware to be plugged in. Warnings (for example, a SoapySDR module that is
installed but not currently registered, or `volk_profile` not having been run yet) do
not fail the check; only missing packages/commands/modules do.

Re-run verification at any time without reinstalling anything:

```bash
./install.sh --verify-only --all
./install.sh --verify-only -p gnuradio -p sdr-hardware
```

## Testing on OrbStack

This repository is mounted into an OrbStack Debian Trixie (ARM64) VM at
`/rf-os-setup-script`:

```bash
ssh radio@orb
cd /rf-os-setup-script
./install.sh --dry-run --all      # sanity check, no system changes
./install.sh --all                # full install
./install.sh --verify-only --all  # confirm the install took
./install.sh --all                # re-run to confirm idempotence
```
