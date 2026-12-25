#!/usr/bin/env bash

# DebianKit GOST manager. DebianKit installs this command once. After that,
# service administration is performed here instead of through debiankit.sh.

set -u

readonly GOST_CONFIG_FILE="${GOST_CONFIG_FILE:-/etc/gost/gost.yml}"
readonly GOST_SERVICE="gost"

print_usage() {
    cat <<'EOF'
GOST SOCKS5 manager

Usage:
  sudo gost.sh help
  sudo gost.sh list
  sudo gost.sh add
  sudo gost.sh remove SERVICE_NAME
  sudo gost.sh start
  sudo gost.sh stop
  sudo gost.sh restart
  sudo gost.sh status
  sudo gost.sh logs

Commands:
  help       Show this help message.
  list       Show configured SOCKS5 services and UDP status.
  add        Start the interactive wizard for a new SOCKS5 service.
  remove     Remove one service by name, then validate and reload GOST.
  start      Start gost.service.
  stop       Stop gost.service.
  restart    Restart gost.service.
  status     Show the gost.service status.
  logs       Show the latest 100 gost.service log entries.

The add wizard asks for the service name, TCP port, username, UDP relay choice,
password and password confirmation. Press Enter at the password prompt to
generate a random password. Password input is hidden.

Configuration:
  /etc/gost/gost.yml
  The service is managed by systemd as gost.service.

Notes:
  All service and configuration commands require root privileges.
  UDP relay is disabled by default and requires UDP to be allowed by the VPS
  provider and firewall. Configuration changes are backed up and rolled back
  if the service cannot restart successfully.
EOF
}

require_root() {
    [[ "$(id -u)" -eq 0 ]] || {
        printf 'ERROR: root privileges are required.\n' >&2
        return 1
    }
}

require_config() {
    [[ -f "$GOST_CONFIG_FILE" && ! -L "$GOST_CONFIG_FILE" ]] || {
        printf 'ERROR: GOST is not configured at %s.\n' "$GOST_CONFIG_FILE" >&2
        return 1
    }
}

require_tools() {
    local command_name
    for command_name in python3 systemctl ss; do
        command -v "$command_name" >/dev/null 2>&1 || {
            printf 'ERROR: required command is missing: %s\n' "$command_name" >&2
            return 1
        }
    done
}

list_services() {
    require_config || return 1
    command -v python3 >/dev/null 2>&1 || { printf 'ERROR: python3 is required.\n' >&2; return 1; }
    python3 - "$GOST_CONFIG_FILE" <<'PY'
import re
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()
lines = text.splitlines(keepends=True)
services_index = next((i for i, line in enumerate(lines) if line.rstrip("\r\n") == "services:"), None)
if services_index is None:
    raise SystemExit("ERROR: configuration has no top-level services section")
region_end = services_index + 1
while region_end < len(lines):
    line = lines[region_end]
    if line.strip() and not line[:1].isspace() and not line.startswith("- name:"):
        break
    region_end += 1
blocks = []
starts = [i for i in range(services_index + 1, region_end) if lines[i].startswith("- name:")]
for offset, start in enumerate(starts):
    end = starts[offset + 1] if offset + 1 < len(starts) else region_end
    blocks.append("".join(lines[start:end]))
found = False
print("NAME\tPORT\tUSERNAME\tUDP")
for block in blocks:
    name = re.search(r"(?m)^- name:\s*([A-Za-z0-9_.-]+)\s*$", block)
    if not name:
        continue
    port = re.search(r"(?m)^\s+addr:\s*:(\d+)\s*$", block)
    user = re.search(r"(?m)^\s+username:\s*([^\s]+)\s*$", block)
    udp = bool(re.search(r"(?m)^\s+udp:\s*true\s*$", block, re.I))
    print(f"{name.group(1)}\t{port.group(1) if port else '-'}\t{user.group(1) if user else '-'}\t{'yes' if udp else 'no'}")
    found = True
if not found:
    print("(no managed SOCKS5 services)")
PY
}

