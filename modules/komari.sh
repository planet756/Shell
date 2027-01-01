#!/usr/bin/env bash
# DebianKit handles installation and credentials. Komari parses the monitoring flags.
readonly KOMARI_ID=5774 KOMARI_ETC=/etc/komari KOMARI_DATA=/var/lib/komari
readonly KOMARI_UNITS=/etc/systemd/system

komari_identity() (
    set -o pipefail
    local user group uid gid
    user=$(getent passwd komari) || [[ $? == 2 ]] || return 1
    group=$(getent group komari) || [[ $? == 2 ]] || return 1
    uid=$(getent passwd "$KOMARI_ID") || [[ $? == 2 ]] || return 1
    gid=$(getent group "$KOMARI_ID") || [[ $? == 2 ]] || return 1
    [[ "$user" == "$uid" && "$group" == "$gid" ]] || return 1
    getent passwd | awk -F: -v id="$KOMARI_ID" '$1!="komari" && ($3==id || $4==id) {exit 1}' || return 1
    getent group | awk -F: -v id="$KOMARI_ID" '$1!="komari" && $3==id {exit 1}' || return 1
    [[ -z "$group" || "$group" =~ ^komari:[^:]*:$KOMARI_ID:(komari)?$ ]] || return 1
    if [[ -n "$user" ]]; then
        [[ -n "$group" && "$user" =~ ^komari:[^:]*:$KOMARI_ID:$KOMARI_ID:[^:]*:[^:]*:(/usr/sbin/nologin|/sbin/nologin|/bin/false)$ &&
           "$(id -G komari)" == "$KOMARI_ID" ]]
    elif [[ "$1" == create ]]; then
        [[ -n "$group" ]] || groupadd --gid "$KOMARI_ID" komari || return 1
        useradd --uid "$KOMARI_ID" --gid "$KOMARI_ID" --no-user-group --no-create-home \
            --home-dir "$KOMARI_DATA" --shell /usr/sbin/nologin komari &&
            [[ "$(id -u komari)" == "$KOMARI_ID" ]] && komari_identity check
    fi
)

komari_as_user() {
    runuser -u komari -- env -i PATH=/usr/bin:/bin LC_ALL=C HOME="$KOMARI_DATA" "$@"
}

komari_confirm() {
    local reply
    read -r -p "$1 [y/N]: " reply || return 1
    case "${reply,,}" in
        y|yes) printf -v "$2" yes ;;
        ''|n|no) printf -v "$2" no ;;
        *) log ERROR 'Expected yes or no.'; return 1 ;;
    esac
}

