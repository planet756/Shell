#!/usr/bin/env bash

# DebianKit GOST manager. DebianKit installs this command once. After that,
# service administration is performed here instead of through debiankit.sh.

readonly GOST_CONFIG_FILE="${GOST_CONFIG_FILE:-/etc/gost/gost.yml}"
readonly GOST_SERVICE="gost"
readonly GOST_LOCK_FILE="${GOST_LOCK_FILE:-/run/debiankit-gost.lock}"
readonly GOST_SYSTEMD_DIR="${GOST_SYSTEMD_DIR:-/etc/systemd/system}"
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
    [[ -f "$GOST_CONFIG_FILE" && ! -L "$GOST_CONFIG_FILE" && ! -L "${GOST_CONFIG_FILE%/*}" ]] || {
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
    /usr/bin/python3 -I -c 'import yaml' 2>/dev/null || {
        printf 'ERROR: python3-yaml is required. Run DebianKit option 09.\n' >&2
        return 1
    }
}

secure_service_config() {
    local directory="$GOST_SYSTEMD_DIR/gost.service.d" dropin temporary
    dropin="$directory/50-debiankit.conf"
    require_config || return 1
    [[ ! -L "$directory" && ! -L "$dropin" && ( ! -e "$dropin" || -f "$dropin" ) ]] || {
        printf 'ERROR: unsafe GOST service override path.\n' >&2
        return 1
    }
    [[ -d "$directory" ]] || install -d -m 0755 "$directory" || return 1
    # systemd reads the root-only file and gives its DynamicUser a private copy.
    temporary=$(mktemp "$directory/.credentials.XXXXXX") || return 1
    if ! cat > "$temporary" <<'UNIT'
[Service]
ConfigurationDirectory=
LoadCredential=gost.yml:/etc/gost/gost.yml
ExecStart=
ExecStart=/usr/bin/gost -C ${CREDENTIALS_DIRECTORY}/gost.yml
UNIT
    then
        rm -f -- "$temporary"
        return 1
    fi
    if cmp -s -- "$temporary" "$dropin"; then
        rm -f -- "$temporary" || return 1
    else
        if ! chmod 0644 "$temporary" || ! mv -fT -- "$temporary" "$dropin"; then
            rm -f -- "$temporary"
            return 1
        fi
    fi
    # Also retry a reload that previously failed after the drop-in was published.
    systemctl daemon-reload || return 1
    if [[ "$GOST_CONFIG_FILE" == /etc/gost/gost.yml ]]; then
        # Older package units may have managed this directory as a dynamic UID.
        chown root:root /etc/gost || return 1
        chmod 0700 /etc/gost || return 1
    fi
    chmod 0600 "$GOST_CONFIG_FILE" || return 1
    chown root:root "$GOST_CONFIG_FILE" || return 1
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

# Preserve the original YAML outside the edited item. Never print raw parser
# exceptions: they include the offending line, which can contain credentials.
gost_config() {
    /usr/bin/python3 -I - "$GOST_CONFIG_FILE" "$@" <<'PY'
import re
import sys
from pathlib import Path
import yaml

source, action, *args = sys.argv[1:]
def fail(message):
    raise SystemExit("ERROR: " + message)

class Loader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        if len(result) != len(node.value):
            fail("duplicate or merged YAML keys are unsupported")
        return result

def read(text):
    data = yaml.load(text, Loader=Loader)
    if not isinstance(data, dict) or "services" not in data:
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
        addr = re.fullmatch(r"(?:[^:\s]+|\[[^\]]+\])?:(\d{1,5})", str(item.get("addr","")))
        if not addr or not 1 <= int(addr[1]) <= 65535 or int(addr[1]) in ports:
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
    target, name, port, user, secret_file, udp = args
    if any(isinstance(tok,(yaml.tokens.AnchorToken,yaml.tokens.AliasToken)) for tok in yaml.scan(text)):
        fail("cannot safely edit YAML anchors or aliases")
    doc = yaml.compose(text, Loader=yaml.SafeLoader)
    key, seq = next((k,v) for k,v in doc.value if k.value == "services")
    lines = text.splitlines(keepends=True)
    services = data["services"]
    start = key.start_mark.line
    if doc.flow_style or not re.fullmatch(r"services:\s*(?:\[\s*\]\s*)?(?:#.*)?", lines[start].rstrip("\r\n")):
        fail("unsupported services layout. No changes made.")
    if services and (seq.flow_style or any(not isinstance(node,yaml.MappingNode) for node in seq.value)):
        fail("unsupported service layout. No changes made.")
    indent = seq.start_mark.column if services else 0
    starts = [node.start_mark.line for node in seq.value] if services else []
    if any(not lines[i].startswith(" "*indent+"- ") for i in starts):
        fail("unsupported service indentation. No changes made.")
    end = seq.end_mark.line if services else start+1
    if services and seq.end_mark.index == len(text):
        end = len(lines)
    while end > start+1 and (not lines[end-1].strip() or lines[end-1].lstrip().startswith("#")):
        end -= 1
    if action == "remove":
        matches = [i for i,item in enumerate(services) if isinstance(item,dict) and str(item.get("name",""))==name]
        if not matches:
            fail("service was not found")
        if len(matches) != 1:
            fail("duplicate service name")
        idx = matches[0]
        removed = services.pop(idx)
        if (removed.get("handler") or {}).get("type") != "socks5":
            fail("cannot remove an unmanaged service")
        if idx+1 < len(starts):
            end = starts[idx+1]
        while end > starts[idx] and (not lines[end-1].strip() or lines[end-1].lstrip().startswith("#")):
            end -= 1
        del lines[starts[idx]:end]
    else:
        password = Path(secret_file).read_text(encoding="utf-8")
        handler = {"type":"socks5","auth":{"username":user,"password":password}}
        if udp == "yes":
            handler["metadata"] = {"udp": True,"udpBufferSize":4096}
        item = {"name": name,"addr": ":"+port,"handler":handler,"listener":{"type":"tcp"}}
        if not services:
            lines[start] = re.sub(r"^services:[ \t]*\[\s*\]", "services:", lines[start])
        item_text = yaml.safe_dump([item],sort_keys=False,allow_unicode=True)
        if not lines[end-1].endswith("\n"):
            lines[end-1] += "\n"
        lines.insert(end, "".join(" "*indent+line for line in item_text.splitlines(keepends=True)))
        services.append(item)
    result = "".join(lines)
    if read(result) != data:
        fail("could not preserve existing configuration. No changes made.")
    rows = inspect(services)
    Path(target).write_text(result,encoding="utf-8")
    return rows

try:
    text = Path(source).read_text(encoding="utf-8")
    data = read(text)
    if action in ("add","remove"):
        rows = edit(text,data)
    else:
        rows = inspect(data["services"])
    if action == "list":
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
        print(" ".join(row[1] for row in rows))
except (OSError, ValueError, TypeError, AttributeError, StopIteration, RecursionError, yaml.YAMLError):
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
    output=$(gost -V 2>/dev/null) || return 1
    [[ "$output" =~ ^gost[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

# An empty result means there is no package to roll back. Never treat a
# half-configured package or a database error as a fresh installation.
gost_package_version() {
    local record status version architecture
    record=$(dpkg-query -W -f='${db:Status-Status} ${Version} ${Architecture}' gost 2>/dev/null) || {
        [[ $? == 1 ]] && return 0
        return 1
    }
    read -r status version architecture <<< "$record"
    case "$status" in
        not-installed|config-files) return 0 ;;
        installed)
            [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$architecture" == "$1" ]] || return 1
            printf '%s\n' "$version" ;;
        *) return 1 ;;
    esac
}

download_gost_package() {
    local directory=$1 version=$2 architecture=$3 asset base package expected actual
    asset="gost_${version}_linux_${architecture}.deb"
    base="https://github.com/go-gost/gost/releases/download/v$version"
    package="$directory/$version.deb"
    local -a fetch=(curl -4 -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 2)
    if ! "${fetch[@]}" "$base/checksums.txt" -o "$directory/checksums.txt" ||
       ! "${fetch[@]}" "$base/$asset" -o "$package"; then
        printf 'ERROR: cannot download the official GOST %s package and checksums.\n' "$version" >&2
        return 1
    fi
    expected=$(awk -v name="$asset" '$2 == name || $2 == "*"name {print $1}' "$directory/checksums.txt") || return 1
    actual=$(sha256sum "$package") || return 1
    if [[ ! "$expected" =~ ^[a-fA-F0-9]{64}$ || "${actual%% *}" != "${expected,,}" ]]; then
        printf 'ERROR: GOST %s package checksum verification failed.\n' "$version" >&2
        return 1
    fi
    if [[ "$(dpkg-deb -f "$package" Package 2>/dev/null)" != gost ||
          "$(dpkg-deb -f "$package" Architecture 2>/dev/null)" != "$architecture" ||
          "$(dpkg-deb -f "$package" Version 2>/dev/null)" != "$version" ]]; then
        printf 'ERROR: GOST %s package metadata is unexpected.\n' "$version" >&2
        return 1
    fi
}

gost_package_matches() {
    [[ "$(gost_package_version "$2")" == "$1" && "$(gost_binary_version)" == "$1" ]]
}

configure_gost_deb() {
    dpkg --configure gost >/dev/null 2>&1 && gost_package_matches "$1" "$2"
}

update_gost() (
    local version installed_version temp_dir ports command_name
    require_root || return 1
    require_tools || return 1
    for command_name in curl sha256sum dpkg-deb dpkg dpkg-query sed awk install; do
        command -v "$command_name" >/dev/null 2>&1 || {
            printf 'ERROR: required command is missing: %s\n' "$command_name" >&2
            return 1
        }
    done
    acquire_manager_lock || return 1
    temp_dir=$(mktemp -d) || return 1
    trap 'rm -rf -- "$temp_dir"' EXIT
    curl -4 -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 2 \
        https://api.github.com/repos/go-gost/gost/releases/latest -o "$temp_dir/release.json" || {
        printf 'ERROR: failed to resolve the latest GOST release.\n' >&2; return 1;
    }
    version=$(sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"(v[0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' "$temp_dir/release.json" | head -n1)
    [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'ERROR: invalid GOST release tag.\n' >&2; return 1; }
    installed_version=$(gost_binary_version) || installed_version=''
    if [[ -n "$installed_version" ]] && dpkg --compare-versions "$installed_version" ge "${version#v}"; then
        printf 'GOST is already up to date (%s).\n' "$installed_version"
        return 0
    fi
    ensure_gost_config || return 1
    ports=$(gost_config ports) || return 1
    apply_gost_change package "${version#v}" "$ports" "$ports" || return 1
    printf 'GOST updated to %s.\n' "$version"
)

list_services() {
    require_root && require_config && require_tools && gost_config list
}

# A simple systemd unit can be active before its listeners are bound.
gost_wait_ready() {
    local ports=$1 attempt pid previous='' listeners stable=0
    for ((attempt=0; attempt<12; attempt++)); do
        if systemctl is-active --quiet "$GOST_SERVICE" &&
           pid=$(systemctl show --property=MainPID --value "$GOST_SERVICE") &&
           [[ "$pid" =~ ^[1-9][0-9]*$ ]] &&
           listeners=$(ss -H -ltnp) &&
           awk -v pid="$pid" -v ports="$ports" '
               BEGIN { n=split(ports, wanted, " ") }
               index($0, "pid=" pid ",") { sub(/^.*:/, "", $4); seen[$4]=1 }
               END { for (i=1; i<=n; i++) if (!(wanted[i] in seen)) exit 1 }
           ' <<< "$listeners"; then
            if [[ "$pid" == "$previous" ]]; then
                stable=$((stable+1))
                (( stable < 2 )) || return 0
            else
                stable=0
            fi
            previous=$pid
        else
            previous=''
        fi
        sleep 0.5
    done
    printf 'ERROR: GOST did not keep all configured TCP ports open.\n' >&2
    return 1
}

gost_stop() {
    local state
    systemctl stop "$GOST_SERVICE" &&
        state=$(systemctl show --property=ActiveState --value "$GOST_SERVICE") &&
        [[ "$state" == inactive ]]
}

gost_set_enabled() {
    if [[ "$1" == yes ]]; then
        systemctl enable "$GOST_SERVICE" >/dev/null && systemctl is-enabled --quiet "$GOST_SERVICE"
    else
        local state
        systemctl disable "$GOST_SERVICE" >/dev/null || return 1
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

gost_restart() {
    local ports=$1
    if [[ -z "$ports" ]]; then
        gost_stop && gost_set_enabled no
    else
        gost_start_checked "$ports" && gost_set_enabled yes
    fi
}

ensure_gost_config() {
    local directory="${GOST_CONFIG_FILE%/*}"
    [[ "$GOST_CONFIG_FILE" == /* && ! -L "$directory" && ! -L "$GOST_CONFIG_FILE" ]] || {
        printf 'ERROR: unsafe GOST configuration path.\n' >&2
        return 1
    }
    if [[ ! -e "$GOST_CONFIG_FILE" ]]; then
        [[ -d "$directory" ]] || install -d -m 0755 "$directory" || return 1
        (umask 077; set -C; printf 'services:\n' > "$GOST_CONFIG_FILE") || return 1
    fi
    require_config
}

# Both entry points use one transaction. Keep the verified old package outside
# the caller's temporary directory so a failed recovery can be retried offline.
apply_gost_change() (
    local operation=$1 target=$2 ports=$3 old_ports=$4 resume=${5:-no}
    local old_active=no old_enabled=no changed=no committed=no backup
    local packages='' previous='' architecture=''
    umask 077
    secure_service_config || return 1
    backup=$(mktemp "${GOST_CONFIG_FILE%/*}/.gost.yml.backup.XXXXXX") || return 1
    # shellcheck disable=SC2329
    finish_gost_change() {
        local status=$? restored=yes
        trap - EXIT INT TERM HUP
        if [[ "$changed" == yes && "$committed" == no ]]; then
            if [[ -n "$previous" ]]; then
                if dpkg --unpack "$packages/$previous.deb" >/dev/null 2>&1 &&
                   configure_gost_deb "$previous" "$architecture"; then
                    printf 'Restored GOST package %s.\n' "$previous" >&2
                else
                    printf 'ERROR: could not restore GOST package %s.\n' "$previous" >&2
                    restored=no
                fi
            fi
            if ! cmp -s -- "$backup" "$GOST_CONFIG_FILE"; then
                if mv -fT -- "$backup" "$GOST_CONFIG_FILE"; then
                    printf 'The previous configuration was restored.\n' >&2
                else
                    printf 'ERROR: configuration recovery failed. Backup retained at %s\n' "$backup" >&2
                    backup=''
                    restored=no
                fi
            else
                printf 'The configuration is unchanged.\n' >&2
            fi
            if [[ "$operation" == package ]]; then secure_service_config || restored=no; fi
            if [[ "$restored" != yes ]]; then
                # Never start the unverified package or a damaged configuration.
                gost_stop || :
            elif [[ "$old_active" == yes ]]; then
                if [[ -n "$old_ports" ]]; then
                    gost_start_checked "$old_ports" || restored=no
                else
                    systemctl start "$GOST_SERVICE" || restored=no
                fi
            else
                gost_stop || restored=no
            fi
            if [[ "$restored" != yes && -n "$previous" ]]; then
                # A broken installation must not be launched at the next boot.
                gost_set_enabled no || :
            else
                gost_set_enabled "$old_enabled" || restored=no
            fi
            if [[ "$restored" != yes ]]; then
                printf 'ERROR: could not restore the previous service state. Check gost.service.\n' >&2
                if [[ -n "$previous" ]]; then
                    printf 'Recovery package retained at %s/%s.deb\n' "$packages" "$previous" >&2
                    packages=''
                    if [[ -f "$backup" ]]; then
                        printf 'Configuration backup retained at %s\n' "$backup" >&2
                        backup=''
                    fi
                fi
            fi
        fi
        if [[ -n "$packages" ]]; then rm -rf -- "$packages"; fi
        if [[ -n "$backup" ]]; then rm -f -- "$backup"; fi
        return "$status"
    }
    trap finish_gost_change EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if [[ "$operation" == package ]]; then
        architecture=$(dpkg --print-architecture) || return 1
        case "$architecture" in
            amd64|arm64) ;;
            *) printf 'ERROR: GOST Debian packages support amd64 and arm64.\n' >&2; return 1 ;;
        esac
        previous=$(gost_package_version "$architecture") || {
            printf 'ERROR: cannot determine a recoverable GOST package version. Check dpkg first.\n' >&2
            return 1
        }
        if [[ -z "$previous" && ( -e /usr/bin/gost || -n "$(gost_binary_version)" ) ]]; then
            printf 'ERROR: the current GOST binary is not managed by dpkg. Cannot guarantee rollback.\n' >&2
            return 1
        fi
        packages=$(mktemp -d "${GOST_CONFIG_FILE%/*}/.gost.recovery.XXXXXX") || return 1
        download_gost_package "$packages" "$target" "$architecture" || return 1
        if [[ -n "$previous" && "$previous" != "$target" ]]; then
            printf 'Preparing rollback package for GOST %s...\n' "$previous"
            download_gost_package "$packages" "$previous" "$architecture" || {
                printf 'ERROR: rollback package unavailable. GOST was not replaced.\n' >&2
                return 1
            }
        fi
        local current
        if ! current=$(gost_package_version "$architecture") || [[ "$current" != "$previous" ]]; then
            printf 'ERROR: GOST package state changed during download. Try again.\n' >&2
            return 1
        fi
    fi
    systemctl is-active --quiet "$GOST_SERVICE" && old_active=yes
    systemctl is-enabled --quiet "$GOST_SERVICE" 2>/dev/null && old_enabled=yes
    cp -- "$GOST_CONFIG_FILE" "$backup" || return 1
    changed=yes
    if [[ "$operation" == package ]]; then
        if ! dpkg --unpack "$packages/$target.deb" >/dev/null 2>&1; then
            # dpkg may have refused the operation before writing anything (e.g. a locked database).
            if [[ -n "$previous" ]] && gost_package_matches "$previous" "$architecture" &&
               cmp -s -- "$backup" "$GOST_CONFIG_FILE"; then
                changed=no
            fi
            printf 'ERROR: failed to unpack GOST %s. Check dpkg and available disk space.\n' "$target" >&2
            return 1
        fi
        if ! configure_gost_deb "$target" "$architecture"; then
            printf 'ERROR: failed to install or verify GOST %s.\n' "$target" >&2
            return 1
        fi
        if ! cmp -s -- "$backup" "$GOST_CONFIG_FILE"; then
            printf 'ERROR: package installation changed the GOST configuration.\n' >&2
            return 1
        fi
        secure_service_config || return 1
        if [[ -z "$ports" || "$old_active" == yes || "$resume" == yes ]]; then
            gost_restart "$ports" || return 1
        else
            gost_stop && gost_set_enabled "$old_enabled" || return 1
        fi
    elif [[ "$operation" == resume ]]; then
        gost_restart "$ports" || return 1
    elif [[ -z "$ports" ]]; then
        # Keep the original file until stopping and disabling both succeed.
        gost_restart '' || return 1
        mv -fT -- "$target" "$GOST_CONFIG_FILE" || return 1
    else
        mv -fT -- "$target" "$GOST_CONFIG_FILE" || return 1
        gost_restart "$ports" || return 1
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
    local directory secret_file server_address ports old_ports generated=no
    require_root || return 1
    require_tools || return 1
    acquire_manager_lock || return 1
    if [[ "$operation" != add || -e "$GOST_CONFIG_FILE" || -L "$GOST_CONFIG_FILE" ]]; then
        require_config || return 1
    fi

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

    ensure_gost_config || return 1
    old_ports=$(gost_config ports) || return 1
    umask 077
    directory=$(mktemp -d "${GOST_CONFIG_FILE%/*}/.gost.change.XXXXXX") || return 1
    trap 'rm -rf -- "$directory"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    secret_file=$directory/password
    printf '%s' "$password" > "$secret_file" || return 1
    ports=$(gost_config "$operation" "$directory/new" "$name" "$port" "$username" "$secret_file" "${udp_enabled:-no}") || return 1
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
    if command -v gost >/dev/null 2>&1; then
        printf 'GOST: '
        gost -V 2>/dev/null | head -n1 || true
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
                require_config || exit 1
                ports=$(gost_config ports) || exit 1
                secure_service_config || exit 1
                gost_restart "$ports" ;;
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
