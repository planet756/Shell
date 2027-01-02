#!/usr/bin/env bash
# Docker setup, loaded by the Debian action dispatcher.

docker_install() {
    local choice
    while true; do
        printf '\nDocker installation mode\n======================================\n'
        printf '%s\n' '01. Standard (Rootful, default)' '02. Rootless' '00. Back'
        read -r -p 'Select mode [Enter = 01]: ' choice || return 0
        case "$choice" in
            ''|1|01) initialize_system; install_docker_standard; return $? ;;
            2|02) install_docker_rootless; return $? ;;
            0|00) return 0 ;;
            *) log ERROR 'Invalid option. Select a listed number.' ;;
        esac
    done
}

configure_docker_repository() {
    local suite arch uri=https://download.docker.com/linux/debian
    # shellcheck disable=SC1091
    suite=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}") || return 1
    [[ -n "$suite" ]] || { log ERROR 'Cannot determine the Debian codename.'; return 1; }
    arch=$(dpkg --print-architecture) || return 1
    # shellcheck disable=SC2034 # Passed by name to configure_vendor_repository.
    local -A docker_repo=(
        [name]=docker [uri]="$uri" [suite]="$suite" [component]=stable [arch]="$arch"
        [key]=docker.asc [key_url]="$uri/gpg"
        [fingerprint]=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
    )
    configure_vendor_repository docker_repo
}

# Run only in the target account, with its own HOME, runtime bus and Docker context.
docker_as_user() {
    local account="$1" account_uid="$2" account_home="$3"
    shift 3
    runuser -u "$account" -- env -i \
        HOME="$account_home" USER="$account" LOGNAME="$account" \
        PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        XDG_RUNTIME_DIR="/run/user/$account_uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$account_uid/bus" "$@"
}

docker_subid_allocation() {
    local mapping_file="$1" account="$2" account_uid="$3"
    [[ -f "$mapping_file" ]] || mapping_file=/dev/null
    awk -F: -v account="$account" -v uid="$account_uid" '
    BEGIN { next_id=100000 }
    NF && $0 !~ /^[[:space:]]*#/ {
        if (NF != 3 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $3 < 1) { invalid=1; next }
        end=$2+$3
        if (end > next_id) next_id=end
        owner[NR]=$1; first[NR]=$2; last[NR]=end
        if ($1 == account || $1 == uid) { existing=1; if ($3 >= 65536) enough=1 }
    }
    END {
        for (i in owner) if (owner[i] == account || owner[i] == uid)
            for (j in owner) if (owner[j] != account && owner[j] != uid && first[i] < last[j] && first[j] < last[i]) invalid=1
        if (invalid || (existing && !enough) || (!existing && next_id+65536 > 4294967295)) exit 1
        if (enough) print "existing"
        else printf "%.0f-%.0f\n", next_id, next_id+65535
    }' "$mapping_file"
}