komari_config() {
    local line='' endpoint='' token=''
    if [[ "$edit" == yes ]]; then
        read -rs -p 'Paste arguments from -e onward (hidden, Enter for manual setup): ' line || return 1
        printf '\n' >&2
        if [[ -z "$line" || "$line" == http://* || "$line" == https://* ]]; then
            endpoint=$line
            [[ -n "$endpoint" ]] || read -r -p 'Server URL: ' endpoint || return 1
            read -rs -p 'Agent token: ' token || return 1
            printf '\n' >&2
            read -r -p 'Agent options (Enter for defaults): ' line || return 1
        fi
    fi
    printf '%s\0' "$line" "$endpoint" "$token" |
        python3 -I - "$KOMARI_ETC" "$work" "$edit" 3<&0 <<'PY'
import argparse, json, math, os, re, shlex, sys
from pathlib import Path
from urllib.parse import urlsplit

etc, work = map(Path,sys.argv[1:3])
defaults = dict(dir="/usr/local/lib/komari",service_name="komari-agent",version="latest",ghproxy="")
tag = r"(?:v?\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?|Snapshot-\d+)"
def validate(s):
    if s.keys()!=defaults.keys() or not all(isinstance(v,str) and v.isprintable() for v in s.values()):
        raise ValueError
    name = s['service_name'].removesuffix('.service')
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,246}',name) or '..' in name or name.endswith('.service'):
        sys.exit('ERROR: Invalid Komari service name.')
    s['service_name'] = name+'.service'
    if not re.fullmatch('latest|snapshot|'+tag,s['version']):
        sys.exit('ERROR: Invalid Komari release tag.')
    proxy = s['ghproxy'].rstrip('/')
    if proxy:
        u = urlsplit(proxy)
        if (not re.fullmatch(r'https?://[A-Za-z0-9.:\[\]-]+(?:/[A-Za-z0-9._~/-]+)?',proxy)
                or not u.hostname or u.port==0 or '..' in u.path.split('/')):
            sys.exit('ERROR: Invalid GitHub proxy URL.')
    s['ghproxy'] = proxy
    raw = s['dir'].rstrip('/')
    folder = Path(raw)
    if (folder.anchor!='/' or len(folder.parts)<3 or str(folder)!=raw or not re.fullmatch(r'[A-Za-z0-9 /_.+-]+',raw)
            or any(p=='..' or p.strip()!=p for p in folder.parts)
            or folder.parts[1] in ('dev','proc','sys','run','etc','root','home','boot')
            or folder.is_relative_to('/var/lib/komari')):
        sys.exit('ERROR: Use a dedicated absolute installation directory.')
    for part in [*reversed(folder.parents),folder]:
        if part.is_symlink():
            sys.exit('ERROR: Symlinks in installation paths are not allowed.')
        if part.exists():
            st = part.stat()
            if not part.is_dir() or st.st_uid!=os.geteuid() or st.st_mode & 0o022 or not st.st_mode & 1:
                sys.exit('ERROR: The installation path must be root-owned and accessible to komari.')
    s['dir'] = raw
    return s

class Options(argparse.ArgumentParser):
    def error(self, message):
        sys.exit('ERROR: Invalid Komari arguments.')

def parse():
    line, endpoint, token, _ = os.fdopen(3,'rb').read().decode().split('\0')
    args = shlex.split(line)
    if not endpoint and args and args[0] in ('wget','curl'):
        args = args[args.index('|')+1:]
        if args[:1]==['sudo']: args.pop(0)
        if args[:3]!=['bash','-s','--']: raise ValueError
        args = args[3:]
    if args and Path(args[0]).name=='komari-agent': args.pop(0)
    parser = Options(add_help=False,allow_abbrev=False,argument_default=argparse.SUPPRESS)
    for key in defaults:
        parser.add_argument('--install-'+key.replace('_','-'),dest=key)
    if not endpoint:
        parser.add_argument('-e','--endpoint',required=True)
        parser.add_argument('-t','--token',required=True)
    for opt in ('disable-web-ssh','disable-auto-update'):
        parser.add_argument('--'+opt,nargs='?',const='true',choices=['true','false','1','0'])
    options, extra = parser.parse_known_args(args)
    overrides = vars(options)
    conf = dict(endpoint=overrides.pop('endpoint',endpoint),token=overrides.pop('token',token))
    for key in ('disable_web_ssh','disable_auto_update'):
        if key in overrides: conf[key] = overrides.pop(key) in ('true','1')
    url = urlsplit(conf['endpoint'])
    if (url.scheme not in ('http','https') or not url.hostname or url.username is not None or url.port==0
            or re.search(r'[\s\\?#]',conf['endpoint']) or not re.fullmatch(r'[A-Za-z0-9._~-]+',conf['token'])):
        sys.exit('ERROR: Invalid panel URL or agent token.')
    if url.scheme=='http': print('WARNING: HTTP does not encrypt credentials.',file=sys.stderr)
    if any(a in ('--ignore-unsafe-cert','-u','--ignore-unsafe-cert=true','--ignore-unsafe-cert=1') for a in extra):
        print('WARNING: TLS certificate verification disabled.',file=sys.stderr)
    # Do not allow a second credential source or a command in place of agent options.
    for i,arg in enumerate(extra):
        key,sep,val = arg.partition('=')
        if (key in ('--','--config','--auto-discovery','--token','--endpoint') or key.startswith(('--install-','-t','-e'))
                or not arg.isprintable() or arg==conf['token'] or re.search(r'[$`|&<>]',arg)
                or (arg.startswith('-') and not re.fullmatch(r'--?[\w-]+',key))):
            raise ValueError
        if key in ('--month-rotate','--interval','-i','--prefer-ip-version','-r','--max-retries',
                   '-c','--reconnect-interval','--info-report-interval'):
            v = val if sep else extra[i+1]
            if key=='--prefer-ip-version' and v not in ('4','6'): raise ValueError
            if key=='--month-rotate' and not 0<=int(v)<=31: raise ValueError
            if key in ('--interval','-i') and not 0<float(v)<math.inf: raise ValueError
            if key in ('-c','--reconnect-interval','--info-report-interval') and int(v)<=0: raise ValueError
            if key in ('-r','--max-retries') and int(v)<0: raise ValueError
    if extra and not extra[0].startswith('-'): raise ValueError
    (work/'agent.json').write_text(json.dumps(conf)+'\n')
    (work/'agent.args').write_text(''.join(a+'\n' for a in extra))
    return overrides,conf

try:
    state = etc/'install.json'
    old = validate(json.loads(state.read_text())) if state.exists() else {}
    if sys.argv[3]=='yes':
        options,conf = parse()
    else:
        options,conf = {},json.loads((etc/'agent.json').read_text())
    settings = validate((old or defaults) | options)
    (work/'install.json').write_text(json.dumps(settings,indent=2)+'\n')
    for s in (old,settings):
        for k in ('dir','service_name','version','ghproxy'): print(s.get(k,''))
    for k in ('disable_auto_update','disable_web_ssh'):
        print('disabled' if conf.get(k) else 'enabled')
except (ValueError,TypeError,AttributeError,KeyError,IndexError,OSError):
    sys.exit('ERROR: Invalid Komari arguments or installation settings.')
PY
}

komari_fetch() {
    local arch url metadata version sha
    arch=$(dpkg --print-architecture) || return 1
    case "$arch" in
        amd64|arm64|loong64) ;;
        i386) arch=386 ;;
        armhf|armel) arch=arm ;;
        *) log ERROR 'Unsupported Komari architecture.'; return 1 ;;
    esac
    local asset=komari-agent-linux-$arch
    local api=https://api.github.com/repos/komari-monitor/komari-agent/releases
    local -a curl_opts=(-q -gfsSL --proto-redir '=https' --connect-timeout 15 --retry 2)
    case "$target" in
        latest) url=$api/latest ;;
        snapshot) url="$api?per_page=100" ;;
        *) url=$api/tags/$target ;;
    esac
    curl "${curl_opts[@]}" --proto '=https' --max-time 45 "$url" -o "$work/meta" || return 1
    metadata=$(python3 -I - "$work/meta" "$target" "$asset" <<'PY'
import json,re,sys
path,target,name=sys.argv[1:]
try:
    r=json.load(open(path))
    if target=='snapshot':
        r=max((x for x in r if not x['draft'] and re.fullmatch(r'Snapshot-\d+',x['tag_name'])),key=lambda x:x['tag_name'])
    tag=r['tag_name']
    if r['draft'] or (target=='latest' and (r['prerelease'] or not re.fullmatch(r'v?\d+\.\d+\.\d+',tag))):
        raise ValueError
    if target not in ('latest','snapshot') and tag!=target: raise ValueError
    digest,=[a['digest'] for a in r['assets'] if a['name']==name]
    if not re.fullmatch(r'sha256:[0-9a-f]{64}',digest): raise ValueError
    print(tag,digest[7:])
except (ValueError,KeyError,TypeError,OSError):
    sys.exit('ERROR: Invalid release metadata or missing SHA-256 digest.')
PY
    ) || return 1
    read -r version sha <<< "$metadata"
    if [[ "$replace" == no && "$actual" != "$sha" ]]; then
        [[ "$target" != "$old_target" ]] || { log ERROR 'Unverified binary. Reinstall Komari first.'; return 1; }
        komari_confirm "Install Komari $version?" replace || return 1
        [[ "$replace" == yes ]] || exit 0
    fi
    if [[ "$replace" == yes ]]; then
        log INFO "Installing Komari Agent $version..."
        url="https://github.com/komari-monitor/komari-agent/releases/download/$version/$asset"
        curl "${curl_opts[@]}" --proto '=https,http' --max-time 180 "${proxy:+$proxy/}$url" -o "$work/agent" || return 1
    fi
    printf '%s %s\n' "$version" "$sha" > "$work/release"
}

