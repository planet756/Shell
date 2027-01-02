#!/usr/bin/env bash
# DebianKit installs this standalone manager. No project checkout is needed at runtime.

readonly GOST_BIN=/usr/local/bin/gost
readonly GOST_MANAGER=/usr/local/sbin/gost.sh
readonly GOST_CONFIG_FILE=/etc/gost/gost.yml
readonly GOST_UNIT=/etc/systemd/system/gost.service
readonly GOST_SERVICE=gost.service
readonly GOST_LOCK_FILE=/run/debiankit-gost.lock
readonly GOST_ID=5775
GOST_LOCK_FD=''

print_usage() {
    local gost_version=''
    if [[ -x "$GOST_BIN" && ! -L "$GOST_BIN" ]]; then
        gost_version=$("$GOST_BIN" -V 2>/dev/null | head -n1 || true)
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
  update     Update GOST or repair a missing or unreadable binary.

Configuration:
  /etc/gost/gost.yml
  The service is managed by systemd as gost.service.
  The first comment in gost.yml stores the public address for node links.

Notes:
  Root required. UDP is off by default. Changes roll back if restart fails.
EOF
}

print_socks5_link() {
    local host="$1" link
    link=$(python3 -I - "$host" "$username" "$secret_file" "$port" <<'PY'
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
    python3 -I - "$1" <<'PY'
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
    local mode="$1" current address temporary
    local -n selected="$2"
    current=$(sed -n '1s/^# DebianKit server: //p' "$GOST_CONFIG_FILE") || return 1
    if [[ -n "$current" ]]; then current=$(normalize_server_address "$current") || current=''; fi
    if [[ "$mode" == add && -n "$current" ]]; then
        selected=$current
        return 0
    fi
    [[ -n "$current" ]] && printf 'Current server address: %s\n' "$current"
    read -r -p "Server address [${current:-auto-detect}]: " address || return 1
    address=${address:-$current}
    if [[ -z "$address" ]]; then
        if ! address=$(curl -q -4 -fsS --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null) ||
           [[ ! "$address" =~ ^[0-9.]+$ ]]; then
            printf 'ERROR: could not detect a public IPv4 address. Enter a domain or IP manually.\n' >&2
            return 1
        fi
    fi
    address=$(normalize_server_address "$address") || {
        printf 'ERROR: enter a domain or IP address without a scheme or port.\n' >&2
        return 1
    }
    # shellcheck disable=SC2034 # Return through the caller's nameref.
    selected=$address
    if [[ "$mode" == add ]]; then return 0; fi
    if [[ "$address" != "$current" ]]; then
        temporary=$(mktemp "${GOST_CONFIG_FILE%/*}/.server.XXXXXX") || return 1
        if ! { printf '# DebianKit server: %s\n' "$address" &&
               sed '1{/^# DebianKit server: /d;}' "$GOST_CONFIG_FILE"; } > "$temporary" ||
           ! mv -fT -- "$temporary" "$GOST_CONFIG_FILE"; then
            rm -f -- "$temporary"
            return 1
        fi
    fi
    printf 'Server address saved: %s\n' "$address"
}

require_root() {
    [[ "$(id -u)" -eq 0 ]] || {
        printf 'ERROR: root privileges are required.\n' >&2
        return 1
    }
}

require_config() {
    if [[ -L "$GOST_CONFIG_FILE" || -L "${GOST_CONFIG_FILE%/*}" || ! -f "$GOST_CONFIG_FILE" ||
          "$(stat -c '%u:%a' "${GOST_CONFIG_FILE%/*}" "$GOST_CONFIG_FILE")" != $'0:700\n0:600' ]]; then
        printf 'ERROR: expected a root-owned GOST directory (0700) and config (0600).\n' >&2
        return 1
    fi
}

require_tools() {
    local tool
    for tool in python3 systemctl ss flock setpriv; do
        command -v "$tool" >/dev/null || { printf 'ERROR: missing command: %s\n' "$tool" >&2; return 1; }
    done
}

# Allow resource overrides but verify the loaded identity and the configured program and input.
gost_installation() {
    local file fragment state info overrides
    local directory="${GOST_CONFIG_FILE%/*}"
    for file in "$GOST_BIN" "$GOST_MANAGER" "$GOST_UNIT" "$GOST_CONFIG_FILE"; do
        if [[ -L "$file" || -L "${file%/*}" || ( -e "$file" && ! -f "$file" ) ]]; then
            printf 'ERROR: unsafe GOST path: %s\n' "$file" >&2
            return 1
        fi
    done
    fragment=$(systemctl show -p FragmentPath --value "$GOST_SERVICE") || return 1
    overrides=$(systemctl show -p DropInPaths --value "$GOST_SERVICE") || return 1
    state=$(systemctl show -p LoadState --value "$GOST_SERVICE") || return 1
    if [[ "$state" == loaded && "$fragment" == "$GOST_UNIT" && -f "$GOST_UNIT" ]] &&
       grep -Fxq '# Managed by DebianKit (GOST binary)' "$GOST_UNIT"; then
        require_config || return 1
        info=$(systemctl show -p User,Group,NeedDaemonReload "$GOST_SERVICE") || return 1
        # systemctl show does not expose the path for StandardInput=file:.
        if ! grep -qx 'User=gost' <<< "$info" || ! grep -qx 'Group=gost' <<< "$info" ||
           ! grep -qx 'NeedDaemonReload=no' <<< "$info" ||
           ! (set -o pipefail; systemctl cat --no-pager "$GOST_SERVICE" | awk -v bin="$GOST_BIN" -v cfg="$GOST_CONFIG_FILE" '
                /^[[:space:]]*ExecStart[[:space:]]*=/ { cmd=$0 }
                /^[[:space:]]*StandardInput[[:space:]]*=/ { input=$0 }
                END {exit !(cmd=="ExecStart="bin" -C -" && input=="StandardInput=file:"cfg)}'); then
            printf 'ERROR: check the GOST unit, user and config path, then run systemctl daemon-reload.\n' >&2
            return 1
        fi
        [[ "$(id -u gost)" == "$GOST_ID" && "$(id -g gost)" == "$GOST_ID" &&
           "$(id -G gost)" == "$GOST_ID" ]] || {
            printf 'ERROR: check the dedicated gost account (UID/GID %s).\n' "$GOST_ID" >&2
            return 1
        }
        printf 'installed\n'
    elif [[ "$state" == not-found && -z "$overrides$fragment" && ! -e "$GOST_UNIT" &&
            ! -e "$GOST_BIN" && ! -e "$GOST_MANAGER" && ! -e "$GOST_CONFIG_FILE" ]] &&
         ! command -v gost >/dev/null 2>&1; then
        if [[ -d "$directory" ]] && ! find "$directory" -maxdepth 0 -empty -print | grep -q .; then
            printf 'ERROR: %s is not empty. No files were changed.\n' "$directory" >&2
            return 1
        fi
        printf 'new\n'
    else
        printf 'ERROR: existing or incomplete GOST installation detected. No files were changed.\n' >&2
        return 1
    fi
}

acquire_manager_lock() {
    [[ -n "$GOST_LOCK_FD" ]] && return 0
    [[ ! -L "$GOST_LOCK_FILE" && ( ! -e "$GOST_LOCK_FILE" || -f "$GOST_LOCK_FILE" ) ]] || return 1
    exec {GOST_LOCK_FD}>"$GOST_LOCK_FILE" || {
        printf 'ERROR: cannot create the GOST manager lock.\n' >&2
        return 1
    }
    flock -n "$GOST_LOCK_FD" || {
        printf 'ERROR: another GOST operation is already running.\n' >&2
        return 1
    }
}

# Let GOST parse its native YAML. Never send the parsed credentials or raw errors to the terminal.
gost_config() {
    /usr/bin/python3 -I - "$GOST_BIN" "$GOST_CONFIG_FILE" "$@" <<'PY'
import json
import re
import subprocess
import sys
from pathlib import Path

binary, source, action, *args = sys.argv[1:]
if action == "ports" and args:
    binary, = args
def fail(message):
    raise SystemExit("ERROR: " + message)

def read(text):
    result = subprocess.run(["setpriv", "--reuid=gost", "--regid=gost", "--clear-groups",
                             "--no-new-privs", "--", binary, "-C", "-", "-O", "json"],
                            input=text.encode(), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=10, check=True, cwd="/")
    data = json.loads(result.stdout)
    if not isinstance(data, dict) or "services" not in data or not re.search(r"^services:", text, re.M):
        fail("configuration has no top-level services section")
    if data["services"] is None:
        data["services"] = []
    if not isinstance(data["services"], list):
        fail("expected a YAML list of services")
    return data

def inspect(services):
    rows = []
    names, ports = set(), set()
    for item in services:
        if not isinstance(item, dict):
            fail("unsupported service format")
        name = str(item.get("name", ""))
        if not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", name) or name in names:
            fail("invalid or duplicate service name")
        names.add(name)
        addr = re.fullmatch(r"(?:0\.0\.0\.0|127\.0\.0\.1|\[::1?\])?:(\d{1,5})", str(item.get("addr","")))
        if not addr or not 1024 <= int(addr[1]) <= 65535 or int(addr[1]) in ports:
            fail("invalid or duplicate service port")
        port = int(addr[1])
        ports.add(port)
        handler = item.get("handler") or {}
        listener = item.get("listener") or {}
        if not isinstance(handler,dict) or handler.get("type") != "socks5" or not isinstance(listener,dict) or listener.get("type") != "tcp":
            fail("only SOCKS5 services with TCP listeners can be managed")
        auth = handler.get("auth") or {}
        if not isinstance(auth,dict) or not all(isinstance(auth.get(k),str) and auth[k] and auth[k].isprintable() for k in ("username","password")):
            fail("incomplete or invalid SOCKS5 authentication")
        metadata = handler.get("metadata") or {}
        if not isinstance(metadata,dict):
            fail("invalid handler metadata")
        udp = str(metadata.get("udp",False)).lower() == "true"
        rows.append((name,str(port),auth["username"],auth["password"],"yes" if udp else "no"))
    return rows

def edit(text, data):
    target, name, port, user, secret_file, udp, address = args
    services = data["services"]
    lines = text.splitlines(keepends=True)
    headers = [i for i,line in enumerate(lines) if line.startswith("services:")]
    if len(headers) != 1 or re.search(r"(?:^|\s)[&*][\w-]+", text):
        fail("unsupported services layout or YAML references")
    start = headers[0]
    if not re.fullmatch(r"services:[ \t]*(?:\[\s*\]\s*)?(?:#.*)?", lines[start].rstrip()):
        fail("unsupported services layout")
    # Only splice the requested item so existing comments and unrelated sections stay intact.
    starts, indent, end = [], None, start+1
    for i in range(start+1, len(lines)):
        line = lines[i]
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line.startswith((" ", "- ")):
            break
        if indent is None:
            indent = " " * (len(line)-len(line.lstrip(" ")))
        if line.startswith(indent+"- "):
            starts.append(i)
        end = i+1
    if len(starts) != len(services):
        fail("unsupported service layout")
    if action == "remove":
        index = next((n for n,svc in enumerate(services) if svc["name"] == name), None)
        if index is None:
            fail("service was not found")
        services.pop(index)
        if index+1 < len(starts):
            end = starts[index+1]
        while end > starts[index]+1 and (not lines[end-1].strip() or lines[end-1].lstrip().startswith("#")):
            end -= 1
        del lines[starts[index]:end]
    else:
        password = Path(secret_file).read_text(encoding="utf-8")
        if not services:
            lines[start] = re.sub(r"^services:[ \t]*\[\s*\]", "services:", lines[start])
        # Quoted JSON strings are valid YAML even for usernames like "true" or "001".
        block = [f"- name: {json.dumps(name)}",f'  addr: ":{port}"',"  handler:","    type: socks5",
                 "    auth:",f"      username: {json.dumps(user)}",f"      password: {json.dumps(password)}"]
        if udp == "yes":
            block += ["    metadata:", "      udp: true", "      udpBufferSize: 4096"]
        block += ["  listener:", "    type: tcp"]
        if not lines[end-1].endswith("\n"):
            lines[end-1] += "\n"
        lines.insert(end, "".join((indent or "")+line+"\n" for line in block))
        if not lines[0].startswith("# DebianKit server: "):
            lines.insert(0, f"# DebianKit server: {address}\n")
        else:
            lines[0] = f"# DebianKit server: {address}\n"
    result = "".join(lines)
    updated = read(result)
    rows = inspect(updated["services"])
    if action == "add":
        if not rows or rows[-1] != (name, port, user, password, udp):
            fail("new service did not match the requested settings")
        updated["services"].pop()
    if updated != data:
        fail("could not preserve existing configuration. No changes made.")
    Path(target).write_text(result,encoding="utf-8")
    return rows

def ports(rows):
    return " ".join(row[1] for row in rows)

try:
    text = Path(source).read_text(encoding="utf-8")
    data = read(text)
    rows = inspect(data["services"])
    if action in ("add","remove"):
        print(ports(rows), ports(edit(text, data)), sep=":")
    elif action == "list":
        if not rows:
            print("(no managed SOCKS5 services)")
        else:
            headers = ("NAME", "PORT", "USERNAME", "PASSWORD", "UDP")
            if not sys.stdout.isatty():
                rows = [(name,port,user,"[hidden]",udp) for name,port,user,_,udp in rows]
            widths = [max(map(len,column)) for column in zip(headers,*rows)]
            for row in [headers,tuple("-"*w for w in widths),*rows]:
                print("  ".join(field.ljust(w) for field,w in zip(row,widths)))
    elif action == "validate":
        print(f"Configuration is valid ({len(rows)} service(s)).")
    else:
        print(ports(rows))
except (OSError, ValueError, TypeError, AttributeError, KeyError, subprocess.SubprocessError):
    fail("cannot safely parse or write GOST YAML. No changes made.")
PY
}

validate_configuration() {
    require_root && require_config && require_tools && gost_config validate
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

gost_binary_version() {
    local output
    output=$(timeout 10 "${1:-$GOST_BIN}" -V 2>/dev/null) || return 1
    if [[ -n "${2:-}" && "$output" != *"linux/$2)"* ]]; then return 1; fi
    [[ "$output" =~ ^gost[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

gost_fetch() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 150 --retry 2 "$1" -o "$2"
}

gost_latest() {
    local directory=$1
    gost_fetch https://api.github.com/repos/go-gost/gost/releases/latest "$directory/release.json" || return 1
    python3 -I - "$directory/release.json" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1]) as f:
        release = json.load(f)
    tag = release["tag_name"]
    if release.get("draft") or release.get("prerelease") or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError
    print(tag[1:])
except (KeyError, TypeError, ValueError, OSError):
    sys.exit("ERROR: invalid GOST release metadata.")
PY
}

download_gost_binary() {
    local directory=$1 version=$2 architecture asset base expected actual
    case "$(uname -m)" in
        x86_64) architecture=amd64 ;;
        aarch64|arm64) architecture=arm64 ;;
        *) printf 'ERROR: unsupported GOST architecture.\n' >&2; return 1 ;;
    esac
    asset="gost_${version}_linux_${architecture}.tar.gz"
    base="https://github.com/go-gost/gost/releases/download/v$version"
    gost_fetch "$base/checksums.txt" "$directory/checksums.txt" &&
        gost_fetch "$base/$asset" "$directory/archive" || return 1
    expected=$(awk -v name="$asset" '$2==name || $2=="*"name {print $1}' "$directory/checksums.txt") || return 1
    actual=$(sha256sum "$directory/archive") || return 1
    if [[ ! "$expected" =~ ^[a-fA-F0-9]{64}$ || "${actual%% *}" != "${expected,,}" ]]; then
        printf 'ERROR: GOST %s SHA-256 verification failed.\n' "$version" >&2
        return 1
    fi
    # Extract only the executable, never archive paths, permissions or owners.
    tar -xOzf "$directory/archive" -- gost > "$directory/gost" &&
        chmod 0755 "$directory/gost" &&
        [[ "$(gost_binary_version "$directory/gost" "$architecture")" == "$version" ]] || {
            printf 'ERROR: GOST archive or binary version is invalid.\n' >&2
            return 1
        }
}

# Preflight the candidate as gost before replacing any executable or restarting a service.
replace_gost_binary() {
    local directory=$1 version=$2 installed=$3 resume=${4:-no} ports previous
    download_gost_binary "$directory" "$version" || return 1
    # Only allow traversal: the unprivileged parser needs to execute the staged binary.
    chmod 0711 "$directory" || return 1
    ports=$(gost_config ports "$directory/gost") || return 1
    if [[ -n "$installed" ]] && previous=$(gost_config ports 2>/dev/null) && [[ "$previous" != "$ports" ]]; then
        printf 'ERROR: the new binary reports different SOCKS5 ports.\n' >&2
        return 1
    fi
    apply_gost_change binary "$directory/gost" "$ports" "$ports" "$resume"
}

update_gost() (
    local version installed_version temp_dir
    require_root && require_tools && acquire_manager_lock || return 1
    [[ "$(gost_installation)" == installed ]] || return 1
    umask 077
    temp_dir=$(mktemp -d "${GOST_BIN%/*}/.gost.update.XXXXXX") || return 1
    trap 'rm -rf -- "$temp_dir"' EXIT
    version=$(gost_latest "$temp_dir") || return 1
    installed_version=$(gost_binary_version) || installed_version=''
    if [[ -n "$installed_version" &&
          "$(printf '%s\n' "$version" "$installed_version" | sort -V | tail -n1)" == "$installed_version" ]]; then
        printf 'GOST is already up to date (%s).\n' "$installed_version"
        return 0
    fi
    replace_gost_binary "$temp_dir" "$version" "$installed_version" || return 1
    printf 'GOST updated to v%s.\n' "$version"
)

list_services() {
    require_root && require_config && require_tools && gost_config list
}

# Check the SOCKS5 method selection locally. Do not send credentials to a listener.
gost_wait_ready() {
    python3 -I - "$GOST_SERVICE" "$1" <<'PY'
import socket, subprocess, sys, time

unit, ports = sys.argv[1:]
def probe(port, deadline):
    for host in ("127.0.0.1", "::1"):
        try:
            with socket.create_connection((host, int(port)), timeout=0.4) as sock:
                sock.sendall(b"\x05\x02\x00\x02")
                return sock.recv(1) == b"\x05" and sock.recv(1) == b"\x02"
        except OSError:
            if time.monotonic() >= deadline:
                break
    return False

deadline = time.monotonic() + 7
last = None
reason = "service inactive"
while time.monotonic() < deadline:
    status = subprocess.run(["systemctl", "show", "-p", "ActiveState", "-p", "MainPID", unit],
                            text=True, stdout=subprocess.PIPE)
    state = dict(line.split("=",1) for line in status.stdout.splitlines() if "=" in line)
    pid = state.get("MainPID")
    if status.returncode == 0 and state.get("ActiveState") == "active" and pid and pid != "0":
        failed = next((port for port in ports.split() if not probe(port,deadline)), None)
        if not failed:
            if last == pid and subprocess.call(["systemctl","is-active","--quiet",unit]) == 0:
                sys.exit(0)
            last = pid
            reason = "service did not remain active"
            time.sleep(0.5)
            continue
        reason = "no SOCKS5 username/password negotiation on port " + failed
    last = None
    time.sleep(0.25)
sys.exit("ERROR: GOST verification failed: " + reason + ".")
PY
}

gost_stop() {
    local state
    systemctl stop "$GOST_SERVICE" &&
        state=$(systemctl show -p ActiveState --value "$GOST_SERVICE") &&
        [[ "$state" == inactive ]]
}

gost_set_enabled() {
    if [[ "$1" == yes ]]; then
        systemctl --quiet enable "$GOST_SERVICE" && systemctl is-enabled --quiet "$GOST_SERVICE"
    else
        local state
        systemctl --quiet disable "$GOST_SERVICE" || return 1
        state=$(systemctl is-enabled "$GOST_SERVICE" 2>/dev/null) || :
        [[ "$state" == disabled ]]
    fi
}

gost_start_checked() {
    # A previous crash loop can leave the unit rate-limited after a repair.
    if systemctl is-failed --quiet "$GOST_SERVICE"; then
        systemctl reset-failed "$GOST_SERVICE" || return 1
    fi
    systemctl restart "$GOST_SERVICE" && gost_wait_ready "$1"
}

# A new node list starts disabled until the first add. Other changes keep the
# running and boot states independent unless the operator explicitly resumes.
apply_gost_change() (
    local operation=$1 target=$2 ports=$3 old_ports=$4 resume=${5:-no}
    local active enabled destination='' backup='' committed=no
    local publishing=no service_touched=no boot_touched=no reply
    active=$(systemctl show -p ActiveState --value "$GOST_SERVICE") || return 1
    case "$active" in
        active|inactive|failed) ;;
        *) printf 'ERROR: GOST service state is changing. Retry later.\n' >&2; return 1 ;;
    esac
    enabled=$(systemctl is-enabled "$GOST_SERVICE") || :
    case "$enabled" in
        enabled|disabled) ;;
        *) printf 'ERROR: unexpected GOST startup state.\n' >&2; return 1 ;;
    esac
    case "$operation" in
        binary) destination=$GOST_BIN ;;
        add|remove) destination=$GOST_CONFIG_FILE ;;
        resume) ;;
        *) return 1 ;;
    esac

    if [[ "$resume" == ask && "$active" != active && -n "$ports" ]]; then
        read -r -p 'Existing SOCKS5 nodes are stopped. Start GOST and enable it at boot? [y/N]: ' reply || reply=''
        case "${reply,,}" in y|yes) resume=yes ;; *) resume=no ;; esac
    fi
    [[ "$operation" != resume || "$resume" == yes ]] || return 0

    # shellcheck disable=SC2329
    finish_gost_change() {
        local status=$? restored=yes
        trap - EXIT INT TERM HUP
        if [[ "$committed" == no ]]; then
            if [[ "$publishing" == yes ]]; then
                if [[ -z "$backup" ]]; then
                    rm -f -- "$destination" || restored=no
                elif [[ ! "$backup" -ef "$destination" ]] && ! mv -fT -- "$backup" "$destination"; then
                    printf 'ERROR: restore failed. Original retained at %s\n' "$backup" >&2
                    gost_stop || :
                    gost_set_enabled no || :
                    return 1
                fi
            fi
            if [[ "$service_touched" == yes ]]; then
                if [[ "$active" == active ]]; then
                    gost_start_checked "$old_ports" || restored=no
                else
                    gost_stop || restored=no
                fi
            fi
            if [[ "$boot_touched" == yes ]]; then
                if [[ "$enabled" == enabled ]]; then gost_set_enabled yes || restored=no
                else gost_set_enabled no || restored=no; fi
            fi
            if [[ "$restored" != yes ]]; then
                printf 'ERROR: could not restore the previous service state. Check gost.service.\n' >&2
            elif [[ "$service_touched" == yes ]]; then
                printf 'Previous GOST files and service state restored.\n' >&2
            fi
        fi
        [[ -z "$backup" ]] || rm -f -- "$backup"
        return "$status"
    }
    trap finish_gost_change EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    if [[ -n "$destination" && -f "$destination" ]]; then
        backup=$(mktemp "${destination%/*}/.gost.backup.XXXXXX") || return 1
        ln -fT -- "$destination" "$backup" || return 1
    fi
    if [[ "$operation" == remove && -z "$ports" ]]; then
        if [[ "$active" != inactive ]]; then
            service_touched=yes
            gost_stop || return 1
        fi
        if [[ "$enabled" == enabled ]]; then
            boot_touched=yes
            gost_set_enabled no || return 1
        fi
    fi
    if [[ -n "$destination" ]]; then
        publishing=yes
        mv -fT -- "$target" "$destination" || return 1
    fi
    if [[ "$operation" == add && -z "$old_ports" ]]; then resume=yes; fi
    if [[ -n "$ports" && ( "$active" == active || "$resume" == yes ) ]]; then
        service_touched=yes
        gost_start_checked "$ports" || return 1
        if [[ "$resume" == yes && "$enabled" == disabled ]]; then
            boot_touched=yes
            gost_set_enabled yes || return 1
        fi
    fi
    committed=yes
)

validate_value() {
    local label="$1" value="$2" pattern="$3"
    [[ "$value" =~ $pattern ]] || {
        printf 'ERROR: invalid %s.\n' "$label" >&2
        return 1
    }
}

change_config() (
    local operation="$1" name="${2:-}" port='' username='' password=''
    local directory secret_file server_address ports old_ports port_change generated=no
    require_root || return 1
    require_tools || return 1
    acquire_manager_lock || return 1
    [[ "$(gost_installation)" == installed ]] || return 1

    if [[ "$operation" == add ]]; then
        configure_server_address add server_address || return 1
        read -r -p 'SOCKS5 service name [socks5-1080]: ' name || return 1
        name=${name:-socks5-1080}
        validate_value 'service name' "$name" '^[A-Za-z0-9_.-]{1,32}$' || return 1
        read -r -p 'SOCKS5 port [1080]: ' port || return 1
        port=${port:-1080}
        validate_value 'port' "$port" '^[0-9]{1,5}$' || return 1
        port=$((10#$port))
        (( port >= 1024 && port <= 65535 )) || { printf 'ERROR: port must be between 1024 and 65535.\n' >&2; return 1; }
        read -r -p 'SOCKS5 username [Enter = generate]: ' username || return 1
        if [[ -z "$username" ]]; then
            username=$(python3 -I -c 'import secrets; print("proxy_"+secrets.token_hex(5))') || return 1
            if [[ -t 1 ]]; then printf 'Generated username: %s\n' "$username"; fi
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
            password=$(python3 -I -c 'import secrets; print(secrets.token_urlsafe(15))') || return 1
            generated=yes
        fi
        validate_value 'password' "$password" '^[A-Za-z0-9_.@%+-]{8,128}$' || return 1
        if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:|\])$port$"; then
            printf 'ERROR: port %s is already in use.\n' "$port" >&2
            return 1
        fi
    else
        validate_value 'service name' "$name" '^[A-Za-z0-9_.-]{1,32}$' || return 1
    fi

    umask 077
    directory=$(mktemp -d "${GOST_CONFIG_FILE%/*}/.gost.change.XXXXXX") || return 1
    trap 'rm -rf -- "$directory"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    secret_file=$directory/password
    printf '%s' "$password" > "$secret_file" || return 1
    port_change=$(gost_config "$operation" "$directory/new" "$name" "$port" "$username" "$secret_file" "${udp_enabled:-no}" "${server_address:-}") || return 1
    IFS=: read -r old_ports ports <<< "$port_change"
    apply_gost_change "$operation" "$directory/new" "$ports" "$old_ports" || return 1
    if [[ -z "$ports" ]]; then
        printf 'Last SOCKS5 service removed. GOST stopped and disabled.\n'
    else
        printf 'GOST configuration updated successfully.\n'
        if [[ "$operation" == add && -t 1 ]]; then
            if [[ "$generated" == yes ]]; then printf 'Generated password: %s\n' "$password"; fi
            print_socks5_link "$server_address"
        fi
    fi
)

show_gost_version() {
    require_root || return 1
    if [[ -x "$GOST_BIN" && ! -L "$GOST_BIN" ]]; then
        "$GOST_BIN" -V
    else
        printf 'GOST: not installed\n'
    fi
}

# DebianKit sources this file in its installation subshell to use the same
# permissions, service checks and rollback as the installed manager.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi
set -u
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
        [[ "$(gost_installation)" == installed ]] || exit 1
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
                require_tools || exit 1
                acquire_manager_lock || exit 1
                [[ "$(gost_installation)" == installed ]] || exit 1
                ports=$(gost_config ports) || exit 1
                if [[ -n "$ports" ]]; then gost_start_checked "$ports"
                else gost_stop; fi ;;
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