# Suppress package-triggered rootful service changes and restore policy-rc.d on every exit.
install_docker_rootless_packages() (
    local policy=/usr/sbin/policy-rc.d staging='' original=no policy_active=no delegate='' engine_version plan service
    local package_lock
    local -a packages=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        uidmap dbus-user-session slirp4netns fuse-overlayfs kmod)
    local -a disabled_services=("$@")
    export NEEDRESTART_MODE=l
    exec {package_lock}> /run/debiankit-docker-packages.lock || return 1
    flock -n "$package_lock" || { log ERROR 'Another Docker package setup is running.'; return 1; }
    staging=$(mktemp -d /usr/sbin/.debiankit-policy.XXXXXX) || return 1
    # shellcheck disable=SC2329 # Invoked by the EXIT trap.
    restore_docker_package_policy() {
        local status=$?
        trap - EXIT INT TERM HUP
        for service in "${disabled_services[@]}"; do
            if ! systemctl disable "$service" > /dev/null 2>&1; then
                log ERROR "Cannot preserve disabled service state: $service"
                status=1
            fi
        done
        if [[ "$policy_active" == yes ]]; then
            if [[ "$original" == yes ]]; then
                if ! mv -fT "$staging/original" "$policy"; then
                    log ERROR "Cannot restore package service policy. Backup retained at $staging/original"
                    return 1
                fi
            elif ! rm -f "$policy"; then
                log ERROR "Cannot remove temporary package service policy at $policy"
                return 1
            fi
        fi
        rm -rf -- "$staging"
        return "$status"
    }
    trap restore_docker_package_policy EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if [[ -e "$policy" || -L "$policy" ]]; then
        [[ -f "$policy" ]] || { log ERROR 'Unsupported package service policy.'; return 1; }
        cp -a "$policy" "$staging/original" || return 1
        if [[ -x "$policy" ]]; then
            if [[ -L "$policy" ]]; then delegate=$(readlink -f "$policy") || return 1
            else delegate="$staging/original"; fi
        fi
        original=yes
    fi
    {
        # shellcheck disable=SC2016 # Expanded when the temporary policy is invoked.
        printf '#!/bin/bash\ncase "${1:-}" in\n'
        printf 'docker|docker.service|docker.socket|containerd|containerd.service) exit 101 ;;\nesac\n'
        if [[ -n "$delegate" ]]; then printf 'exec %q "$@"\n' "$delegate"
        else printf 'exit 0\n'; fi
    } > "$staging/replacement" || return 1
    chmod 0755 "$staging/replacement" || return 1
    mv -fT "$staging/replacement" "$policy" || return 1
    policy_active=yes
    initialize_system || return 1
    configure_docker_repository || return 1
    apt-get update > /dev/null 2>&1 || { log ERROR 'Failed to update Docker package lists.'; return 1; }
    engine_version=''
    if dpkg-query -W -f='${Status}' docker-ce 2>/dev/null | grep -q 'install ok installed'; then
        engine_version=$(dpkg-query -W -f='${Version}' docker-ce) || return 1
    fi
    if [[ -n "$engine_version" ]]; then packages+=("docker-ce-rootless-extras=$engine_version")
    else packages+=(docker-ce-rootless-extras); fi
    if ! plan=$(LC_ALL=C apt-get --simulate --no-upgrade --no-remove install "${packages[@]}" 2>&1); then
        log ERROR 'Rootless dependencies cannot be installed without changing existing packages. Upgrade Docker CE and its dependencies separately, then retry.'
        return 1
    fi
    if awk '/^Remv / || /^Inst [^[:space:]]+ \[/ { found=1 } END { exit !found }' <<< "$plan"; then
        log ERROR 'Rootless dependency setup would upgrade or remove installed packages. Update them separately first.'
        return 1
    fi
    apt-get install -y --no-upgrade --no-remove "${packages[@]}" > /dev/null 2>&1 || {
        log ERROR 'Failed to install Rootless Docker packages.'; return 1;
    }
)

docker_disable_system_daemon() {
    local unit state restoration_failed=no
    local -a active=() enabled=() runtime_enabled=()
    for unit in docker.service docker.socket; do
        if systemctl is-active --quiet "$unit"; then active+=("$unit"); fi
        state=$(systemctl is-enabled "$unit" 2>/dev/null || true)
        case "$state" in enabled) enabled+=("$unit") ;; enabled-runtime) runtime_enabled+=("$unit") ;; esac
    done
    if systemctl disable --now docker.service docker.socket; then return 0; fi
    for unit in "${enabled[@]}"; do systemctl enable "$unit" || restoration_failed=yes; done
    for unit in "${runtime_enabled[@]}"; do systemctl enable --runtime "$unit" || restoration_failed=yes; done
    for unit in "${active[@]}"; do systemctl start "$unit" || restoration_failed=yes; done
    if [[ "$restoration_failed" == yes ]]; then
        log ERROR 'System Docker could not be disabled or fully restored. Inspect docker.service and docker.socket.'
    else log ERROR 'System Docker could not be disabled. Its previous service state was restored.'; fi
    return 1
}