komari_service() {
    local home=$KOMARI_DATA caps='' writable='' bound
    # Keep the system account on nologin. Komari selects the terminal shell by HOME.
    [[ "$remote" == disabled ]] || home+=/terminal
    [[ "$updates" == disabled ]] || writable="ReadWritePaths=\"$base/bin\""
    bound=$(awk '$1=="CapBnd:" {print $2}' /proc/1/status 2>/dev/null) || bound=''
    if [[ "$bound" =~ ^[[:xdigit:]]{4,16}$ ]] && (( 16#$bound & 0x2000 )); then
        caps=CAP_NET_RAW
    else
        log WARN 'CAP_NET_RAW unavailable. ICMP monitoring will not work.'
    fi
    cat > "$work/unit" <<UNIT || return 1
# Managed by DebianKit (Komari Agent)
[Unit]
Description=Komari Agent
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
User=komari
Group=komari
Environment=HOME=$home
WorkingDirectory=$KOMARI_DATA
LoadCredential=agent.json:$KOMARI_ETC/agent.json
LoadCredential=agent.args:$KOMARI_ETC/agent.args
ExecStart="$base/start"
Restart=on-failure
RestartSec=5s
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=$caps
${caps:+AmbientCapabilities=$caps}
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ReadWritePaths=$KOMARI_DATA
$writable
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT
    # Never copy raw HTTP errors into the journal. They can contain credentials.
    cat > "$work/start" <<'START' || return 1
#!/bin/bash
set -eu
[[ $EUID == 5774 && $(id -G) == 5774 && ! -L "$HOME" ]] || exit 1
mkdir -p -- "$HOME"
mapfile -t args < "$CREDENTIALS_DIRECTORY/agent.args"
exec "${0%/*}/bin/komari-agent" --config "$CREDENTIALS_DIRECTORY/agent.json" "${args[@]}" > >(
    while IFS= read -r line; do
        case "$line" in
            *'status code: 401,'*|*'status code: 403,'*|*'401 Unauthorized'|*'403 Forbidden') echo 'Panel rejected authentication.' ;;
            *'WebSocket connected using v2 protocol'|*'WebSocket recovered from POST fallback') echo 'Panel connected.' ;;
            *'Basic info uploaded successfully') echo 'Panel accepted basic information.' ;;
            *'Entering v2 POST fallback mode') echo 'Using HTTP fallback.' ;;
            *'WebSocket disconnected'|*'WebSocket read error:'*|*'Failed to connect to WebSocket:'*|\
            *'Failed to POST v2 '*|*'Failed to send '*|*'Error uploading basic info:'*) echo 'Panel unreachable. Retrying.' ;;
            *'Successfully updated to version '*) echo 'Agent updated. Restarting.' ;;
        esac
    done
) 2>&1
START
    chmod 0644 "$work/unit" && chmod 0755 "$work/start"
}