validate_value() {
    local label="$1" value="$2" pattern="$3"
    [[ "$value" =~ $pattern ]] || {
        printf 'ERROR: invalid %s.\n' "$label" >&2
        return 1
    }
}

change_config() {
    local operation="$1" name="${2:-}" port="${3:-}" username="${4:-}" password=''
    local directory temporary backup secret_file
    require_root || return 1
    require_config || return 1
    require_tools || return 1
    [[ -w "$(dirname -- "$GOST_CONFIG_FILE")" ]] || {
        printf 'ERROR: GOST configuration directory is not writable.\n' >&2
        return 1
    }

    if [[ "$operation" == add ]]; then
        read -r -p 'SOCKS5 service name [socks5-1080]: ' name || return 1
        name=${name:-socks5-1080}
        validate_value 'service name' "$name" '^[A-Za-z0-9_.-]{1,32}$' || return 1
        read -r -p 'SOCKS5 port [1080]: ' port || return 1
        port=${port:-1080}
        validate_value 'port' "$port" '^[0-9]{1,5}$' || return 1
        (( port >= 1024 && port <= 65535 )) || { printf 'ERROR: port must be between 1024 and 65535.\n' >&2; return 1; }
        read -r -p 'SOCKS5 username [proxy]: ' username || return 1
        username=${username:-proxy}
        validate_value 'username' "$username" '^[A-Za-z0-9_.-]{1,32}$' || return 1
        local udp_enabled
        read -r -p 'Enable UDP relay? [y/N]: ' udp_enabled || return 1
        case "${udp_enabled,,}" in
            y|yes) udp_enabled=yes ;;
            ''|n|no) udp_enabled=no ;;
            *) printf 'ERROR: please answer y or n for UDP relay.\n' >&2; return 1 ;;
        esac
        read -r -s -p 'SOCKS5 password [Enter = generate]: ' password || return 1
        printf '\n'
        if [[ -z "$password" ]]; then
            password=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 20)
            printf 'Generated password: %s\n' "$password"
        else
            local password_confirmation
            read -r -s -p 'Confirm SOCKS5 password: ' password_confirmation || return 1
            printf '\n'
            [[ "$password" == "$password_confirmation" ]] || {
                printf 'ERROR: passwords do not match.\n' >&2
                return 1
            }
        fi
        validate_value 'password' "$password" '^[A-Za-z0-9_.@%+-]{8,128}$' || return 1
        if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:|\])$port$"; then
            printf 'ERROR: port %s is already in use.\n' "$port" >&2
            return 1
        fi
    else
        validate_value 'service name' "$name" '^[A-Za-z0-9_.-]{1,32}$' || return 1
    fi

    directory=$(dirname -- "$GOST_CONFIG_FILE")
    temporary=$(mktemp "$directory/.gost.yml.XXXXXX") || return 1
    backup=$(mktemp "$directory/.gost.yml.backup.XXXXXX") || { rm -f -- "$temporary"; return 1; }
    secret_file=$(mktemp "$directory/.gost.secret.XXXXXX") || { rm -f -- "$temporary" "$backup"; return 1; }
    chmod 0600 "$secret_file" || { rm -f -- "$temporary" "$backup" "$secret_file"; return 1; }
    printf '%s' "$password" > "$secret_file" || { rm -f -- "$temporary" "$backup" "$secret_file"; return 1; }
    cleanup_manager_files() { rm -f -- "$temporary" "$backup" "$secret_file"; }
    trap cleanup_manager_files RETURN
    cp -a -- "$GOST_CONFIG_FILE" "$backup" || return 1

    if ! python3 - "$GOST_CONFIG_FILE" "$temporary" "$operation" "$name" "$port" "$username" "$secret_file" "${udp_enabled:-no}" <<'PY'
