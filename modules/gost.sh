#!/usr/bin/env bash

# DebianKit GOST manager. DebianKit installs this command once. After that,
# service administration is performed here instead of through debiankit.sh.

set -u

readonly GOST_CONFIG_FILE="${GOST_CONFIG_FILE:-/etc/gost/gost.yml}"
readonly GOST_SERVICE="gost"
readonly GOST_LOCK_FILE="${GOST_LOCK_FILE:-/run/debiankit-gost.lock}"
readonly GOST_MANAGER_PATH="${GOST_MANAGER_PATH:-/usr/local/sbin/gost.sh}"
readonly GOST_SERVER_FILE="${GOST_SERVER_FILE:-/etc/gost/server.conf}"
GOST_LOCK_FD=''

print_usage() {
    local gost_version=''
    if command -v gost >/dev/null 2>&1; then
        gost_version=$(gost -V 2>/dev/null | head -n1 || true)
    fi
    printf 'GOST SOCKS5 manager%s\n\n' "${gost_version:+ - $gost_version}"
    cat <<'EOF'
Commands:
  help       Show this help message.
  list       Show configured SOCKS5 services, credentials and UDP status.
  add        Set the server address if missing, then add a SOCKS5 service.
  server     View or change the public server address used in node links.
  remove     Remove a service by name. Removing the last one stops GOST.
  restart    Restart gost.service.
  status     Show the gost.service status.
  update     Install the official GOST package only when a newer release exists.

Configuration:
  /etc/gost/gost.yml
  The service is managed by systemd as gost.service.
  The public server address is stored in /etc/gost/server.conf.

Notes:
  Root required. UDP is off by default. Changes roll back if restart fails.
EOF
}

print_socks5_link() {
    local host="$1" link
    link=$(python3 - "$host" "$username" "$secret_file" "$port" <<'PY'
import sys
from urllib.parse import quote

host, username, password_file, port = sys.argv[1:]
password = open(password_file, encoding="utf-8").read()
if ":" in host:
    host = f"[{host}]"
print(f"socks5://{quote(username, safe='')}:{quote(password, safe='')}@{host}:{port}")
PY
    ) || {
        printf 'WARNING: could not build the SOCKS5 node link.\n' >&2
        return 0
    }
    printf '\nSOCKS5 node link:\n%s\n' "$link"
}

normalize_server_address() {
    python3 - "$1" <<'PY'
import ipaddress
import re
import sys

host = sys.argv[1]
if "%" in host:
    sys.exit(1)
try:
    if host.startswith("[") and host.endswith("]"):
        host = str(ipaddress.IPv6Address(host[1:-1]))
    else:
        host = str(ipaddress.ip_address(host))
except ValueError:
    name = host.removesuffix(".")
    if len(name) > 253 or re.fullmatch(r"[0-9.]+", name) or not all(
        re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", part)
        for part in name.split(".")
    ):
        sys.exit(1)
print(host)
PY
}

configure_server_address() {
    local mode="$1" current='' address directory temporary
    local -n selected="$2"
    directory=$(dirname -- "$GOST_SERVER_FILE")
    if [[ -L "$directory" || -L "$GOST_SERVER_FILE" || ( -e "$GOST_SERVER_FILE" && ! -f "$GOST_SERVER_FILE" ) ]]; then
        printf 'ERROR: unsafe GOST server address path.\n' >&2
        return 1
    fi
    if [[ -s "$GOST_SERVER_FILE" ]]; then
        current=$(<"$GOST_SERVER_FILE") || return 1
        current=$(normalize_server_address "$current") || current=''
    fi
    if [[ "$mode" == add && -n "$current" ]]; then
        selected=$current
        return 0
    fi
    [[ -n "$current" ]] && printf 'Current server address: %s\n' "$current"
    read -r -p "Server address [${current:-auto-detect}]: " address || return 1
    address=${address:-$current}
    if [[ -z "$address" ]]; then
        if ! address=$(curl -4 -fsS --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null) ||
           [[ ! "$address" =~ ^[0-9.]+$ ]]; then
            printf 'ERROR: could not detect a public IPv4 address. Enter a domain or IP manually.\n' >&2
            return 1
        fi
    fi
    address=$(normalize_server_address "$address") || {
        printf 'ERROR: enter a domain or IP address without a scheme or port.\n' >&2
        return 1
    }
    [[ -d "$directory" ]] || install -d -m 0755 "$directory" || return 1
    temporary=$(mktemp "$directory/.server.conf.XXXXXX") || return 1
    if ! printf '%s\n' "$address" > "$temporary" || ! mv -fT -- "$temporary" "$GOST_SERVER_FILE"; then
        rm -f -- "$temporary"
        printf 'ERROR: failed to save the GOST server address.\n' >&2
        return 1
    fi
    selected=$address
    printf 'Server address saved: %s\n' "$address"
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
    for command_name in python3 systemctl ss flock; do
        command -v "$command_name" >/dev/null 2>&1 || {
            printf 'ERROR: required command is missing: %s\n' "$command_name" >&2
            return 1
        }
    done
}