komari_ready() {
    local pid invocation state last='' stable=0
    for _ in {1..60}; do
        sleep 1
        pid=$(systemctl show "$unit" -p MainPID --value) || return 1
        if [[ "$pid" == 0 && "$updates" == enabled && $(systemctl show "$unit" -p ExecMainStatus --value) == 42 ]]; then
            stable=0
            continue
        fi
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] && systemctl is-active --quiet "$unit" &&
            awk -v id="$KOMARI_ID" '/^Uid:/ {u=$2==id && $3==id} /^Gid:/ {g=$2==id && $3==id} END {exit !(u && g)}' "/proc/$pid/status" || return 1
        invocation=$(systemctl show "$unit" -p InvocationID --value) || return 1
        [[ "$invocation" =~ ^[a-f0-9]{32}$ ]] || return 1
        state=$(LC_ALL=C journalctl -q --no-pager --show-cursor -o cat -n 50 "_SYSTEMD_INVOCATION_ID=$invocation" |
            awk '/^-- cursor:/ {cursor=$3}
                 /^Panel rejected/ {denied=1}
                 /^Panel accepted/ {accepted=1}
                 /^Panel connected/ {s="ws"}
                 /^Panel unreachable/ {s=""}
                 /^Using HTTP fallback/ && accepted {s="http"}
                 END {print (denied ? "denied" : s ":" cursor)}') || return 1
        [[ "$state" != denied ]] || { log ERROR 'Panel rejected authentication.'; return 1; }
        [[ "$last" == "$invocation:$state" ]] || stable=0
        last="$invocation:$state"
        stable=$((stable+1))
        if [[ "$state" == ws:* && $stable -ge 3 ]]; then return 0; fi
        if [[ "$state" == http:* && $stable -ge 6 ]]; then log WARN 'Komari is using HTTP fallback.'; return 0; fi
    done
    log ERROR 'Panel connection could not be confirmed.'
    return 1
}