import re
import sys

source, target, operation, name, port, username, password_file, udp_enabled = sys.argv[1:]
password = open(password_file, encoding="utf-8").read()
text = open(source, encoding="utf-8").read()
lines = text.splitlines(keepends=True)
services_index = next((i for i, line in enumerate(lines) if line.rstrip("\r\n") == "services:"), None)
if services_index is None:
    raise SystemExit("ERROR: configuration has no top-level services section")
region_end = services_index + 1
while region_end < len(lines):
    line = lines[region_end]
    if line.strip() and not line[:1].isspace() and not line.startswith("- name:"):
        break
    region_end += 1
starts = [i for i in range(services_index + 1, region_end) if lines[i].startswith("- name:")]
blocks = []
for offset, start in enumerate(starts):
    end = starts[offset + 1] if offset + 1 < len(starts) else region_end
    blocks.append("".join(lines[start:end]))
header = "".join(lines[:services_index + 1])
suffix = "".join(lines[region_end:])
records = []
for block in blocks:
    match = re.search(r"(?m)^- name:\s*([A-Za-z0-9_.-]+)\s*$", block)
    if not match:
        raise SystemExit("ERROR: configuration contains an invalid service name")
    service_name = match.group(1)
    address = re.search(r"(?m)^\s+addr:\s*:(\d+)\s*$", block)
    records.append((service_name, address.group(1) if address else "", block))

if operation == "add":
    if any(item[0] == name for item in records):
        raise SystemExit("ERROR: a service with that name already exists")
    if any(item[1] == port for item in records):
        raise SystemExit("ERROR: a service with that port already exists")
    udp = "    metadata:\n      udp: true\n      udpBufferSize: 4096\n" if udp_enabled == "yes" else ""
    records.append((name, port, f"""- name: {name}
  addr: :{port}
  handler:
    type: socks5
    auth:
      username: '{username}'
      password: '{password}'
{udp}  listener:
    type: tcp
"""))
elif operation == "remove":
    before = len(records)
    records = [item for item in records if item[0] != name]
    if len(records) == before:
        raise SystemExit("ERROR: service was not found")
    if not records:
        raise SystemExit("ERROR: at least one SOCKS5 service must remain")

open(target, "w", encoding="utf-8").write(header + "\n".join(item[2].rstrip("\r\n") for item in records) + "\n" + suffix)
PY
    then
        rm -f -- "$temporary"
        return 1
    fi
    chmod 0600 "$temporary" || return 1
    mv -fT -- "$temporary" "$GOST_CONFIG_FILE" || return 1
    if ! systemctl restart "$GOST_SERVICE" >/dev/null 2>&1 || ! systemctl is-active --quiet "$GOST_SERVICE"; then
        cp -a -- "$backup" "$GOST_CONFIG_FILE"
        systemctl restart "$GOST_SERVICE" >/dev/null 2>&1 || true
        printf 'ERROR: GOST failed to reload. The previous configuration was restored.\n' >&2
        return 1
    fi
    printf 'GOST configuration updated successfully.\n'
}

case "${1:-help}" in
    list)
        list_services
        ;;
    add)
        [[ $# -eq 1 ]] || { printf 'ERROR: add is interactive. Run: sudo gost.sh add\n' >&2; exit 2; }
        change_config add
        ;;
    remove|delete)
        [[ $# -eq 2 ]] || { print_usage >&2; exit 2; }
        change_config remove "$2"
        ;;
    start|stop|restart|status|logs)
        require_root || exit 1
        case "$1" in
            logs) journalctl -u "$GOST_SERVICE" --no-pager -n 100 ;;
            status) systemctl status "$GOST_SERVICE" --no-pager ;;
            *) systemctl "$1" "$GOST_SERVICE" ;;
        esac
        ;;
    help|-h|--help)
        print_usage
        ;;
    *)
        print_usage >&2
        exit 2
        ;;
esac