secure_service_config() {
    # The new installation uses GOST's official DynamicUser systemd unit.
    # Its transient UID cannot own a persistent file, so keep the config root-owned.
    chown root:root "$GOST_CONFIG_FILE" || return 1
    chmod 0644 "$GOST_CONFIG_FILE"
}

acquire_manager_lock() {
    [[ -n "$GOST_LOCK_FD" ]] && return 0
    exec {GOST_LOCK_FD}>"$GOST_LOCK_FILE" || {
        printf 'ERROR: cannot create the GOST manager lock.\n' >&2
        return 1
    }
    flock -n "$GOST_LOCK_FD" || {
        printf 'ERROR: another GOST operation is already running.\n' >&2
        return 1
    }
}

validate_configuration() {
    require_config || return 1
    require_tools || return 1
    python3 - "$GOST_CONFIG_FILE" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
lines = text.splitlines()
if "services:" not in lines:
    raise SystemExit("ERROR: configuration has no top-level services section")
names = set()
ports = set()
for index, line in enumerate(lines):
    if not line.startswith("- name:"):
        continue
    name = line.split(":", 1)[1].strip()
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", name):
        raise SystemExit(f"ERROR: invalid service name near line {index + 1}")
    if name in names:
        raise SystemExit(f"ERROR: duplicate service name: {name}")
    names.add(name)
    block = "\n".join(lines[index:index + 20])
    port = re.search(r"(?m)^\s+addr:\s*:(\d+)\s*$", block)
    if not port or not 1024 <= int(port.group(1)) <= 65535:
        raise SystemExit(f"ERROR: invalid port for service: {name}")
    if port.group(1) in ports:
        raise SystemExit(f"ERROR: duplicate service port: {port.group(1)}")
    ports.add(port.group(1))
    if "type: socks5" not in block or "username:" not in block or "password:" not in block:
        raise SystemExit(f"ERROR: incomplete SOCKS5 authentication for service: {name}")
if not names:
    raise SystemExit("ERROR: no SOCKS5 services are configured")
print(f"Configuration is valid ({len(names)} service(s)).")
PY
}

diagnose_gost() {
    require_root || return 1
    validate_configuration || return 1
    local active='no'
    systemctl is-active --quiet "$GOST_SERVICE" && active='yes'
    printf 'Service active: %s\n' "$active"
    list_services
    printf '\nTCP listeners:\n'
    ss -H -ltn | awk '{print $4}'
    printf '\nUDP listeners:\n'
    ss -H -lun | awk '{print $4}'
    [[ "$active" == yes ]] || return 1
}