komari_target() {
    local dir=$1 name=$2 path fragment overrides entry file="$KOMARI_UNITS/$2"
    for path in "$file" "$dir/start" "$dir/release" "$dir/bin/komari-agent"; do
        [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || return 1
    done
    [[ ! -L "$dir/bin" && ( ! -e "$dir/bin" || -d "$dir/bin" ) ]] || return 1
    if [[ "$dir" != "$old_base" && -d "$dir" ]]; then
        entry=$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit) && [[ -z "$entry" ]] || return 1
    fi
    fragment=$(systemctl show "$name" -p FragmentPath --value) || return 1
    overrides=$(systemctl show "$name" -p DropInPaths --value) || return 1
    [[ -z "$overrides" && ! -d "$file.d" && ! -L "$file.d" ]] || return 1
    if [[ "$name" == "$old_unit" ]]; then
        [[ -f "$file" && ( -z "$fragment" || "$fragment" == "$file" ) ]] &&
            grep -Fqx '# Managed by DebianKit (Komari Agent)' "$file" &&
            grep -Fqx "ExecStart=\"$old_base/start\"" "$file"
    else
        [[ ! -e "$file" && -z "$fragment" ]] && ! systemctl is-active --quiet "$name"
    fi
}

komari_start() {
    systemctl reset-failed "$unit" 2>/dev/null || :
    systemctl daemon-reload && systemctl start "$unit" && komari_ready &&
        systemctl enable "$unit" >/dev/null && systemctl is-enabled --quiet "$unit" && return 0
    systemctl stop "$unit" || :
    systemctl disable "$unit" >/dev/null 2>&1 || :
    return 1
}

komari_rollback() {
    local failed=no
    if [[ -d "$stage/old" ]]; then
        [[ ! -d "$base/bin" ]] || mv -T "$base/bin" "$stage/failed" || return 1
        mv -T "$stage/old" "$base/bin" || return 1
    elif [[ ! -d "$stage/new" && -d "$base/bin" ]]; then
        mv -T "$base/bin" "$stage/failed" || return 1
    fi
    if [[ "$saved" == yes ]]; then
        komari_as_user rm -f "$traffic" || failed=yes
        if [[ -f "$work/traffic" ]]; then
            # shellcheck disable=SC2016 # Open the destination as komari.
            komari_as_user sh -c 'set -C; umask 077; cat > "$1"' sh "$traffic" < "$work/traffic" || failed=yes
        fi
    fi
    systemctl daemon-reload || failed=yes
    if [[ "$enabled" == yes ]]; then systemctl enable "$old_unit" >/dev/null || failed=yes; fi
    if [[ "$active" == yes ]]; then
        systemctl reset-failed "$old_unit" 2>/dev/null || :
        systemctl start "$old_unit" && systemctl is-active --quiet "$old_unit" || return 1
        log INFO 'Previous Komari service is running locally.'
    fi
    [[ "$failed" == no ]]
}

