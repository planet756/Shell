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
09. Reinstall OS
10. Install GOST
00. Exit
```

Supported Debian versions are 11, 12 and 13. Actions require root privileges.

## Common commands

```bash
sudo bash debiankit.sh debian docker
sudo bash debiankit.sh debian nodejs
sudo bash debiankit.sh debian go
bash debiankit.sh --help
```

## GOST SOCKS5

Menu option 10 installs GOST, creates the empty base configuration `/etc/gost/gost.yml`, and installs the standalone manager `/usr/local/sbin/gost.sh`. It does not create a SOCKS5 service or ask for credentials. GOST is downloaded from its official GitHub Release and verified with `checksums.txt`.

After installation, use `gost.sh` directly:

```bash
sudo gost.sh help
sudo gost.sh list
sudo gost.sh add
sudo gost.sh remove SERVICE_NAME
sudo gost.sh restart
sudo gost.sh status
sudo gost.sh logs
sudo gost.sh validate
sudo gost.sh diagnose
sudo gost.sh version
sudo gost.sh update
```

`add` is interactive. It asks for the service name, port, username, UDP relay and password. Leave the username or password empty to generate random values. UDP is disabled by default. Configuration changes are backed up and rolled back if GOST cannot restart.

`update` updates the GOST binary. To update the installed `gost.sh` manager script, run DebianKit again and select `10. Install GOST`.

## Reinstall OS

Supported presets:

```bash
sudo bash debiankit.sh reinstall debian13
sudo bash debiankit.sh reinstall windows10-iot-ltsc
bash debiankit.sh reinstall --dry-run debian13
sudo bash debiankit.sh reinstall reset
bash debiankit.sh reinstall --help
```

- Debian 13 uses the official network installer.
- Windows uses Windows 10 IoT Enterprise LTSC 2021 (x64) from NTriver by default.
- English is built in. Other languages require a custom URL.
- The current hostname is preserved by default.
- Reinstallation erases all data on the target disk. Back up important data first.
- The installer can be monitored through VNC, SSH and the temporary web log.
- Reinstallation requires x86_64 Linux with GRUB. Secure Boot, WSL and containers are unsupported.
