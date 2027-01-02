# Shell

DebianKit is a modular Debian server setup and OS reinstallation toolkit.

## Run

```bash
sudo bash debiankit.sh
```

Remote start:

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/planet756/Shell/main/debiankit.sh)"
```

## Menu

```text
01. Update Debian Sources
02. Initialize User
03. Install BBR
04. Install Docker
05. Install Telegraf
06. Install Komari Agent (Non-Root)
07. Install Node.js (Official Binary)
08. Install Go (Official Binary)
09. Install GOST
00. Reinstall OS
q. Exit
```

Supported Debian versions are 11, 12 and 13. Actions require root privileges.

## Common commands

```bash
sudo bash debiankit.sh debian docker
sudo bash debiankit.sh debian nodejs
sudo bash debiankit.sh debian go
bash debiankit.sh --help
```

## Komari Agent

Select `06` or run `sudo bash debiankit.sh debian komari`. Paste the panel arguments from `-e` onward, or press Enter for manual setup. The token appears as `******`. Review the panel URL and each parsed option, then press Enter to continue or type `n` to cancel.

DebianKit installs the latest release by default and remembers `--install-version`, `--install-ghproxy`, `--install-dir` and `--install-service-name`. Monitoring flags go directly to the Agent. Use `--disable-auto-update` and `--disable-web-ssh` to turn off updates and remote control.

One systemd service runs as `komari` (UID/GID `5774`) with `CAP_NET_RAW` for ICMP when available. To edit settings, decline binary replacement. Failed connection checks roll back the changes.

```bash
systemctl status komari-agent
sudo journalctl -u komari-agent -f
```

## GOST SOCKS5

Menu option `09. Install GOST` verifies the official Linux binary (amd64 or arm64) and installs it at `/usr/local/bin/gost`. It creates an empty configuration and installs `/usr/local/sbin/gost.sh`. Existing installations from other sources are left untouched.

The systemd service runs as `gost` (UID/GID `5775`). It reads `/etc/gost/gost.yml` through standard input so the file stays private to root (`0600`).

After installation, use `gost.sh` directly:

```bash
gost.sh help
gost.sh list
gost.sh add
gost.sh server
gost.sh remove SERVICE_NAME
gost.sh restart
gost.sh status
gost.sh update
```

`gost.sh add` asks for a public domain or IP on first use. Press Enter to detect the public IPv4 address. The address is saved as a comment in `gost.yml` for future node links. Change it with `gost.sh server`.

Leave the username or password blank to generate it. UDP is off by default. Passwords and new SOCKS5 links are shown only in an interactive terminal.

Adding the first node starts GOST and enables it at boot. Removing the last stops and disables GOST, keeping the server address. Other edits and binary updates preserve the running and boot settings. `gost.sh restart` leaves the boot setting unchanged.

Select `09` again to refresh the manager before checking GitHub. Replacing the binary and starting stopped nodes are separate choices, both defaulting to No. `gost.sh update` installs a newer binary or repairs a missing or unreadable one. Both paths verify SHA-256 and roll back failed updates.

## Reinstall OS

Choose `00. Reinstall OS` → `01. Debian 13`, `02. Debian 13 Minimal` or `03. Windows 10 IoT Enterprise LTSC 2021`.

```bash
sudo bash debiankit.sh reinstall debian13
sudo bash debiankit.sh reinstall debian13-minimal
sudo bash debiankit.sh reinstall windows10-iot-ltsc
bash debiankit.sh reinstall --dry-run debian13-minimal
bash debiankit.sh reinstall --help
```

- Both Debian profiles use the official network installer. Minimal skips the standard utilities task and uses temporary swap only during installation.
- Debian asks for the SSH port (default 22) and temporary web progress port (default 8080). Enter the internal ports behind NAT. Use `--ssh-port` or `--web-port` to skip the corresponding prompt.
- Minimal targets 256 MiB RAM and a 4 GiB disk. Below 512 MiB usable RAM, supported cloud disk and network drivers are required.
- Windows uses Windows 10 IoT Enterprise LTSC 2021 (x64) from NTriver by default.
- Windows caches and verifies the full ISO in RAM before erasing the disk. Allow at least the ISO size plus 1.5 GiB of RAM and a 48 GiB system disk.
- English is built in. Other languages require a custom URL.
- The current hostname is preserved by default.
- Reinstallation erases the entire system disk. Root and GRUB must be on the same disk. Back up important data first.
- UEFI requires the system disk's EFI partition mounted at `/boot/efi`. Both Debian profiles stop if the system disk contains RAID members.
- The installer can be monitored through VNC, SSH and the temporary web log.
- Start from x86_64 Debian or Ubuntu with GRUB. Secure Boot, WSL and containers are unsupported.

At the final reboot prompt, press Enter to cancel and remove staged files. Only `y` or `yes` schedules installation and reboots immediately. To clear interrupted preparation before a reboot, run `sudo bash debiankit.sh reinstall reset`.