komari_install() (
    umask 077
    local work stage='' lock file replace=yes edit=yes reset=no proceed active=no enabled=no saved=no rollback=no
    local old_base old_unit old_target base unit target proxy updates remote actual='' version sha
    local traffic=$KOMARI_DATA/net_static.json state=$KOMARI_ETC/install.json config=$KOMARI_ETC/agent.json
    local -a settings changes missing=()
    if [[ $EUID != 0 ]]; then log ERROR 'Root privileges are required.'; return 1; fi
    systemctl show -p Version --value >/dev/null || return 1
    [[ ! -L /run/debiankit-komari.lock ]] && exec {lock}>> /run/debiankit-komari.lock || return 1
    flock -n "$lock" || { log ERROR 'Another Komari installation is running.'; return 1; }
    komari_identity check || { log ERROR "Check the dedicated komari account and UID/GID $KOMARI_ID."; return 1; }
    for file in "$KOMARI_ETC" "$KOMARI_DATA" "$KOMARI_UNITS"; do
        [[ ! -L "$file" && ( ! -e "$file" || -d "$file" ) ]] || return 1
    done
    for file in "$state" "$config" "$KOMARI_ETC/agent.args" "$traffic"; do
        [[ ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] || return 1
    done
    if [[ -f "$state" ]]; then
        [[ -f "$config" && -f "$KOMARI_ETC/agent.args" ]] || { log ERROR 'Incomplete Komari configuration.'; return 1; }
        komari_confirm 'Update or reinstall the Komari binary?' replace || return 1
        komari_confirm 'Edit the Agent configuration?' edit || return 1
        [[ "$replace" == yes || "$edit" == yes ]] || return 0
    elif [[ -e "$config" || -e "$KOMARI_ETC/agent.args" || -e "$traffic" ]]; then
        log ERROR 'Existing Komari files are not managed by this installer.'
        return 1
    fi
    for file in ca-certificates curl python3; do
        dpkg-query -W -f='${db:Status-Status}' "$file" 2>/dev/null | grep -qx installed || missing+=("$file")
    done
    if (( ${#missing[@]} )); then
        refresh_debian_package_lists 'Komari dependencies are required.' &&
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || return 1
    fi
    work=$(mktemp -d /var/lib/.debiankit-komari.XXXXXX) || return 1
    # shellcheck disable=SC2329
    finish_komari() {
        local status=$?
        trap - EXIT TERM HUP INT
        if [[ "$rollback" == yes ]] && ! komari_rollback; then
            log ERROR "Recovery incomplete. Files retained in $work and $stage."
            return 1
        fi
        if [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi
        rm -rf -- "$work"
        return "$status"
    }
    trap finish_komari EXIT
    trap 'exit 130' INT TERM HUP

    komari_config > "$work/settings" || return 1
    mapfile -t settings < "$work/settings"
    old_base=${settings[0]}; old_unit=${settings[1]}; old_target=${settings[2]}
    base=${settings[4]}; unit=${settings[5]}; target=${settings[6]}; proxy=${settings[7]}
    updates=${settings[8]}; remote=${settings[9]}
    if [[ -n "$old_unit" ]]; then
        if ! komari_target "$old_base" "$old_unit" || ! read -r version sha < "$old_base/release" ||
           [[ ! "$sha" =~ ^[0-9a-f]{64}$ || ! "$version" =~ ^[A-Za-z0-9.+-]+$ ]]; then
            log ERROR 'Inconsistent Komari installation.'
            return 1
        fi
        if [[ "$replace" == no && -x "$old_base/bin/komari-agent" ]]; then
            actual=$(komari_as_user sha256sum "$old_base/bin/komari-agent") || return 1
            actual=${actual%% *}
        fi
    fi
    if [[ "$unit" != "$old_unit" || "$base" != "$old_base" ]]; then
        komari_target "$base" "$unit" || { log ERROR 'Unsafe or occupied directory or service name.'; return 1; }
        if [[ -n "$old_unit" ]]; then
            [[ "$base" != "$old_base/"* && "$old_base" != "$base/"* ]] || return 1
            komari_confirm "Switch to $unit in $base?" proceed || return 1
            [[ "$proceed" == yes ]] || return 0
        fi
    fi
    log INFO "Automatic updates: $updates | Remote control: $remote"
    if [[ "$edit" == yes && -f "$traffic" ]]; then komari_confirm 'Reset traffic statistics?' reset || return 1; fi
    if [[ "$replace" == yes || "$target" != "$old_target" || "$actual" != "$sha" ]]; then
        komari_fetch || return 1
    else
        cp "$old_base/release" "$work/release" || return 1
    fi
    read -r version sha < "$work/release" || return 1
    if [[ "$replace" == no ]]; then komari_as_user cat "$old_base/bin/komari-agent" > "$work/agent" || return 1; fi
    [[ "$(sha256sum "$work/agent" | cut -d' ' -f1)" == "$sha" ]] || { log ERROR 'SHA-256 verification failed.'; return 1; }

    komari_service && komari_identity create || return 1
    install -d -o root -g root -m 0700 "$KOMARI_ETC" || return 1
    install -d -o komari -g komari -m 0700 "$KOMARI_DATA" || return 1
    [[ -d "$base" ]] || install -d -o root -g root -m 0755 "$base" || return 1
    stage=$(mktemp -d "$base/.runtime.XXXXXX") || return 1
    mkdir -m 0755 "$stage/new" && cp "$work/agent" "$stage/new/komari-agent" && chmod 0755 "$stage/new/komari-agent" || return 1
    if [[ "$updates" == enabled ]]; then chgrp komari "$stage/new" && chmod 0770 "$stage/new" || return 1; fi

    changes=("$work/release" "$base/release" "$work/start" "$base/start" "$work/install.json" "$state" "$work/unit" "$KOMARI_UNITS/$unit")
    if [[ "$edit" == yes ]]; then changes+=("$work/agent.json" "$config" "$work/agent.args" "$KOMARI_ETC/agent.args"); fi
    if [[ -n "$old_unit" ]]; then
        systemctl is-active --quiet "$old_unit" && active=yes
        systemctl is-enabled --quiet "$old_unit" 2>/dev/null && enabled=yes
        if [[ "$old_unit" != "$unit" ]]; then changes+=('' "$KOMARI_UNITS/$old_unit"); fi
        if [[ "$old_base" != "$base" ]]; then changes+=('' "$old_base/release" '' "$old_base/start"); fi
    fi
    rollback=yes
    if [[ "$active" == yes ]]; then systemctl stop "$old_unit" || return 1; fi
    if [[ "$enabled" == yes && "$old_unit" != "$unit" ]]; then systemctl disable "$old_unit" || return 1; fi
    if [[ -f "$traffic" ]]; then komari_as_user cat "$traffic" > "$work/traffic" || return 1; fi
    saved=yes
    if [[ "$reset" == yes ]]; then komari_as_user rm -f "$traffic" || return 1; fi
    [[ ! -d "$base/bin" ]] || mv -T "$base/bin" "$stage/old" || return 1
    mv -T "$stage/new" "$base/bin" || return 1
    apply_staged_files komari_start "${changes[@]}" || { log ERROR 'Komari installation failed.'; return 1; }
    rollback=no
    if [[ -n "$old_base" && "$old_base" != "$base" ]]; then
        rm -f "$old_base/bin/komari-agent" || log WARN 'Could not remove previous Komari binary.'
        rmdir "$old_base/bin" "$old_base" 2>/dev/null || :
    fi
    log SUCCESS "Komari $version is enabled. Check it with systemctl status $unit."
)