install_docker_rootless() {
    local account='' account_uid account_home record name _password _gid _gecos account_shell uid_range gid_range
    local choice rootful_mode=keep rootful_present=no service output runtime socket context config iptables_module smoke_answer smoke_passed=no
    local -a subid_options=() disabled_services=() setup_options=()
    [[ -d /run/systemd/system ]] || { log ERROR 'Rootless setup requires a running systemd host.'; return 1; }
    for name in runuser loginctl systemctl flock getent unshare timeout iptables modprobe; do
        command -v "$name" >/dev/null || { log ERROR "Missing required command: $name"; return 1; }
    done
    # shellcheck disable=SC1091 # Read the target systems release metadata.
    output=$(ID=''; VERSION_ID=''; . /etc/os-release && printf '%s:%s' "$ID" "$VERSION_ID") || return 1
    case "$output" in debian:11|debian:12|debian:13) ;; *) log ERROR 'Rootless setup supports Debian 11, 12 and 13.'; return 1 ;; esac
    if dpkg-query -W -f='${Status}' docker.io 2>/dev/null | grep -q 'install ok installed'; then
        log ERROR 'The Debian docker.io package is installed. Migrate to Docker CE before choosing Rootless.'
        return 1
    fi
    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then account="$SUDO_USER"; fi
    read -r -p "Run Rootless Docker as existing user${account:+ [$account]}: " name || return 0
    account="${name:-$account}"
    [[ "$account" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || { log ERROR 'Enter a valid existing non-root username.'; return 1; }
    record=$(getent passwd "$account") || { log ERROR 'The selected user does not exist. Create it with Initialize User first.'; return 1; }
    IFS=: read -r name _password account_uid _gid _gecos account_home account_shell <<< "$record"
    [[ "$account_uid" =~ ^[0-9]+$ && "$account_uid" -ge 1000 && "$account_uid" -ne 65534 && -d "$account_home" ]] || {
        log ERROR 'Choose a regular non-root account with an existing home directory.'; return 1;
    }
    [[ "$account_home" == /* && "$(stat -c %u "$account_home")" == "$account_uid" ]] || {
        log ERROR 'The home directory must be owned by the selected user.'; return 1;
    }
    case "$account_shell" in ''|*/nologin|*/false) log ERROR 'Choose an account with a login shell.'; return 1 ;; esac
    if ! runuser -u "$account" -- unshare --user --map-root-user true; then
        log ERROR 'User namespaces are unavailable for this account. Check the host or provider restrictions.'
        return 1
    fi
    uid_range=$(docker_subid_allocation /etc/subuid "$account" "$account_uid") || {
        log ERROR 'Invalid, overlapping or insufficient subordinate UIDs. Fix /etc/subuid before continuing.'; return 1;
    }
    gid_range=$(docker_subid_allocation /etc/subgid "$account" "$account_uid") || {
        log ERROR 'Invalid, overlapping or insufficient subordinate GIDs. Fix /etc/subgid before continuing.'; return 1;
    }
    for service in docker.service docker.socket containerd.service; do
        if ! systemctl is-enabled --quiet "$service" && ! systemctl is-active --quiet "$service"; then
            disabled_services+=("$service")
        fi
        if [[ "$service" != containerd.service ]] && { systemctl is-enabled --quiet "$service" || systemctl is-active --quiet "$service"; }; then
            rootful_present=yes
        fi
    done
    if [[ "$rootful_present" == yes ]]; then
        printf '\nSystem Docker is already enabled or running. Its data is separate from Rootless Docker.\n'
        printf '%s\n' '01. Keep both modes (default)' '02. Disable system Docker after Rootless verification (stops its containers)' '00. Back'
        while true; do
            read -r -p 'Select option [Enter = 01]: ' choice || return 0
            case "$choice" in ''|1|01) break ;; 2|02) rootful_mode=disable; break ;; 0|00) return 0 ;; *) log ERROR 'Invalid option.' ;; esac
        done
        setup_options+=(--force)
    fi
    iptables_module=nf_tables
    if iptables --version 2>/dev/null | grep -q legacy; then iptables_module=ip_tables; fi
    modprobe "$iptables_module" || { log ERROR "The host cannot load $iptables_module for Rootless networking."; return 1; }
    install_docker_rootless_packages "${disabled_services[@]}" || return 1
    [[ "$uid_range" == existing ]] || subid_options+=(--add-subuids "$uid_range")
    [[ "$gid_range" == existing ]] || subid_options+=(--add-subgids "$gid_range")
    if (( ${#subid_options[@]} )); then usermod "${subid_options[@]}" "$account" || return 1; fi
    loginctl enable-linger "$account" || return 1
    systemctl start "user@$account_uid.service" || return 1
    runtime="/run/user/$account_uid"
    [[ -d "$runtime" && "$(stat -c %u "$runtime")" == "$account_uid" ]] || {
        log ERROR 'The systemd user runtime directory is unavailable.'; return 1;
    }
    if ! docker_as_user "$account" "$account_uid" "$account_home" systemctl --user show-environment > /dev/null; then
        log ERROR 'Cannot connect to the systemd user bus. Log in as the selected user and retry.'
        return 1
    fi
    config="$account_home/.config/docker/daemon.json"
    if [[ ! -e "$config" ]]; then
        # shellcheck disable=SC2016 # HOME is evaluated by the target accounts shell.
        if ! docker_as_user "$account" "$account_uid" "$account_home" /bin/sh -c '
            umask 077
            mkdir -p "$HOME/.config/docker" || exit 1
            set -C
            cat > "$HOME/.config/docker/daemon.json" <<"JSON"
{"log-driver":"local","log-opts":{"max-size":"20m","max-file":"5","compress":"true"}}
JSON
        '; then log ERROR 'Cannot create user Docker configuration.'; return 1; fi
    fi
    docker_as_user "$account" "$account_uid" "$account_home" dockerd --validate --config-file "$config" || return 1
    # Check namespaces separately: --force is only for coexistence, never to bypass a broken runtime.
    docker_as_user "$account" "$account_uid" "$account_home" rootlesskit true || return 1
    docker_as_user "$account" "$account_uid" "$account_home" dockerd-rootless-setuptool.sh check "${setup_options[@]}" || return 1
    docker_as_user "$account" "$account_uid" "$account_home" dockerd-rootless-setuptool.sh install "${setup_options[@]}" || {
        log ERROR 'Rootless setup failed. Keep the user service and logs for inspection; system Docker has not been stopped.'; return 1;
    }
    docker_as_user "$account" "$account_uid" "$account_home" systemctl --user enable --now docker.service || return 1
    socket="unix://$runtime/docker.sock"
    context=$(docker_as_user "$account" "$account_uid" "$account_home" docker context inspect rootless --format '{{.Endpoints.docker.Host}}') || return 1
    [[ "$context" == "$socket" ]] || { log ERROR 'The rootless context points to a different socket. Correct it before retrying.'; return 1; }
    output=$(docker_as_user "$account" "$account_uid" "$account_home" docker --host "$socket" info --format '{{json .SecurityOptions}}') || return 1
    [[ "$output" == *'"name=rootless"'* ]] || { log ERROR 'The selected daemon did not report Rootless mode.'; return 1; }
    read -r -p 'Run optional hello-world smoke test? [y/N]: ' smoke_answer || smoke_answer=''
    if [[ "$smoke_answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
        if ! docker_as_user "$account" "$account_uid" "$account_home" timeout 90 docker --host "$socket" run --rm hello-world; then
            log WARN 'Rootless daemon is running, but the optional hello-world image test failed. Check registry access separately.'
        else
            smoke_passed=yes
        fi
    fi
    if [[ "$rootful_mode" == disable ]]; then
        if [[ "$smoke_answer" =~ ^[Yy]([Ee][Ss])?$ && "$smoke_passed" != yes ]]; then
            log ERROR 'System Docker was kept running because the requested smoke test failed.'
            return 1
        fi
        docker_disable_system_daemon || return 1
    fi
    log SUCCESS "Rootless Docker is ready for $account"
    printf '\nLog in as %s, then use:\n  docker --context rootless info\n  systemctl --user status docker\n' "$account"
    printf 'Configuration: %s\nData: %s/.local/share/docker\n' "$config" "$account_home"
    if [[ ! -f /sys/fs/cgroup/cgroup.controllers ]]; then log WARN 'CPU/memory limits require cgroup v2 and systemd.'; fi
    printf 'Ports below 1024 may require additional host configuration.\n'
}

# Install or update standard Docker
install_docker_standard() {
    log "INFO" "Setting up Docker..."

    local docker_package=""
    local docker_version=""
    local previous_version=""
    local update_docker=""
    local apply_docker_config=""
    local docker_restart_required="no"
    local docker_installed="no"

    if command -v docker &> /dev/null; then
        docker_installed="yes"
        docker_version=$(docker --version 2>/dev/null | cut -d' ' -f3 | cut -d',' -f1)
        previous_version="$docker_version"
        log "SUCCESS" "Docker is already installed (version: $docker_version)"

        if dpkg-query -W -f='${Status}' docker-ce 2>/dev/null | grep -q "install ok installed"; then
            docker_package="docker-ce"
        elif dpkg-query -W -f='${Status}' docker.io 2>/dev/null | grep -q "install ok installed"; then
            docker_package="docker.io"
        else
            log "WARN" "Unsupported Docker installation; skipping"
            return 0
        fi
    fi

    if [[ "$docker_installed" == "no" || "$docker_package" == "docker-ce" ]]; then
        configure_docker_repository || return 1
    fi

    if [[ "$docker_installed" == "yes" ]]; then
        while true; do
            read -r -p "Update Docker? [Y/n]: " update_docker
            case "$update_docker" in
                ""|[Yy])
                    update_docker="yes"
                    break
                    ;;
                [Nn])
                    update_docker="no"
                    break
                    ;;
                *)
                    log "WARN" "Please enter y or n"
                    ;;
            esac
        done

        if [[ "$update_docker" == "yes" ]]; then
            log "INFO" "Updating package list..."
            apt-get update > /dev/null 2>&1 || {
                log "ERROR" "Failed to update package list"
                return 1
            }

            log "INFO" "Updating Docker..."
            if [[ "$docker_package" == "docker-ce" ]]; then
                apt-get install -y --only-upgrade docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras > /dev/null 2>&1 || {
                    log "ERROR" "Failed to update Docker"
                    return 1
                }
            else
                apt-get install -y --only-upgrade docker.io > /dev/null 2>&1 || {
                    log "ERROR" "Failed to update Docker"
                    return 1
                }
            fi

            docker_version=$(docker --version 2>/dev/null | cut -d' ' -f3 | cut -d',' -f1)
            if [[ "$docker_version" == "$previous_version" ]]; then
                log "SUCCESS" "Docker is up to date"
            else
                log "SUCCESS" "Docker updated (version: $docker_version)"
            fi
        else
            log "INFO" "Docker update skipped"
        fi
    else
        # Update package list
        log "INFO" "Updating package list..."
        apt-get update > /dev/null 2>&1 || {
            log "ERROR" "Failed to update package list"
            return 1
        }

        # Install Docker packages
        log "INFO" "Installing Docker packages (this may take a few minutes)..."
        if apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin > /dev/null 2>&1; then
            log "SUCCESS" "Docker packages installed"
        else
            log "ERROR" "Failed to install Docker packages"
            return 1
        fi
    fi

    # Configure Docker daemon
    log "INFO" "Configuring Docker..."
    install -m 0755 -d /etc/docker

    if [[ -f /etc/docker/daemon.json ]]; then
        log "WARN" "Docker configuration already exists; skipping"
    elif [[ -e /etc/docker/daemon.json ]]; then
        log "ERROR" "/etc/docker/daemon.json exists but is not a regular file"
        return 1
    else
        while true; do
            read -r -p "Apply Docker configuration? [Y/n]: " apply_docker_config
            case "$apply_docker_config" in
                ""|[Yy])
                    apply_docker_config="yes"
                    break
                    ;;
                [Nn])
                    apply_docker_config="no"
                    break
                    ;;
                *)
                    log "WARN" "Please enter y or n"
                    ;;
            esac
        done

        if [[ "$apply_docker_config" == "yes" ]]; then
            cat > /etc/docker/daemon.json << 'EOF'
{
  "live-restore": true,
  "log-driver": "local",
  "log-opts": {
    "max-size": "20m",
    "max-file": "5",
    "compress": "true"
  }
}
EOF
            chmod 0644 /etc/docker/daemon.json

            if dockerd --validate --config-file=/etc/docker/daemon.json > /dev/null 2>&1; then
                docker_restart_required="yes"
                log "SUCCESS" "Docker configured"
            else
                rm -f /etc/docker/daemon.json
                log "ERROR" "Docker configuration validation failed"
                return 1
            fi
        else
            log "INFO" "Docker configuration skipped"
        fi
    fi

    # Start and enable Docker service
    systemctl enable docker > /dev/null 2>&1 || {
        log "ERROR" "Failed to enable Docker service"
        return 1
    }

    if [[ "$docker_restart_required" == "yes" ]]; then
        log "INFO" "Restarting Docker service..."
        systemctl restart docker > /dev/null 2>&1 || {
            log "ERROR" "Failed to restart Docker service"
            return 1
        }
    elif ! systemctl is-active --quiet docker; then
        log "INFO" "Starting Docker service..."
        systemctl start docker > /dev/null 2>&1 || {
            log "ERROR" "Failed to start Docker service"
            return 1
        }
    fi

    # Wait for Docker to be ready
    sleep 2

    # Verify installation
    if command -v docker &> /dev/null && systemctl is-active --quiet docker; then
        docker_version=$(docker --version 2>/dev/null | cut -d' ' -f3 | cut -d',' -f1)
        log "SUCCESS" "Docker is ready (version: $docker_version)"
    else
        log "ERROR" "Docker verification failed"
        return 1
    fi

    # Ask about adding user to docker group
    echo ""
    log WARN 'The docker group grants root-equivalent Docker control.'
    read -r -p "Add a user to docker group? Enter username (or press Enter to skip): " docker_user
    if [[ -n "$docker_user" ]]; then
        if id "$docker_user" &>/dev/null; then
            if usermod -aG docker "$docker_user" 2>/dev/null; then
                log "SUCCESS" "User '$docker_user' added to docker group"
                log "INFO" "User needs to log out and back in for changes to take effect"
            else
                log "ERROR" "Failed to add user to docker group"
            fi
        else
            log "ERROR" "User '$docker_user' does not exist"
        fi
    fi

    return 0
}
