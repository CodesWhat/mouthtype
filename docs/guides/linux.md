# Linux

Linux support is experimental. Install a package or install from source to try it.

> [!WARNING]
> This guide covers Arch and Omarchy on x86_64 with Hyprland and PipeWire. For Ubuntu GNOME and Fedora KDE, follow the [GNOME and KDE setup guide](linux-gnome-kde.md).

## What exists

The source includes a daemon and CLI aimed at Linux x86_64 on Arch or Omarchy, with Hyprland and PipeWire.

| Feature | State |
| --- | --- |
| Cleanup | Basic is on by default and is deterministic. Fast and Thorough run local models on the CPU after an explicit prepare step. Thorough is Qwen3 4B here, not the Mac model. |
| Delivery | Recovery-only by default: a take is saved and nothing is pasted. The Omarchy plugin asks on first open whether to paste where you're typing. Automatic typing is an opt-in. |
| Spellings and phrases | Supported. |
| File transcription | One WAV, AIFF or M4A at a time, with your distro's `ffmpeg`. |
| Live word previews | Not available. |
| Secure-field detection | Hyprland can't identify password fields. On GNOME and KDE, Mouthtype saves the take to recovery when accessibility reports a password field. See [delivery and password fields](linux-gnome-kde.md) before enabling paste or typing. |
| Insertion verification | Not available. |

## Where Linux stands

Microphone takes, the pill, paste delivery, file import and local cleanup ran on one Arch/Omarchy machine with Hyprland 0.56 and PipeWire. HiDPI and multi-monitor setups are still unverified. Ubuntu GNOME and Fedora KDE have automated checks with synthetic audio and headless Wayland. Physical microphones on those desktops remain untested.

## Install a package

Starting with the next release after 0.14.0, the [releases page](https://github.com/CodesWhat/mouthtype/releases) has `.deb` and `.rpm` files for x86_64, each with a `.sha256` checksum. These don't update themselves: to update, download the next one and install it the same way.

Download the files for your distro and their `.sha256` files into an empty folder, then run the commands there.

**Debian 13 and Ubuntu 26.04** take the pair:

```bash
sha256sum -c mouthtype-linux_*_amd64.deb.sha256 mouthtype-linux-desktop_*_all.deb.sha256 &&
  sudo apt install ./mouthtype-linux_*_amd64.deb ./mouthtype-linux-desktop_*_all.deb &&
  mouthtype-linux-setup
```

**Ubuntu 24.04** takes the core package only. The desktop package needs a newer `xdg-desktop-portal`, so there's no GNOME or KDE window.

```bash
sha256sum -c mouthtype-linux_*_amd64.deb.sha256 &&
  sudo apt install ./mouthtype-linux_*_amd64.deb &&
  mouthtype-linux-setup
```

**Fedora 44** takes the pair:

```bash
sha256sum -c mouthtype-linux-*.x86_64.rpm.sha256 mouthtype-linux-desktop-*.noarch.rpm.sha256 &&
  sudo dnf install ./mouthtype-linux-*.x86_64.rpm ./mouthtype-linux-desktop-*.noarch.rpm &&
  mouthtype-linux-setup
```

`mouthtype-linux-setup` runs as your normal user and downloads the speech model (about 465 MiB). On Omarchy and Arch, use the source installer below.

## Install from source

The AUR package is currently a local test build, and the apt repository isn't published yet.

The source archive is at [mouthtype.app/source](https://mouthtype.app/source). From a checkout or the archive:

```bash
python3 tools/linux-desktop/install.py --prefix "$HOME/.local"
python3 tools/linux-desktop/setup.py
```

`setup.py` prepares the speech model (about 465 MiB), installs the Omarchy bar plugin with its login service and binds the shortcuts. Wait for setup to finish before trying your first take.

## First run

Press Super+Alt+M, speak, and press it again. Basic cleanup is already on, so the text comes back tidied. Delivery starts as recovery-only, so the take lands under Recent takes on Home. The first time you open the bar menu, a card asks where your words should go: paste where you're typing (recommended), or just save them. You can change it later in Paste Options.

## Better cleanup (optional)

Fast and Thorough clean up more than Basic. They need a one-time prepare step that downloads the model and the pinned upstream `llama-server` release (about 17 MB, checksum verified). Nothing is compiled. `python3 tools/linux-desktop/setup.py --cleanup fast --build-server` builds it locally instead, which needs git, cmake and a C++ toolchain. See the cleanup section of the [setup guide](../../tools/linux-desktop/README.md). If a model isn't ready or times out, you get the Basic text.

## Check and remove

`mouthtype-linux doctor` reports what's missing and how to fix it. From the source checkout or archive, run `python3 tools/linux-desktop/setup.py --uninstall` to remove the bar widget, shortcuts and login service link. Then run `python3 tools/linux-desktop/install.py --prefix "$HOME/.local" --uninstall` to remove the installed client. Models and recordings stay unless you pass `--purge` to the setup command.

## Guides

<!-- docs:cards -->

- [Ubuntu GNOME and Fedora KDE](linux-gnome-kde.md): experimental setup for Ubuntu 26.04 and Fedora 44 on Wayland, not yet verified on real hardware.
- [Linux desktop setup and testing](../../tools/linux-desktop/README.md): `tools/linux-desktop/README.md`.
- [Omarchy plugin](../../tools/omarchy-plugin/README.md): `tools/omarchy-plugin/README.md`. It adds a bar menu, a floating pill and a choice of toggle or hold shortcut. Its installer enables a login service unless you pass `--no-autostart`.
- [Agent install checklist](https://raw.githubusercontent.com/CodesWhat/mouthtype/main/website/public/linux/agent-install.md): an ordered install checklist for people and coding agents.

The speech-preparation helper downloads pinned model files, verifies their hashes and builds a dedicated environment. It doesn't record, register shortcuts or start a service.

## Install with apt

**Coming soon.** The signed apt repository is not published yet, so `sudo apt install mouthtype-linux` does not work
today. Everything below is built and tested, and goes live when the repository is hosted at `https://mouthtype.app/apt`.

For Debian 13 (trixie), Ubuntu 24.04 and newer, x86_64:

```bash
sudo install -d -m 755 /etc/apt/keyrings
sudo curl -fsSL https://mouthtype.app/apt/mouthtype-archive-keyring.gpg -o /etc/apt/keyrings/mouthtype-archive-keyring.gpg
sudo curl -fsSL https://mouthtype.app/apt/mouthtype.sources -o /etc/apt/sources.list.d/mouthtype.sources
sudo apt update
sudo apt install mouthtype-linux
mouthtype-linux-setup
```

The source setup is one time. After that, `sudo apt upgrade` updates the client. `mouthtype-linux-setup` runs as your
normal user and downloads the speech model (about 465 MiB). Before `sudo apt remove mouthtype-linux`, run
`mouthtype-linux-setup --uninstall` to remove the per-user bar widget and service link.

Hyprland is only a recommendation. Ubuntu 26.04 packages it; Debian 13 and Ubuntu 24.04 do not, so install it
yourself if you want the target-aware paste and type delivery. The Omarchy bar plugin needs Quickshell, which neither
distribution packages.