update_gost() (
    local architecture version installed_version asset temp_dir expected_sha actual_sha package_name package_architecture
    local old_active=no config_file="$GOST_CONFIG_FILE" config_present=no
    require_root || return 1
    require_tools || return 1
    for command_name in curl sha256sum dpkg-deb dpkg sed awk install; do
        command -v "$command_name" >/dev/null 2>&1 || {
            printf 'ERROR: required command is missing: %s\n' "$command_name" >&2
            return 1
        }
    done
    acquire_manager_lock || return 1
    case "$(uname -m)" in
        x86_64|amd64) architecture=amd64 ;;
        aarch64|arm64) architecture=arm64 ;;
        *) printf 'ERROR: GOST Debian packages support amd64 and arm64.\n' >&2; return 1 ;;
    esac
    systemctl is-active --quiet "$GOST_SERVICE" && old_active=yes
    temp_dir=$(mktemp -d) || return 1
    trap 'rm -rf -- "$temp_dir"' EXIT
    curl -4 -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 2 \
        https://api.github.com/repos/go-gost/gost/releases/latest -o "$temp_dir/release.json" || {
        printf 'ERROR: failed to resolve the latest GOST release.\n' >&2; return 1;
    }
    version=$(sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"(v[0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' "$temp_dir/release.json" | head -n1)
    [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'ERROR: invalid GOST release tag.\n' >&2; return 1; }
    installed_version=''
    if command -v gost >/dev/null 2>&1; then
        installed_version=$(gost -V 2>/dev/null | sed -nE 's/^gost[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1 || true)
    fi
    if [[ -n "$installed_version" ]] && dpkg --compare-versions "$installed_version" ge "${version#v}"; then
        printf 'GOST is already up to date (%s).\n' "$installed_version"
        return 0
    fi
    asset="gost_${version#v}_linux_${architecture}.deb"
    curl -4 -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 2 \
        "https://github.com/go-gost/gost/releases/download/$version/$asset" -o "$temp_dir/gost.deb" || {
        printf 'ERROR: failed to download the official GOST package.\n' >&2; return 1;
    }
    curl -4 -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 2 \
        "https://github.com/go-gost/gost/releases/download/$version/checksums.txt" -o "$temp_dir/checksums.txt" || {
        printf 'ERROR: failed to download the GOST checksum manifest.\n' >&2; return 1;
    }
    expected_sha=$(awk -v name="$asset" '$2 == name || $2 == "*"name {print $1; exit}' "$temp_dir/checksums.txt")
    [[ "$expected_sha" =~ ^[a-fA-F0-9]{64}$ ]] || { printf 'ERROR: GOST checksum is missing.\n' >&2; return 1; }
    actual_sha=$(sha256sum "$temp_dir/gost.deb" | awk '{print $1}')
    [[ "$actual_sha" == "$expected_sha" ]] || { printf 'ERROR: GOST package checksum verification failed.\n' >&2; return 1; }
    package_name=$(dpkg-deb -f "$temp_dir/gost.deb" Package 2>/dev/null) || return 1
    package_architecture=$(dpkg-deb -f "$temp_dir/gost.deb" Architecture 2>/dev/null) || return 1
    [[ "$package_name" == gost && "$package_architecture" == "$architecture" ]] || {
        printf 'ERROR: GOST package metadata is unexpected.\n' >&2; return 1;
    }
    if [[ -f "$config_file" && ! -L "$config_file" ]]; then
        config_present=yes
        cp -a -- "$config_file" "$temp_dir/gost.yml.old" || return 1
    fi
    rollback_update() {
        if [[ "$config_present" == yes ]]; then
            install -m 0600 "$temp_dir/gost.yml.old" "$config_file" || true
            secure_service_config || true
        fi
        systemctl daemon-reload >/dev/null 2>&1 || true
        if [[ "$old_active" == yes ]]; then
            systemctl restart "$GOST_SERVICE" >/dev/null 2>&1 || true
        else
            systemctl stop "$GOST_SERVICE" >/dev/null 2>&1 || true
        fi
    }
    dpkg --unpack "$temp_dir/gost.deb" >/dev/null 2>&1 || {
        rollback_update
        printf 'ERROR: failed to unpack GOST.\n' >&2
        return 1
    }
    dpkg --configure gost >/dev/null 2>&1 || {
        rollback_update
        printf 'ERROR: failed to configure GOST.\n' >&2
        return 1
    }
    systemctl daemon-reload >/dev/null 2>&1 || {
        rollback_update
        return 1
    }
    systemctl restart "$GOST_SERVICE" >/dev/null 2>&1 || {
        rollback_update
        printf 'ERROR: GOST failed to restart after update. Configuration was restored.\n' >&2
        return 1
    }
    if ! systemctl is-active --quiet "$GOST_SERVICE"; then
        rollback_update
        printf 'ERROR: GOST is not active after update. Configuration was restored.\n' >&2
        return 1
    fi
    printf 'GOST updated to %s.\n' "$version"
)

list_services() {
    require_root || return 1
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
rows = []
for block in blocks:
    name = re.search(r"(?m)^- name:\s*([A-Za-z0-9_.-]+)\s*$", block)
    if not name:
        continue
    port = re.search(r"(?m)^\s+addr:\s*:(\d+)\s*$", block)
    user = re.search(r"(?m)^\s+username:\s*['\"]?([^'\"\s]+)['\"]?\s*$", block)
    password = re.search(r"(?m)^\s+password:\s*['\"]?([^'\"\s]+)['\"]?\s*$", block)
    udp = bool(re.search(r"(?m)^\s+udp:\s*true\s*$", block, re.I))
    rows.append((name.group(1), port.group(1) if port else '-', user.group(1) if user else '-', password.group(1) if password else '-', 'yes' if udp else 'no'))
    found = True
if not found:
    print("(no managed SOCKS5 services)")
else:
    headers = ("NAME", "PORT", "USERNAME", "PASSWORD", "UDP")
    widths = [max(len(headers[i]), *(len(row[i]) for row in rows)) for i in range(len(headers))]
    print("  ".join(headers[i].ljust(widths[i]) for i in range(len(headers))))
    print("  ".join("-" * widths[i] for i in range(len(headers))))
    for row in rows:
        print("  ".join(row[i].ljust(widths[i]) for i in range(len(row))))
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
    local directory temporary backup secret_file server_address remaining
    require_root || return 1
    require_tools || return 1
    if [[ "$operation" != add ]]; then
        require_config || return 1
    fi
    acquire_manager_lock || return 1
    if [[ ! -d "$(dirname -- "$GOST_CONFIG_FILE")" ]]; then
        [[ "$operation" == add ]] || {
            printf 'ERROR: GOST configuration directory does not exist.\n' >&2
            return 1
        }
        install -d -m 0755 "$(dirname -- "$GOST_CONFIG_FILE")" || return 1
    fi
    [[ -w "$(dirname -- "$GOST_CONFIG_FILE")" ]] || {
        printf 'ERROR: GOST configuration directory is not writable.\n' >&2
        return 1
    }

    if [[ "$operation" == add ]]; then
        configure_server_address add server_address || return 1
        read -r -p 'SOCKS5 service name [socks5-1080]: ' name || return 1
        name=${name:-socks5-1080}
        validate_value 'service name' "$name" '^[A-Za-z0-9_.-]{1,32}$' || return 1
        read -r -p 'SOCKS5 port [1080]: ' port || return 1
        port=${port:-1080}
        validate_value 'port' "$port" '^[0-9]{1,5}$' || return 1
        (( port >= 1024 && port <= 65535 )) || { printf 'ERROR: port must be between 1024 and 65535.\n' >&2; return 1; }
        read -r -p 'SOCKS5 username [Enter = generate]: ' username || return 1
        if [[ -z "$username" ]]; then
            username="proxy_$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 10)"
            printf 'Generated username: %s\n' "$username"
        fi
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
    if [[ ! -e "$GOST_CONFIG_FILE" ]]; then
        printf 'services:\n' > "$GOST_CONFIG_FILE" || return 1
        chmod 0644 "$GOST_CONFIG_FILE" || return 1
    fi
    temporary=$(mktemp "$directory/.gost.yml.XXXXXX") || return 1
    backup=$(mktemp "$directory/.gost.yml.backup.XXXXXX") || { rm -f -- "$temporary"; return 1; }
    secret_file=$(mktemp "$directory/.gost.secret.XXXXXX") || { rm -f -- "$temporary" "$backup"; return 1; }
    chmod 0600 "$secret_file" || { rm -f -- "$temporary" "$backup" "$secret_file"; return 1; }
    printf '%s' "$password" > "$secret_file" || { rm -f -- "$temporary" "$backup" "$secret_file"; return 1; }
    cleanup_manager_files() { rm -f -- "$temporary" "$backup" "$secret_file"; }
    trap cleanup_manager_files RETURN
    cp -- "$GOST_CONFIG_FILE" "$backup" || return 1

    remaining=$(python3 - "$GOST_CONFIG_FILE" "$temporary" "$operation" "$name" "$port" "$username" "$secret_file" "${udp_enabled:-no}" <<'PY'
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

services = "".join(item[2].rstrip("\r\n") + "\n" for item in records)
with open(target, "w", encoding="utf-8") as output:
    output.write(header + services + suffix)
print(len(records))
PY
    ) || return 1
    if [[ "$remaining" == 0 ]]; then
        # Keep the original configuration in place until GOST has stopped.
        local was_active=no state
        systemctl is-active --quiet "$GOST_SERVICE" && was_active=yes
        if ! systemctl stop "$GOST_SERVICE" ||
           ! state=$(systemctl show --property=ActiveState --value "$GOST_SERVICE") ||
           [[ "$state" != inactive ]]; then
            printf 'ERROR: could not confirm GOST stopped. The configuration is unchanged.\n' >&2
        elif ! mv -fT -- "$temporary" "$GOST_CONFIG_FILE"; then
            printf 'ERROR: could not remove the last service. The configuration is unchanged.\n' >&2
        else
            printf 'Last SOCKS5 service removed. GOST stopped.\n'
            return 0
        fi
        if [[ "$was_active" == yes ]] && ! systemctl start "$GOST_SERVICE"; then
            printf 'ERROR: could not start GOST with the original configuration.\n' >&2
        fi
        return 1
    fi
    chmod 0644 "$temporary" || return 1
    mv -fT -- "$temporary" "$GOST_CONFIG_FILE" || return 1
    secure_service_config || {
        cp -a -- "$backup" "$GOST_CONFIG_FILE"
        secure_service_config || true
        printf 'ERROR: could not set GOST configuration ownership for gost.service.\n' >&2
        return 1
    }
    if ! systemctl restart "$GOST_SERVICE" >/dev/null 2>&1 || ! systemctl is-active --quiet "$GOST_SERVICE"; then
        cp -a -- "$backup" "$GOST_CONFIG_FILE"
        secure_service_config || true
        systemctl restart "$GOST_SERVICE" >/dev/null 2>&1 || true
        printf 'ERROR: GOST failed to reload. The previous configuration was restored.\n' >&2
        return 1
    fi
    printf 'GOST configuration updated successfully.\n'
    if [[ "$operation" == add ]]; then
        print_socks5_link "$server_address"
    fi
}

show_gost_version() {
    require_root || return 1
    if command -v gost >/dev/null 2>&1; then
        printf 'GOST: '
        gost -V 2>/dev/null | head -n1 || true
    else
        printf 'GOST: not installed\n'
    fi
}

case "${1:-help}" in
    list)
        list_services
        ;;
    add)
        [[ $# -eq 1 ]] || { printf 'ERROR: add is interactive. Run: gost.sh add\n' >&2; exit 2; }
        change_config add
        ;;
    server)
        require_root || exit 1
        acquire_manager_lock || exit 1
        configure_server_address edit server_address
        ;;
    remove|delete)
        [[ $# -eq 2 ]] || { print_usage >&2; exit 2; }
        change_config remove "$2"
        ;;
    restart|status)
        require_root || exit 1
        case "$1" in
            status) systemctl status "$GOST_SERVICE" --no-pager ;;
            restart)
                require_config || exit 1
                secure_service_config || exit 1
                systemctl "$1" "$GOST_SERVICE" ;;
        esac
        ;;
    validate)
        validate_configuration
        ;;
    diagnose)
        diagnose_gost
        ;;
    version)
        show_gost_version
        ;;
    update)
        update_gost
        ;;
    help|-h|--help)
        print_usage
        ;;
    *)
        print_usage >&2
        exit 2
        ;;
esac
