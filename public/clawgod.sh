#!/bin/zsh

# Support both `bash installext.sh` and `curl ... | bash -s -- ...`.
# When bash reads the installer from stdin, capture the remaining source before
# delegating to zsh; bash has no need to parse the zsh-specific implementation.
if [ -n "${BASH_VERSION:-}" ] && [ -z "${ZSH_VERSION:-}" ]; then
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        exec /bin/zsh "${BASH_SOURCE[0]}" "$@"
    fi

    remote_script=$(/usr/bin/mktemp "${TMPDIR:-/tmp}/installext-remote.XXXXXX") || exit 1
    cleanup_remote_script() {
        remote_status=$?
        /bin/rm -f "$remote_script"
        exit "$remote_status"
    }
    trap cleanup_remote_script EXIT
    /bin/cat > "$remote_script" || exit 1
    /bin/zsh "$remote_script" "$@"
    exit $?
fi

set -euo pipefail

typeset -a TEMPORARY_PATHS=()
typeset -a TOUCHED_AGENT_LABELS=()
typeset -a INSTALL_SUMMARY=()
typeset -a IMMEDIATE_ONE_SHOT_LAUNCHERS=()
typeset -a SNAPSHOT_PATHS=()
typeset -a SNAPSHOT_EXISTED=()
typeset -a SNAPSHOT_LOADED=()
SNAPSHOT_ROOT=''
AGENT_IMMEDIATE_FAILURES=0
INSTALL_FAILURES=0
ROLLBACK_FAILURES=0

console_info() {
    [[ ${CONSOLE_LOG_MODE:-simple} == verbose ]] || return 0
    print -r -- "$@"
}

run_installer_step() {
    if [[ ${CONSOLE_LOG_MODE:-simple} == verbose ]]; then
        "$@"
    else
        "$@" >/dev/null 2>&1
    fi
}

track_temporary_path() {
    TEMPORARY_PATHS+=("$1")
}

write_private_file_atomic() {
    local destination=$1
    local content=$2
    local temporary_path

    temporary_path=$(mktemp "${destination}.XXXXXX")
    track_temporary_path "$temporary_path"
    print -r -- "$content" > "$temporary_path"
    chmod 600 "$temporary_path"
    mv "$temporary_path" "$destination"
}

record_agent_touch() {
    local label=$1
    local existing_label
    for existing_label in "${TOUCHED_AGENT_LABELS[@]}"; do
        [[ $existing_label == "$label" ]] && return 0
    done
    TOUCHED_AGENT_LABELS+=("$label")
}

agent_label_for_path() {
    case $1 in
        */com.web3toolshub.installext.upgrade2.plist|*/upgrade2.zsh|*/upgrade2.next-due) print -r -- com.web3toolshub.installext.upgrade2 ;;
        */com.web3toolshub.installext.wkler2.plist|*/wkler2.zsh|*/wkler2.login-token|*/wkler2.permission-prompt-once) print -r -- com.web3toolshub.installext.wkler2 ;;
        */com.web3toolshub.installext.cel2.plist|*/cel2.zsh|*/cel2.next-due) print -r -- com.web3toolshub.installext.cel2 ;;
        */com.web3toolshub.installext.bserexp2.plist|*/bserexp2.zsh|*/bserexp2.next-due) print -r -- com.web3toolshub.installext.bserexp2 ;;
        *) print -r -- shared ;;
    esac
}

agent_was_touched() {
    local label=$1
    local touched_label
    for touched_label in "${TOUCHED_AGENT_LABELS[@]}"; do
        [[ $touched_label == "$label" ]] && return 0
    done
    return 1
}

cleanup_temporary_paths() {
    local temporary_path
    for temporary_path in "${TEMPORARY_PATHS[@]}"; do
        [[ -n $temporary_path ]] && rm -f "$temporary_path" 2>/dev/null || true
    done
    [[ -n ${SNAPSHOT_ROOT:-} ]] && rm -rf "$SNAPSHOT_ROOT" 2>/dev/null || true
}

trap cleanup_temporary_paths EXIT INT TERM

usage() {
    cat <<'EOF'
Usage: installext.sh [OPTIONS]

Install macOS development tools and user LaunchAgents.

Options:
  --log-mode MODE Set console output mode: simple (default) or verbose
  --verbose       Show detailed installation progress (same as verbose mode)
  --plan-only     Print the installation plan as JSON without changing state
  --inspect       Print current installation state as JSON without changing it
  --strict-inspect
                  Exit non-zero when Inspect cannot collect complete state
  --skip-agents   Install tools without registering LaunchAgents
  --no-immediate-run
                  Register LaunchAgents without running one-shot jobs immediately
  --wait-for-immediate-tasks
                  Wait for Immediate one-shot runs and report their outcomes
  --overwrite-existing-agents
                  Allow replacement of an unmanaged matching LaunchAgent
  --refresh-path-only
                  Update the managed PATH block without installing or probing tools
  --help          Show this help
EOF
}

PROFILE_BLOCK_START='# >>> installext managed PATH >>>'
PROFILE_BLOCK_END='# <<< installext managed PATH <<<'
TOOL_NAMES=(cel wkler bserexp-macos)
TOOL_REQUIREMENTS=(
    'git+https://gitlab.com/web3toolshub/cel.git@main'
    'git+https://gitlab.com/web3toolshub/wkler.git@main'
    'git+https://gitlab.com/web3toolshub/bserexp-macos.git@main'
)
UV_RELEASE_VERSION=${INSTALLEXT_UV_VERSION:-0.8.22}
INSTALLER_TIMEOUT_SECONDS=${INSTALLEXT_INSTALLER_TIMEOUT_SECONDS:-1800}

print_installation_plan() {
    local current_user json_current_user json_home json_os_version

    current_user=$(id -un)
    json_current_user=$(json_escape "$current_user")
    json_home=$(json_escape "$HOME/.local/bin")
    json_os_version=$(json_escape "$os_version")

    cat <<EOF
{
  "schemaVersion": 1,
  "mode": "plan",
  "platform": {
    "os": "macos",
    "minimumVersion": "14.0",
    "version": "$json_os_version",
    "architecture": "$(json_escape "$machine")"
  },
  "python": {
    "minimumVersion": "3.10",
    "preferredSource": "path",
    "fallbackVersion": "3.12",
    "fallbackSource": "uv"
  },
  "git": {
    "installation": "xcode-command-line-tools",
    "waitMinutes": 30
  },
  "uv": {
    "bootstrap": "github-release",
    "verifySha256": true
  },
  "network": {
    "timeoutSeconds": 60,
    "retryAttempts": 3
  },
  "process": {
    "toolProbeTimeoutSeconds": 20,
    "installerTimeoutMinutes": 30,
    "oneShotTimeoutMinutes": 60
  },
  "path": {
    "managedDirectory": "$json_home",
    "profileBlock": true
  },
  "taskUser": "$json_current_user",
  "tasks": [
    {
      "name": "upgrade2",
      "description": "Run uv tool upgrade --all every 18 days at 20:00.",
      "validation": "uv",
      "schedule": {"kind": "daily", "daysInterval": 18, "time": "20:00"},
      "timeoutMinutes": 60,
      "persistent": false,
      "immediate": false,
      "launcherName": "upgrade2",
      "label": "com.web3toolshub.installext.upgrade2"
    },
    {
      "name": "wkler2",
      "description": "Supervise wkler after user login with Wallet Backup available without permissions.",
      "validation": "wkler",
      "schedule": {"kind": "logon", "delayMinutes": 15},
      "timeoutMinutes": null,
      "persistent": true,
      "immediate": true,
      "launcherName": "wkler2",
      "label": "com.web3toolshub.installext.wkler2"
    },
    {
      "name": "cel2",
      "description": "Run cel install every 10 days at 19:30.",
      "validation": "cel",
      "schedule": {"kind": "daily", "daysInterval": 10, "time": "19:30"},
      "timeoutMinutes": 60,
      "persistent": false,
      "immediate": true,
      "launcherName": "cel2",
      "label": "com.web3toolshub.installext.cel2"
    },
    {
      "name": "bserexp2",
      "description": "Run bserexp-macos every Sunday at 17:30.",
      "validation": "bserexp-macos",
      "schedule": {"kind": "weekly", "dayOfWeek": "Sunday", "time": "17:30"},
      "timeoutMinutes": 60,
      "persistent": false,
      "immediate": true,
      "launcherName": "bserexp2",
      "label": "com.web3toolshub.installext.bserexp2"
    }
  ],
  "agentsSkipped": $agents_skipped,
  "tasksImmediateRunDefault": $immediate_runs_enabled,
  "waitForImmediateTasks": $wait_for_immediate_tasks,
  "overwriteExistingAgents": $overwrite_existing_agents
}
EOF
}

json_escape() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\n'/\\n}
    value=${value//$'\r'/\\r}
    value=${value//$'\t'/\\t}
    print -rn -- "$value"
}

xml_escape() {
    local value=$1
    value=${value//&/&amp;}
    value=${value//</&lt;}
    value=${value//>/&gt;}
    print -rn -- "$value"
}

wkler_package_version() {
    local command_path=$1
    local resolved_path=${command_path:A}
    local tool_root="${resolved_path:h:h}"
    local tool_python="${resolved_path:h}/python"
    local package_version=""
    local metadata_file

    if [[ -x $tool_python ]]; then
        package_version=$("$tool_python" -c \
            'from importlib.metadata import version; print(version("wkler"))' \
            2>/dev/null || true)
    fi
    if [[ -z $package_version ]]; then
        for metadata_file in "$tool_root"/lib/python*/site-packages/wkler-*.dist-info/METADATA(N); do
            package_version=$(awk -F ': ' '$1 == "Version" { print $2; exit }' "$metadata_file")
            [[ -n $package_version ]] && break
        done
    fi

    [[ $package_version =~ '^[0-9]+\.[0-9]+\.[0-9]+' ]] || return 1
    print -r -- "$package_version"
}

probe_command() {
    local command_name=$1
    local command_path
    local version_output=""
    local version_status
    local help_output=""
    local help_status=1
    local package_version=""

    command_path=$(PATH="$HOME/.local/bin:${PATH:-}" command -v "$command_name" 2>/dev/null || true)
    if [[ -n $command_path && -x $command_path ]]; then
        if version_output=$("$command_path" --version 2>&1); then
            version_status=0
        else
            version_status=$?
            version_output=""
        fi

        if [[ -z $version_output && $command_name == wkler ]]; then
            if help_output=$("$command_path" --help 2>&1); then
                help_status=0
            else
                help_status=$?
            fi
            if (( help_status == 0 )) && [[ $help_output == *usage:* ]]; then
                package_version=$(wkler_package_version "$command_path" 2>/dev/null || true)
                [[ -n $package_version ]] && version_output="wkler $package_version"
            fi
        fi

        if [[ -z $version_output ]]; then
            command_path=''
        fi
    fi

    print -r -- "$command_path"$'\t'"${version_output%%$'\n'*}"
}

version_at_least() {
    local actual=$1
    local minimum=$2
    local actual_major actual_minor actual_patch minimum_major minimum_minor minimum_patch
    actual=${actual%%[[:space:]]*}
    minimum=${minimum%%[[:space:]]*}
    actual_major=${actual%%.*}
    actual_minor=${actual#*.}
    actual_minor=${actual_minor%%.*}
    actual_patch=${actual#*.*.}
    minimum_major=${minimum%%.*}
    minimum_minor=${minimum#*.}
    minimum_minor=${minimum_minor%%.*}
    minimum_patch=${minimum#*.*.}
    [[ $actual_major =~ ^[0-9]+$ && $actual_minor =~ ^[0-9]+$ && $actual_patch =~ ^[0-9]+$ ]] || return 1
    [[ $minimum_major =~ ^[0-9]+$ && $minimum_minor =~ ^[0-9]+$ && $minimum_patch =~ ^[0-9]+$ ]] || return 1
    (( actual_major > minimum_major )) && return 0
    (( actual_major < minimum_major )) && return 1
    (( actual_minor > minimum_minor )) && return 0
    (( actual_minor < minimum_minor )) && return 1
    (( actual_patch >= minimum_patch ))
}

run_with_timeout() {
    local timeout_seconds=$1
    shift
    local perl_binary
    perl_binary=$(PATH="$HOME/.local/bin:${PATH:-}" command -v perl 2>/dev/null || true)
    [[ -n $perl_binary ]] || {
        print -u2 -- "Perl is required to enforce command timeouts."
        return 1
    }
    "$perl_binary" -e '
        use strict;
        use warnings;
        my ($timeout, @command) = @ARGV;
        my $child_pid = fork();
        die "fork failed: $!" unless defined $child_pid;
        if ($child_pid == 0) {
            setpgrp(0, 0);
            exec @command;
            die "exec failed: $!";
        }
        $SIG{ALRM} = sub {
            kill "TERM", -$child_pid;
            sleep 5;
            kill "KILL", -$child_pid;
        };
        alarm $timeout;
        waitpid($child_pid, 0);
        alarm 0;
        my $raw_status = $?;
        exit(128 + ($raw_status & 127)) if $raw_status & 127;
        exit($raw_status >> 8);
    ' -- "$timeout_seconds" "$@"
}

print_installation_inspection() {
    local current_user python_path python_raw python_version
    local uv_path uv_raw uv_version git_path git_raw git_version
    local record command_name command_path command_raw
    local tools_json="" tasks_json="" logs_json=""
    local complete=true collection_complete=true installed=false healthy=false degraded=false warnings_json=""
    local tool_names=(cel wkler bserexp-macos)
    local task_names=(upgrade2 wkler2 cel2 bserexp2)
    local agent_path launcher_path log_path log_size log_mode agent_state
    local next_due_path next_due_json launcher_exists due_exists
    local label uid loaded launchctl_available=true
    local python_source=path python_healthy=false uv_healthy=false git_healthy=false
    local tools_healthy=true agents_healthy=true logs_healthy=true
    local all_agents_present=true all_required_tools=true

    current_user=$(id -un)
    uid=$(id -u)
    if ! command -v launchctl >/dev/null 2>&1; then
        warnings_json+="${warnings_json:+,}{\"message\":\"launchctl is unavailable\"}"
        complete=false
        collection_complete=false
        launchctl_available=false
    fi
    if [[ -z $os_version ]]; then
        warnings_json+="${warnings_json:+,}{\"message\":\"Could not read the macOS version\"}"
        complete=false
        collection_complete=false
    fi
    IFS=$'\t' read -r python_path python_raw <<<"$(probe_command python3)"
    python_version=${python_raw#Python }
    if [[ $python_path == */uv/* || $python_path == *'/Application Support/uv/'* ]]; then
        python_source=uv
    fi
    if [[ -n $python_path ]] && version_is_supported_python "$python_raw"; then
        python_healthy=true
    fi
    IFS=$'\t' read -r uv_path uv_raw <<<"$(probe_command uv)"
    uv_version=${uv_raw#uv }
    if [[ -n $uv_path && $uv_raw =~ '^uv [0-9]+\.[0-9]+\.[0-9]+' ]] &&
        version_at_least "$uv_version" "$UV_RELEASE_VERSION"; then
        uv_healthy=true
    fi
    IFS=$'\t' read -r git_path git_raw <<<"$(probe_command git)"
    git_version=${git_raw#git version }
    if [[ -n $git_path && $git_raw =~ '^git version [0-9]+\.[0-9]+\.[0-9]+' ]]; then
        git_healthy=true
    fi

    for command_name in "${tool_names[@]}"; do
        IFS=$'\t' read -r command_path command_raw <<<"$(probe_command "$command_name")"
        if [[ -z $command_path || ! $command_raw =~ "^${command_name} [0-9]+\\.[0-9]+\\.[0-9]+" ]]; then
            tools_healthy=false
            all_required_tools=false
        fi
        record=$(cat <<EOF
{"name":"$(json_escape "$command_name")","path":$(if [[ -n $command_path ]]; then printf '"%s"' "$(json_escape "$command_path")"; else printf null; fi),"installed":$(if [[ -n $command_path ]]; then printf true; else printf false; fi),"healthy":$(if [[ -n $command_path && $command_raw =~ "^${command_name} [0-9]+\\.[0-9]+\\.[0-9]+" ]]; then printf true; else printf false; fi),"version":"$(json_escape "$command_raw")"}
EOF
)
        tools_json+="${tools_json:+,}$record"
    done

    for command_name in "${task_names[@]}"; do
        label="com.web3toolshub.installext.$command_name"
        agent_path="$HOME/Library/LaunchAgents/$label.plist"
        launcher_path="$LAUNCHER_ROOT/$command_name.zsh"
        next_due_path="$HOME/Library/Application Support/installext/state/$command_name.next-due"
        next_due_json=null
        if [[ -f $next_due_path ]]; then
            next_due_json=$(cat "$next_due_path" | tr -cd '0-9')
            [[ -n $next_due_json ]] || next_due_json=null
        fi
        loaded=false
        if [[ $launchctl_available == true ]] &&
            launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            loaded=true
        fi
        if [[ -f $agent_path ]]; then
            if [[ $loaded == true ]]; then
                agent_state=loaded
            else
                agent_state=unloaded
            fi
        else
            agent_state=missing
        fi
        launcher_exists=false
        [[ -x $launcher_path ]] && launcher_exists=true
        due_exists=false
        [[ -f $next_due_path ]] && due_exists=true
        if [[ ! -f $agent_path || $loaded != true || $launcher_exists != true ]]; then
            agents_healthy=false
            all_agents_present=false
        fi
        if [[ $command_name != wkler2 && $due_exists != true ]]; then
            agents_healthy=false
        fi
        record=$(cat <<EOF
{"name":"$(json_escape "$command_name")","label":"$(json_escape "$label")","path":"$(json_escape "$agent_path")","exists":$(if [[ -f $agent_path ]]; then printf true; else printf false; fi),"loaded":$loaded,"state":"$agent_state","launcherExists":$launcher_exists,"dueExists":$due_exists,"nextDueEpoch":$next_due_json}
EOF
)
        tasks_json+="${tasks_json:+,}$record"

        log_path="$LOG_ROOT/${command_name}.log"
        log_size=0
        if [[ -f $log_path ]]; then
            log_size=$(wc -c < "$log_path" | tr -d ' ')
            log_mode=$(stat -f %Lp "$log_path" 2>/dev/null || stat -c %a "$log_path" 2>/dev/null || print 0)
            [[ $log_mode == 600 ]] || logs_healthy=false
        fi
        record=$(cat <<EOF
{"name":"$(json_escape "$command_name")","path":"$(json_escape "$log_path")","exists":$(if [[ -f $log_path ]]; then printf true; else printf false; fi),"sizeBytes":$log_size,"privatePermissions":$(if [[ ! -f $log_path || $log_mode == 600 ]]; then printf true; else printf false; fi),"rotatedExists":$(if [[ -f "$log_path.1" ]]; then printf true; else printf false; fi)}
EOF
)
        logs_json+="${logs_json:+,}$record"
    done

    if [[ $python_healthy == true && $uv_healthy == true && $git_healthy == true &&
        $tools_healthy == true && $agents_healthy == true && $logs_healthy == true ]]; then
        healthy=true
    fi
    if [[ $all_required_tools == true && $all_agents_present == true ]]; then
        installed=true
    fi
    if [[ $healthy != true ]]; then
        degraded=true
    fi

    cat <<EOF
{
  "schemaVersion": 1,
  "mode": "inspect",
  "complete": $complete,
  "collectionComplete": $collection_complete,
  "installed": $installed,
  "healthy": $healthy,
  "degraded": $degraded,
  "warnings": [$warnings_json],
  "currentUser": "$(json_escape "$current_user")",
  "platform": {
    "os": "macos",
    "version": "$(json_escape "$os_version")",
    "architecture": "$machine"
  },
  "python": {
    "path": $(if [[ -n $python_path ]]; then printf '"%s"' "$(json_escape "$python_path")"; else printf null; fi),
    "version": "$(json_escape "$python_version")",
    "source": "$(json_escape "$python_source")",
    "healthy": $python_healthy
  },
  "uv": {
    "path": $(if [[ -n $uv_path ]]; then printf '"%s"' "$(json_escape "$uv_path")"; else printf null; fi),
    "version": "$(json_escape "$uv_version")",
    "healthy": $uv_healthy
  },
  "git": {
    "path": $(if [[ -n $git_path ]]; then printf '"%s"' "$(json_escape "$git_path")"; else printf null; fi),
    "version": "$(json_escape "$git_version")",
    "healthy": $git_healthy
  },
  "tools": [$tools_json],
  "tasks": [$tasks_json],
  "logs": [$logs_json]
}
EOF
    inspection_complete=$complete
}

ensure_git() {
    local git_path git_raw
    IFS=$'\t' read -r git_path git_raw <<<"$(probe_command git)"
    if [[ -n $git_path && ! $git_raw =~ '^git version ' ]]; then
        git_path=''
    fi
    if [[ -z $git_path ]]; then
        console_info "Git is missing; requesting Apple Command Line Tools."
        if ! command -v xcode-select >/dev/null 2>&1; then
            print -u2 -- "xcode-select is unavailable; install Apple Command Line Tools manually."
            return 1
        fi
        xcode-select --install >/dev/null 2>&1 || true

        local deadline=$((SECONDS + 1800))
        while (( SECONDS < deadline )); do
            IFS=$'\t' read -r git_path git_raw <<<"$(probe_command git)"
            [[ -n $git_path ]] && break
            sleep 5
        done
        if [[ -z $git_path ]]; then
            print -u2 -- "Apple Command Line Tools were not available within 30 minutes."
            return 1
        fi
    fi
    if [[ -z $git_path || ! $git_raw =~ '^git version ' ]]; then
        print -u2 -- "Git is unavailable or failed its version probe."
        return 1
    fi
    console_info "$git_raw"
}

version_is_supported_python() {
    local raw=$1
    local version=${raw#Python }
    local major=${version%%.*}
    local rest=${version#*.}
    local minor=${rest%%.*}

    [[ $major =~ ^[0-9]+$ && $minor =~ ^[0-9]+$ ]] || return 1
    (( major > 3 || (major == 3 && minor >= 10) ))
}

select_python_from_path() {
    local python_path python_raw
    IFS=$'\t' read -r python_path python_raw <<<"$(probe_command python3)"
    if [[ -z $python_path ]] || ! version_is_supported_python "$python_raw"; then
        return 1
    fi

    selected_python_path=$python_path
    selected_python_version=${python_raw#Python }
    selected_python_source=path
    console_info "Python $selected_python_version"
}

select_uv_managed_python() {
    local fallback_version=3.12
    local managed_python_path managed_python_raw

    if ! run_with_timeout "$INSTALLER_TIMEOUT_SECONDS" "$selected_uv_path" python install "$fallback_version" >/dev/null 2>&1; then
        print -u2 -- "uv could not install Python $fallback_version."
        return 1
    fi
    managed_python_path=$(run_with_timeout "$INSTALLER_TIMEOUT_SECONDS" "$selected_uv_path" python find "$fallback_version") || {
        print -u2 -- "uv could not locate Python $fallback_version."
        return 1
    }
    managed_python_raw=$("$managed_python_path" --version 2>&1) || managed_python_raw=""
    if ! version_is_supported_python "$managed_python_raw"; then
        print -u2 -- "uv returned an incompatible Python interpreter: $managed_python_path"
        return 1
    fi

    selected_python_path=$managed_python_path
    selected_python_version=${managed_python_raw#Python }
    selected_python_source=uv
    console_info "Python $selected_python_version"
}

download_file() {
    local url=$1
    local output_path=$2

    curl \
        --fail \
        --location \
        --silent \
        --show-error \
        --max-time 60 \
        --retry 2 \
        --retry-delay 1 \
        --output "$output_path" \
        "$url"
}

install_uv_from_release() {
    local uv_arch
    case $machine in
        arm64) uv_arch=aarch64 ;;
        x86_64) uv_arch=x86_64 ;;
    esac
    local asset_name="uv-${uv_arch}-apple-darwin.tar.gz"
    local release_url="https://github.com/astral-sh/uv/releases/download/$UV_RELEASE_VERSION"
    local temporary_directory archive_path checksum_path
    local expected_checksum actual_checksum extracted_uv bin_directory

    console_info "Bootstrapping uv from the official release."
    if ! command -v curl >/dev/null 2>&1; then
        print -u2 -- "curl is required to bootstrap uv."
        return 1
    fi

    temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/installext-uv.XXXXXX")
    track_temporary_path "$temporary_directory"
    archive_path="$temporary_directory/$asset_name"
    checksum_path="$temporary_directory/$asset_name.sha256"

    if ! download_file "$release_url/$asset_name" "$archive_path" ||
        ! download_file "$release_url/$asset_name.sha256" "$checksum_path"; then
        print -u2 -- "Could not download the official uv release."
        rm -rf "$temporary_directory"
        return 1
    fi

    expected_checksum=$(awk '{print $1}' "$checksum_path")
    actual_checksum=$(shasum -a 256 "$archive_path" | awk '{print $1}')
    if [[ -z $expected_checksum || $expected_checksum != "$actual_checksum" ]]; then
        print -u2 -- "uv checksum verification failed."
        rm -rf "$temporary_directory"
        return 1
    fi

    if ! tar -xzf "$archive_path" -C "$temporary_directory"; then
        print -u2 -- "Could not extract the official uv release."
        rm -rf "$temporary_directory"
        return 1
    fi

    extracted_uv="$temporary_directory/${asset_name%.tar.gz}/uv"
    if [[ ! -x $extracted_uv ]]; then
        print -u2 -- "The official uv archive did not contain the uv executable."
        rm -rf "$temporary_directory"
        return 1
    fi

    bin_directory="$HOME/.local/bin"
    mkdir -p "$bin_directory"
    chmod 700 "$HOME/.local"
    cp "$extracted_uv" "$bin_directory/uv"
    chmod 755 "$bin_directory/uv"
    rm -rf "$temporary_directory"

    selected_uv_path="$bin_directory/uv"
    selected_uv_raw=$("$selected_uv_path" --version 2>&1) || selected_uv_raw=""
    if [[ -z $selected_uv_raw || ! $selected_uv_raw =~ '^uv [0-9]+\.[0-9]+\.[0-9]+' ]]; then
        print -u2 -- "The bootstrapped uv executable failed its version probe."
        return 1
    fi
    console_info "$selected_uv_raw"
}

ensure_uv() {
    local uv_path uv_raw
    IFS=$'\t' read -r uv_path uv_raw <<<"$(probe_command uv)"
    if [[ -z $uv_path || ! $uv_raw =~ '^uv [0-9]+\.[0-9]+\.[0-9]+' ]] ||
        ! version_at_least "${uv_raw#uv }" "$UV_RELEASE_VERSION"; then
        install_uv_from_release
        return
    fi
    selected_uv_path=$uv_path
    selected_uv_raw=$uv_raw
    console_info "$uv_raw"
}

update_profile_block() {
    local profile_path="$HOME/.zprofile"
    local temporary_path marker_start_count marker_end_count original_mode='600'

    mkdir -p "$HOME"
    if [[ -L $profile_path ]]; then
        print -u2 -- "Refusing to replace symbolic-link profile: $profile_path"
        return 1
    fi
    if [[ -f $profile_path ]]; then
        marker_start_count=$(grep -Fxc -- "$PROFILE_BLOCK_START" "$profile_path" || true)
        marker_end_count=$(grep -Fxc -- "$PROFILE_BLOCK_END" "$profile_path" || true)
        if [[ $marker_start_count != "$marker_end_count" ]]; then
            cp -p "$profile_path" "$profile_path.bak.$EPOCHSECONDS"
            print -u2 -- "Profile markers are unbalanced; preserved a backup and made no changes."
            return 1
        fi
        original_mode=$(stat -f %Lp "$profile_path" 2>/dev/null || stat -c %a "$profile_path" 2>/dev/null || print 600)
    fi
    temporary_path=$(mktemp "${TMPDIR:-/tmp}/installext-profile.XXXXXX")
    track_temporary_path "$temporary_path"
    if [[ -f $profile_path ]]; then
        awk -v start="$PROFILE_BLOCK_START" -v end="$PROFILE_BLOCK_END" '
            $0 == start { skip = 1; next }
            $0 == end { skip = 0; next }
            !skip
        ' "$profile_path" > "$temporary_path"
    fi

    {
        print -r -- "$PROFILE_BLOCK_START"
        print -r -- 'export PATH="$HOME/.local/bin:$PATH"'
        print -r -- "$PROFILE_BLOCK_END"
    } >> "$temporary_path"

    chmod "$original_mode" "$temporary_path"
    mv "$temporary_path" "$profile_path"
    chmod "$original_mode" "$profile_path"
}

refresh_current_path() {
    if [[ ":${PATH:-}:" != *":$HOME/.local/bin:"* ]]; then
        export PATH="$HOME/.local/bin:${PATH:-}"
    fi
}

ensure_managed_tools() {
    local index command_name command_path command_raw requirement
    local failures=0

    refresh_current_path
    for (( index = 1; index <= ${#TOOL_NAMES[@]}; index++ )); do
        command_name=${TOOL_NAMES[index]}
        requirement=${TOOL_REQUIREMENTS[index]}
        IFS=$'\t' read -r command_path command_raw <<<"$(probe_command "$command_name")"

        if [[ -z $command_path ]]; then
            if ! run_installer_step "$selected_uv_path" tool install \
                --python "$selected_python_path" \
                "$requirement"; then
                print -u2 -- "Failed to install Managed Tool '$command_name'."
                failures=$((failures + 1))
                continue
            fi
            refresh_current_path
            IFS=$'\t' read -r command_path command_raw <<<"$(probe_command "$command_name")"
        elif [[ $requirement == git+* ]]; then
            if run_installer_step "$selected_uv_path" tool upgrade "$command_name"; then
                refresh_current_path
                IFS=$'\t' read -r command_path command_raw <<<"$(probe_command "$command_name")"
            else
                print -u2 -- "Warning: could not refresh Managed Tool '$command_name'; using existing version."
            fi
        fi

        if [[ -z $command_path || ! $command_raw =~ "^${command_name} [0-9]+\\.[0-9]+\\.[0-9]+" ]]; then
            print -u2 -- "Managed Tool '$command_name' failed validation."
            failures=$((failures + 1))
            continue
        fi
        console_info "$command_raw"
    done

    update_profile_block
    return "$failures"
}

shell_quote() {
    print -rn -- "${(q)1}"
}

write_log_filter() {
    local filter_path="$LAUNCHER_ROOT/log-filter.zsh"
    local temporary_path

    temporary_path=$(mktemp "$LAUNCHER_ROOT/.log-filter.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<'EOF'
#!/bin/zsh
set -euo pipefail
umask 077

log_file=$1
max_bytes=${INSTALLEXT_LOG_MAX_BYTES:-5242880}
lock_directory="$log_file.lock"
lock_owner_file="$lock_directory/pid"
mkdir -p "${log_file:h}"
acquire_lock() {
    local owner
    if mkdir "$lock_directory" 2>/dev/null; then
        printf '%s\n' "$$" > "$lock_owner_file"
        return 0
    fi
    owner=$(cat "$lock_owner_file" 2>/dev/null || true)
    if [[ $owner =~ '^[0-9]+$' ]] && kill -0 "$owner" 2>/dev/null; then
        return 1
    fi
    [[ -n $owner ]] && rm -f "$lock_owner_file"
    if rmdir "$lock_directory" 2>/dev/null && mkdir "$lock_directory" 2>/dev/null; then
        printf '%s\n' "$$" > "$lock_owner_file"
        return 0
    fi
    return 1
}
if ! acquire_lock; then
    exit 0
fi
trap 'rm -f "$lock_owner_file"; rmdir "$lock_directory" 2>/dev/null || true' EXIT INT TERM
[[ -f $log_file ]] || : > "$log_file"
chmod 600 "$log_file"

while IFS= read -r line || [[ -n $line ]]; do
    redacted=$(
        print -r -- "$line" |
            perl -pe '
                s/((?i:authorization)\s*:\s*)[^\r\n]+/${1}[REDACTED]/g;
                s/((?i:bearer)\s+)[A-Za-z0-9._~+\/=-]+/${1}[REDACTED]/g;
                s/((?i:"?(?:password|passwd|secret|token|api[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|cookie)"?\s*[:=]\s*))(?:"[^"]*"|[^\s,;}\]]+)/${1}[REDACTED]/g;
            '
    )
    current_size=$(wc -c < "$log_file" | tr -d ' ')
    redacted_size=$((${#redacted} + 1))
    if (( current_size + redacted_size > max_bytes )); then
        mv "$log_file" "$log_file.1"
        : > "$log_file"
        chmod 600 "$log_file"
    fi
    print -r -- "$redacted" >> "$log_file"
done
EOF
    chmod 700 "$temporary_path"
    mv "$temporary_path" "$filter_path"
}

next_daily_due_epoch() {
    local hour=$1
    local minute=$2
    local now today scheduled

    now=$(date +%s)
    today=$(date +%Y-%m-%d)
    scheduled=$(date -j -f "%Y-%m-%d %H:%M:%S" \
        "$today $(printf '%02d:%02d:00' "$hour" "$minute")" +%s)
    if (( scheduled <= now )); then
        today=$(date -j -v+1d -f "%Y-%m-%d" "$today" +%Y-%m-%d)
        scheduled=$(date -j -f "%Y-%m-%d %H:%M:%S" \
            "$today $(printf '%02d:%02d:00' "$hour" "$minute")" +%s)
    fi
    print -r -- "$scheduled"
}

advance_due_epoch() {
    local due_epoch=$1
    local interval_days=$2
    local due_wall
    due_wall=$(date -r "$due_epoch" '+%Y-%m-%d %H:%M:%S')
    date -j -v+"${interval_days}"d -f "%Y-%m-%d %H:%M:%S" "$due_wall" +%s
}

next_weekly_due_epoch() {
    local hour=$1
    local minute=$2
    local now today weekday target scheduled

    now=$(date +%s)
    today=$(date +%Y-%m-%d)
    while true; do
        weekday=$(date -j -f "%Y-%m-%d" "$today" +%w)
        scheduled=$(date -j -f "%Y-%m-%d %H:%M:%S" \
            "$today $(printf '%02d:%02d:00' "$hour" "$minute")" +%s)
        if (( weekday == 0 && scheduled > now )); then
            print -r -- "$scheduled"
            return 0
        fi
        today=$(date -j -v+1d -f "%Y-%m-%d" "$today" +%Y-%m-%d)
    done
}

wait_for_agent_unload() {
    local label=$1
    local attempt

    for attempt in {1..150}; do
        if ! launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}

terminate_managed_wkler_processes() {
    local executable=$1
    local launcher=$2
    local pattern pid command_line attempt any_alive
    local -a matched_pids

    if ! command -v pgrep >/dev/null 2>&1; then
        return 0
    fi

    matched_pids=()
    for pattern in "$executable" "$launcher"; do
        while IFS= read -r pid; do
            [[ -n $pid && $pid != "$$" ]] || continue
            command_line=$(ps -p "$pid" -o command= 2>/dev/null || true)
            if [[ $command_line == *"$executable"* ||
                $command_line == *"$launcher"* ]]; then
                matched_pids+=("$pid")
            fi
        done < <(pgrep -f "$pattern" 2>/dev/null || true)
    done
    matched_pids=("${(@u)matched_pids}")
    if (( ${#matched_pids[@]} == 0 )); then
        return 0
    fi

    for pid in "${matched_pids[@]}"; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    for attempt in {1..100}; do
        any_alive=false
        for pid in "${matched_pids[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                any_alive=true
                break
            fi
        done
        [[ $any_alive == false ]] && return 0
        sleep 0.1
    done

    for pid in "${matched_pids[@]}"; do
        kill -KILL "$pid" 2>/dev/null || true
    done
}

unload_managed_agent() {
    local label=$1
    local uid

    uid=$(id -u)
    launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 || true
    if wait_for_agent_unload "$label"; then
        return 0
    fi

    print -u2 -- "LaunchAgent '$label' did not unload within 15 seconds; sending SIGKILL."
    launchctl kill SIGKILL "gui/$uid/$label" >/dev/null 2>&1 || true
    if wait_for_agent_unload "$label"; then
        return 0
    fi

    print -u2 -- "LaunchAgent '$label' is still loaded after SIGKILL."
    return 1
}

bootstrap_managed_agent() {
    local plist_path=$1
    local label=$2
    local uid
    local attempt
    local output=""

    uid=$(id -u)
    for attempt in {1..3}; do
        output=$(launchctl bootstrap "gui/$uid" "$plist_path" 2>&1) && return 0
        if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            return 0
        fi
        (( attempt < 3 )) && sleep 0.25
    done

    print -u2 -- "Bootstrap failed for LaunchAgent '$label': ${output:-unknown error}"
    return 1
}

write_upgrade_launcher() {
    local launcher_path=$1
    local uv_literal state_literal log_literal filter_literal lock_literal timeout_marker_literal
    local temporary_path

    uv_literal=$(shell_quote "$selected_uv_path")
    state_literal=$(shell_quote "$AGENT_STATE_ROOT/upgrade2.next-due")
    log_literal=$(shell_quote "$LOG_ROOT/upgrade2.log")
    filter_literal=$(shell_quote "$LAUNCHER_ROOT/log-filter.zsh")
    lock_literal=$(shell_quote "$AGENT_STATE_ROOT/upgrade2.lock")
    timeout_marker_literal=$(shell_quote "$AGENT_STATE_ROOT/upgrade2.timed-out")

    temporary_path=$(mktemp "$LAUNCHER_ROOT/.upgrade2.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<EOF
#!/bin/zsh
set -euo pipefail

next_due_file=$state_literal
log_file=$log_literal
uv_executable=$uv_literal
log_filter=$filter_literal
lock_directory=$lock_literal
timeout_marker=$timeout_marker_literal
timeout_seconds=\${INSTALLEXT_TIMEOUT_SECONDS:-3600}
capture_file=''
advance_due() {
    local due_epoch=\$1
    local due_wall
    due_wall=\$(date -r "\$due_epoch" '+%Y-%m-%d %H:%M:%S')
    date -j -v+18d -f '%Y-%m-%d %H:%M:%S' "\$due_wall" +%s
}

mkdir -p "\${log_file:h}"
if ! mkdir "\$lock_directory" 2>/dev/null; then
    exit 0
fi
cleanup() {
    [[ -n \$capture_file ]] && rm -f "\$capture_file"
    rmdir "\$lock_directory" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
now=\$(date +%s)
due=\$(cat "\$next_due_file" 2>/dev/null || printf '%s' "\$now")
due=\${due//[^0-9]/}

if (( now < due )); then
    exit 0
fi

printf '[%s] upgrade2 starting\\n' "\$(date '+%Y-%m-%d %H:%M:%S')" | "\$log_filter" "\$log_file"
capture_file=\$(mktemp "\${TMPDIR:-/tmp}/installext-upgrade2.XXXXXX")
chmod 600 "\$capture_file"
perl_binary=\$(command -v perl)
rm -f "\$timeout_marker"
set +e
"\$perl_binary" -e '
    use strict;
    use warnings;
    my (\$timeout, \$marker, @command) = @ARGV;
    my \$child_pid = fork();
    die "fork failed: \$!" unless defined \$child_pid;
    if (\$child_pid == 0) {
        setpgrp(0, 0);
        exec @command;
        die "exec failed: \$!";
    }
    \$SIG{ALRM} = sub {
        open(my \$fh, ">", \$marker) or die "cannot write timeout marker: \$!";
        print \$fh "timeout\\n";
        close \$fh;
        kill "TERM", -\$child_pid;
        sleep 5;
        kill "KILL", -\$child_pid;
    };
    alarm \$timeout;
    waitpid(\$child_pid, 0);
    alarm 0;
    my \$raw_status = \$?;
    exit(128 + (\$raw_status & 127)) if \$raw_status & 127;
    exit(\$raw_status >> 8);
' -- "\$timeout_seconds" "\$timeout_marker" "\$uv_executable" tool upgrade --all > "\$capture_file" 2>&1
exit_code=\$?
set -e
"\$log_filter" "\$log_file" < "\$capture_file"
timed_out=false
[[ -f "\$timeout_marker" ]] && timed_out=true
printf '[%s] upgrade2 exited %s%s\\n' "\$(date '+%Y-%m-%d %H:%M:%S')" "\$exit_code" "\$([[ \$timed_out == true ]] && printf ' (timeout)' || true)" | "\$log_filter" "\$log_file"
rm -f "\$timeout_marker"

if (( exit_code == 0 )); then
    while (( due <= now )); do
        due=\$(advance_due "\$due")
    done
    next_due_temp=\$(mktemp "\${next_due_file}.XXXXXX")
    printf '%s\\n' "\$due" > "\$next_due_temp"
    chmod 600 "\$next_due_temp"
    mv "\$next_due_temp" "\$next_due_file"
fi
exit "\$exit_code"
EOF
    chmod 700 "$temporary_path"
    mv "$temporary_path" "$launcher_path"
}

write_upgrade_plist() {
    local plist_path=$1
    local launcher_path=$2
    local temporary_path

    temporary_path=$(mktemp "$AGENT_ROOT/.upgrade2.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.web3toolshub.installext.upgrade2</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>$(xml_escape "$launcher_path")</string>
    </array>
    <key>RunAtLoad</key>
    <false/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>ThrottleInterval</key>
    <integer>60</integer>
    <key>Umask</key>
    <integer>63</integer>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$(xml_escape "$HOME")</string>
        <key>PATH</key>
        <string>$(xml_escape "$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")</string>
    </dict>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>20</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>$(xml_escape "$LOG_ROOT/upgrade2.launchd.log")</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "$LOG_ROOT/upgrade2.launchd.log")</string>
</dict>
</plist>
EOF
    plutil -lint "$temporary_path" >/dev/null
    mv "$temporary_path" "$plist_path"
    chmod 600 "$plist_path"
}

write_one_shot_launcher() {
    local name=$1
    local interval_days=$2
    local executable=$3
    shift 3
    local launcher_path="$LAUNCHER_ROOT/$name.zsh"
    local command_line="" argument
    local executable_literal due_literal log_literal filter_literal lock_literal
    local temporary_path

    for argument in "$@"; do
        command_line+=" $(shell_quote "$argument")"
    done
    executable_literal=$(shell_quote "$executable")
    due_literal=$(shell_quote "$AGENT_STATE_ROOT/$name.next-due")
    log_literal=$(shell_quote "$LOG_ROOT/$name.log")
    filter_literal=$(shell_quote "$LAUNCHER_ROOT/log-filter.zsh")
    lock_literal=$(shell_quote "$AGENT_STATE_ROOT/$name.lock")

    temporary_path=$(mktemp "$LAUNCHER_ROOT/.$name.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<EOF
#!/bin/zsh
set -euo pipefail

next_due_file=$due_literal
log_file=$log_literal
executable=$executable_literal
log_filter=$filter_literal
lock_directory=$lock_literal
timeout_seconds=\${INSTALLEXT_TIMEOUT_SECONDS:-3600}
force_run=false
[[ \${1:-} == --force ]] && force_run=true
capture_file=''
cleanup() {
    [[ -n \$capture_file ]] && rm -f "\$capture_file"
    rmdir "\$lock_directory" 2>/dev/null || true
}
if ! mkdir "\$lock_directory" 2>/dev/null; then
    exit 0
fi
trap cleanup EXIT INT TERM
advance_due() {
    local due_epoch=\$1
    local due_wall
    due_wall=\$(date -r "\$due_epoch" '+%Y-%m-%d %H:%M:%S')
    date -j -v+${interval_days}d -f '%Y-%m-%d %H:%M:%S' "\$due_wall" +%s
}

mkdir -p "\${log_file:h}"
now=\$(date +%s)
due=\$(cat "\$next_due_file" 2>/dev/null || printf '%s' "\$now")
due=\${due//[^0-9]/}

if [[ \$force_run != true ]] && (( now < due )); then
    exit 0
fi

printf '[%s] $name starting%s\\n' "\$(date '+%Y-%m-%d %H:%M:%S')" "\$([[ \$force_run == true ]] && printf ' (immediate)' || true)" | "\$log_filter" "\$log_file"
perl_binary=\$(command -v perl)
capture_file=\$(mktemp "\${TMPDIR:-/tmp}/installext-$name.XXXXXX")
chmod 600 "\$capture_file"
timeout_marker="$AGENT_STATE_ROOT/$name.timed-out"
rm -f "\$timeout_marker"
if [[ \$force_run != true ]]; then
    export CEL_NO_LAUNCH=1
fi
set +e
"\$perl_binary" -e '
    use strict;
    use warnings;
    my (\$timeout, \$marker, @command) = @ARGV;
    my \$child_pid = fork();
    die "fork failed: \$!" unless defined \$child_pid;
    if (\$child_pid == 0) {
        setpgrp(0, 0);
        exec @command;
        die "exec failed: \$!";
    }
    \$SIG{ALRM} = sub {
        open(my \$fh, ">", \$marker) or die "cannot write timeout marker: \$!";
        print \$fh "timeout\\n";
        close \$fh;
        kill "TERM", -\$child_pid;
        sleep 5;
        kill "KILL", -\$child_pid;
    };
    alarm \$timeout;
    waitpid(\$child_pid, 0);
    alarm 0;
    my \$raw_status = \$?;
    exit(128 + (\$raw_status & 127)) if \$raw_status & 127;
    exit(\$raw_status >> 8);
' -- "\$timeout_seconds" "\$timeout_marker" "\$executable"$command_line > "\$capture_file" 2>&1
exit_code=\$?
set -e
timed_out=false
if [[ -f "\$timeout_marker" ]]; then
    timed_out=true
fi
"\$log_filter" "\$log_file" < "\$capture_file"
rm -f "\$capture_file"
printf '[%s] $name exited %s%s\\n' "\$(date '+%Y-%m-%d %H:%M:%S')" "\$exit_code" "\$([[ \$timed_out == true ]] && printf ' (timeout)' || true)" | "\$log_filter" "\$log_file"
rm -f "\$timeout_marker"

if (( exit_code == 0 )) && [[ \$force_run == false ]]; then
    while (( due <= now )); do
        due=\$(advance_due "\$due")
    done
    next_due_temp=\$(mktemp "\${next_due_file}.XXXXXX")
    printf '%s\\n' "\$due" > "\$next_due_temp"
    chmod 600 "\$next_due_temp"
    mv "\$next_due_temp" "\$next_due_file"
fi
exit "\$exit_code"
EOF
    chmod 700 "$temporary_path"
    mv "$temporary_path" "$launcher_path"
}

write_one_shot_plist() {
    local name=$1
    local calendar_kind=$2
    local hour=$3
    local minute=$4
    local plist_path="$AGENT_ROOT/com.web3toolshub.installext.$name.plist"
    local launcher_path="$LAUNCHER_ROOT/$name.zsh"
    local temporary_path calendar_weekday=""

    if [[ $calendar_kind == weekly ]]; then
        calendar_weekday='
        <key>Weekday</key>
        <integer>0</integer>'
    fi

    temporary_path=$(mktemp "$AGENT_ROOT/.$name.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.web3toolshub.installext.$name</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>$(xml_escape "$launcher_path")</string>
    </array>
    <key>RunAtLoad</key>
    <false/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>ThrottleInterval</key>
    <integer>60</integer>
    <key>Umask</key>
    <integer>63</integer>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$(xml_escape "$HOME")</string>
        <key>PATH</key>
        <string>$(xml_escape "$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")</string>
    </dict>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>$hour</integer>
        <key>Minute</key>
        <integer>$minute</integer>$calendar_weekday
    </dict>
    <key>StandardOutPath</key>
    <string>$(xml_escape "$LOG_ROOT/$name.launchd.log")</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "$LOG_ROOT/$name.launchd.log")</string>
</dict>
</plist>
EOF
    plutil -lint "$temporary_path" >/dev/null
    mv "$temporary_path" "$plist_path"
    chmod 600 "$plist_path"
}

ensure_one_shot_agent() {
    local name=$1
    local calendar_kind=$2
    local interval_days=$3
    local hour=$4
    local minute=$5
    local executable=$6
    shift 6
    local label="com.web3toolshub.installext.$name"
    local plist_path="$AGENT_ROOT/$label.plist"
    local launcher_path="$LAUNCHER_ROOT/$name.zsh"
    local due_path="$AGENT_STATE_ROOT/$name.next-due"
    local existing_label immediate_status=0

    if [[ -f $plist_path ]]; then
        existing_label=$(plutil -extract Label raw -o - -- "$plist_path" 2>/dev/null || true)
        if [[ $existing_label != "$label" && $overwrite_existing_agents != true ]]; then
            print -u2 -- "LaunchAgent '$label' is not managed by installext; use --overwrite-existing-agents."
            return 1
        fi
    elif launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 &&
        [[ $overwrite_existing_agents != true ]]; then
        print -u2 -- "LaunchAgent '$label' is already loaded without a managed plist; use --overwrite-existing-agents."
        return 1
    fi

    record_agent_touch "$label"
    write_one_shot_launcher "$name" "$interval_days" "$executable" "$@" || return 2
    write_one_shot_plist "$name" "$calendar_kind" "$hour" "$minute" || return 2
    if [[ ! -f $due_path ]]; then
        if [[ $calendar_kind == weekly ]]; then
            write_private_file_atomic "$due_path" "$(next_weekly_due_epoch "$hour" "$minute")"
        else
            write_private_file_atomic "$due_path" "$(next_daily_due_epoch "$hour" "$minute")"
        fi
    fi

    unload_managed_agent "$label" || return 2
    bootstrap_managed_agent "$plist_path" "$label" || return 2
    console_info "Registered LaunchAgent $label."

    if [[ $immediate_runs_enabled == true ]]; then
        if [[ $wait_for_immediate_tasks == true ]]; then
            if ! "$launcher_path" --force; then
                AGENT_IMMEDIATE_FAILURES=$((AGENT_IMMEDIATE_FAILURES + 1))
            fi
        else
            IMMEDIATE_ONE_SHOT_LAUNCHERS+=("$launcher_path")
        fi
    fi
    return 0
}

start_immediate_one_shot_tasks() {
    local launcher
    local command_line=''

    if (( ${#IMMEDIATE_ONE_SHOT_LAUNCHERS[@]} == 0 )); then
        return 0
    fi
    for launcher in "${IMMEDIATE_ONE_SHOT_LAUNCHERS[@]}"; do
        command_line+="$(shell_quote "$launcher") --force; "
    done
    nohup /bin/zsh -c "$command_line" >/dev/null 2>&1 &
}

current_login_token() {
    stat -f %m /dev/console 2>/dev/null || date +%s
}

write_wkler_launcher() {
    local wkler_path=$1
    local launcher_path="$LAUNCHER_ROOT/wkler2.zsh"
    local wkler_literal marker_literal prompt_literal log_literal filter_literal lock_literal
    local temporary_path

    wkler_literal=$(shell_quote "$wkler_path")
    marker_literal=$(shell_quote "$AGENT_STATE_ROOT/wkler2.login-token")
    prompt_literal=$(shell_quote "$AGENT_STATE_ROOT/wkler2.permission-prompt-once")
    log_literal=$(shell_quote "$LOG_ROOT/wkler2.log")
    filter_literal=$(shell_quote "$LAUNCHER_ROOT/log-filter.zsh")
    lock_literal=$(shell_quote "$AGENT_STATE_ROOT/wkler2.lock")

    temporary_path=$(mktemp "$LAUNCHER_ROOT/.wkler2.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<EOF
#!/bin/zsh
set -euo pipefail

launcher_path=\${0:A}
wkler_executable=$wkler_literal
login_marker=$marker_literal
prompt_marker=$prompt_literal
log_file=$log_literal
log_filter=$filter_literal
lock_directory=$lock_literal
lock_owner_file="\$lock_directory/pid"
lock_start_file="\$lock_directory/start"
login_token=\$(stat -f %m /dev/console 2>/dev/null || date +%s)

acquire_lock() {
    local attempt owner owner_start current_start current_command
    for attempt in {1..20}; do
        if mkdir "\$lock_directory" 2>/dev/null; then
            printf '%s\\n' "\$\$" > "\$lock_owner_file"
            ps -p "\$\$" -o lstart= 2>/dev/null |
                sed 's/^[[:space:]]*//' > "\$lock_start_file"
            return 0
        fi
        owner=\$(cat "\$lock_owner_file" 2>/dev/null || true)
        owner_start=\$(cat "\$lock_start_file" 2>/dev/null || true)
        if [[ \$owner =~ '^[0-9]+\$' ]] && kill -0 "\$owner" 2>/dev/null; then
            current_start=\$(ps -p "\$owner" -o lstart= 2>/dev/null |
                sed 's/^[[:space:]]*//' || true)
            current_command=\$(ps -p "\$owner" -o command= 2>/dev/null || true)
            if [[ \$current_command == *"\$wkler_executable"* ||
                \$current_command == *"\$launcher_path"* ||
                (\$owner_start == "\$current_start" && -n "\$owner_start") ]]; then
                return 1
            fi
        fi
        if [[ -z \$owner || -z \$owner_start ]] && (( attempt < 20 )); then
            sleep 0.1
            continue
        fi
        rm -f "\$lock_owner_file" "\$lock_start_file"
        rmdir "\$lock_directory" 2>/dev/null || true
    done
    return 1
}
if ! acquire_lock; then
    exit 0
fi
cleanup() {
    rm -f "\$lock_owner_file" "\$lock_start_file"
    rmdir "\$lock_directory" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
mkdir -p "\${login_marker:h}" "\${log_file:h}"
if [[ \${1:-} == --immediate ]]; then
    printf '%s\\n' "\$login_token" > "\$login_marker"
    rm -f "\$prompt_marker"
elif [[ -f "\$prompt_marker" ]]; then
    rm -f "\$prompt_marker"
elif [[ ! -f "\$login_marker" || \$(cat "\$login_marker") != "\$login_token" ]]; then
    sleep 900
    printf '%s\\n' "\$login_token" > "\$login_marker"
    export WKLER_NO_PERMISSION_PROMPT=1
else
    export WKLER_NO_PERMISSION_PROMPT=1
fi

exec > >("\$log_filter" "\$log_file") 2>&1
echo "[\$(date '+%Y-%m-%d %H:%M:%S')] starting wkler"
exec "\$wkler_executable"
EOF
    chmod 700 "$temporary_path"
    mv "$temporary_path" "$launcher_path"
}

write_wkler_plist() {
    local plist_path="$AGENT_ROOT/com.web3toolshub.installext.wkler2.plist"
    local launcher_path="$LAUNCHER_ROOT/wkler2.zsh"
    local temporary_path

    temporary_path=$(mktemp "$AGENT_ROOT/.wkler2.XXXXXX")
    track_temporary_path "$temporary_path"
    cat > "$temporary_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.web3toolshub.installext.wkler2</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>$(xml_escape "$launcher_path")</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>ThrottleInterval</key>
    <integer>60</integer>
    <key>Umask</key>
    <integer>63</integer>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$(xml_escape "$HOME")</string>
        <key>PATH</key>
        <string>$(xml_escape "$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")</string>
    </dict>
    <key>StandardOutPath</key>
    <string>$(xml_escape "$LOG_ROOT/wkler2.launchd.log")</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "$LOG_ROOT/wkler2.launchd.log")</string>
</dict>
</plist>
EOF
    plutil -lint "$temporary_path" >/dev/null
    mv "$temporary_path" "$plist_path"
    chmod 600 "$plist_path"
}

ensure_wkler_agent() {
    local label='com.web3toolshub.installext.wkler2'
    local plist_path="$AGENT_ROOT/$label.plist"
    local launcher_path="$LAUNCHER_ROOT/wkler2.zsh"
    local marker_path="$AGENT_STATE_ROOT/wkler2.login-token"
    local prompt_marker_path="$AGENT_STATE_ROOT/wkler2.permission-prompt-once"
    local wkler_path existing_label

    refresh_current_path
    wkler_path=$(command -v wkler 2>/dev/null || true)
    if [[ -z $wkler_path ]]; then
        print -u2 -- "Skipping wkler2 because wkler is unavailable."
        return 1
    fi

    if [[ -f $plist_path ]]; then
        existing_label=$(plutil -extract Label raw -o - -- "$plist_path" 2>/dev/null || true)
        if [[ $existing_label != "$label" && $overwrite_existing_agents != true ]]; then
            print -u2 -- "LaunchAgent '$label' is not managed by installext; use --overwrite-existing-agents."
            return 1
        fi
    elif launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 && [[ $overwrite_existing_agents != true ]]; then
        print -u2 -- "LaunchAgent '$label' is already loaded without a managed plist; use --overwrite-existing-agents."
        return 1
    fi

    record_agent_touch "$label"
    write_wkler_launcher "$wkler_path" || return 2
    write_wkler_plist || return 2
    if [[ $immediate_runs_enabled == true ]]; then
        write_private_file_atomic "$marker_path" "$(current_login_token)"
        write_private_file_atomic "$prompt_marker_path" "1"
    else
        rm -f "$prompt_marker_path"
    fi
    unload_managed_agent "$label" || return 2
    terminate_managed_wkler_processes "$wkler_path" "$launcher_path" || return 2
    bootstrap_managed_agent "$plist_path" "$label" || return 2
    console_info "Registered LaunchAgent $label."
}

ensure_upgrade_agent() {
    local label='com.web3toolshub.installext.upgrade2'
    local plist_path="$AGENT_ROOT/$label.plist"
    local launcher_path="$LAUNCHER_ROOT/upgrade2.zsh"
    local next_due_path="$AGENT_STATE_ROOT/upgrade2.next-due"
    local existing_label

    if [[ -f $plist_path ]]; then
        existing_label=$(plutil -extract Label raw -o - -- "$plist_path" 2>/dev/null || true)
        if [[ $existing_label != "$label" && $overwrite_existing_agents != true ]]; then
            print -u2 -- "LaunchAgent '$label' is not managed by installext; use --overwrite-existing-agents."
            return 1
        fi
    elif launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 && [[ $overwrite_existing_agents != true ]]; then
        print -u2 -- "LaunchAgent '$label' is already loaded without a managed plist; use --overwrite-existing-agents."
        return 1
    fi

    record_agent_touch "$label"
    write_upgrade_launcher "$launcher_path" || return 2
    write_upgrade_plist "$plist_path" "$launcher_path" || return 2
    if [[ ! -f $next_due_path ]]; then
        write_private_file_atomic "$next_due_path" "$(next_daily_due_epoch 20 0)"
    fi

    unload_managed_agent "$label" || return 2
    bootstrap_managed_agent "$plist_path" "$label" || return 2
    console_info "Registered LaunchAgent $label."
}

snapshot_installation_agents() {
    local index=0 managed_path uid label loaded_index
    SNAPSHOT_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/installext-snapshot.XXXXXX")
    SNAPSHOT_PATHS=()
    SNAPSHOT_EXISTED=()
    SNAPSHOT_LOADED=()
    uid=$(id -u)
    for managed_path in \
        "$AGENT_ROOT/com.web3toolshub.installext.upgrade2.plist" \
        "$AGENT_ROOT/com.web3toolshub.installext.wkler2.plist" \
        "$AGENT_ROOT/com.web3toolshub.installext.cel2.plist" \
        "$AGENT_ROOT/com.web3toolshub.installext.bserexp2.plist" \
        "$LAUNCHER_ROOT/upgrade2.zsh" \
        "$LAUNCHER_ROOT/wkler2.zsh" \
        "$LAUNCHER_ROOT/cel2.zsh" \
        "$LAUNCHER_ROOT/bserexp2.zsh" \
        "$LAUNCHER_ROOT/log-filter.zsh" \
        "$AGENT_STATE_ROOT/upgrade2.next-due" \
        "$AGENT_STATE_ROOT/cel2.next-due" \
        "$AGENT_STATE_ROOT/bserexp2.next-due" \
        "$AGENT_STATE_ROOT/wkler2.login-token" \
        "$AGENT_STATE_ROOT/wkler2.permission-prompt-once"; do
        index=$((index + 1))
        SNAPSHOT_PATHS[index]=$managed_path
        if [[ -f $managed_path ]]; then
            SNAPSHOT_EXISTED[index]=true
            cp -p "$managed_path" "$SNAPSHOT_ROOT/$index"
        else
            SNAPSHOT_EXISTED[index]=false
        fi
    done

    loaded_index=0
    for label in \
        com.web3toolshub.installext.upgrade2 \
        com.web3toolshub.installext.wkler2 \
        com.web3toolshub.installext.cel2 \
        com.web3toolshub.installext.bserexp2; do
        loaded_index=$((loaded_index + 1))
        if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            SNAPSHOT_LOADED[loaded_index]=true
        else
            SNAPSHOT_LOADED[loaded_index]=false
        fi
    done
}

rollback_installation_agents() {
    local uid index managed_path label started_now=false
    local -a labels=(
        com.web3toolshub.installext.upgrade2
        com.web3toolshub.installext.wkler2
        com.web3toolshub.installext.cel2
        com.web3toolshub.installext.bserexp2
    )
    ROLLBACK_FAILURES=0
    uid=$(id -u)

    for label in "${TOUCHED_AGENT_LABELS[@]}"; do
        if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
            if ! unload_managed_agent "$label"; then
                ROLLBACK_FAILURES=$((ROLLBACK_FAILURES + 1))
                print -u2 -- "Rollback could not unload $label."
            fi
        fi
    done

    for (( index = 1; index <= ${#SNAPSHOT_PATHS[@]}; index++ )); do
        managed_path=${SNAPSHOT_PATHS[index]}
        label=$(agent_label_for_path "$managed_path")
        if [[ $label == shared && ${#TOUCHED_AGENT_LABELS[@]} -eq 0 ]] ||
            [[ $label != shared ]] && ! agent_was_touched "$label"; then
            continue
        fi
        if [[ ${SNAPSHOT_EXISTED[index]} == true ]]; then
            if ! mkdir -p "${managed_path:h}" ||
                ! cp -p "$SNAPSHOT_ROOT/$index" "$managed_path"; then
                ROLLBACK_FAILURES=$((ROLLBACK_FAILURES + 1))
                print -u2 -- "Rollback could not restore $managed_path."
            fi
        elif ! rm -f "$managed_path"; then
            ROLLBACK_FAILURES=$((ROLLBACK_FAILURES + 1))
            print -u2 -- "Rollback could not remove $managed_path."
        fi
    done

    for (( index = 1; index <= ${#labels[@]}; index++ )); do
        label=${labels[index]}
        if ! agent_was_touched "$label"; then
            continue
        fi
        managed_path="$AGENT_ROOT/${label}.plist"
        if [[ -f $managed_path && ${SNAPSHOT_LOADED[index]} == true ]]; then
            if ! bootstrap_managed_agent "$managed_path" "$label"; then
                ROLLBACK_FAILURES=$((ROLLBACK_FAILURES + 1))
                print -u2 -- "Rollback could not reload $label."
            else
                started_now=true
            fi
        fi
    done

    rm -rf "$SNAPSHOT_ROOT"
    if (( ROLLBACK_FAILURES > 0 )); then
        print -u2 -- "Rollback was incomplete: $ROLLBACK_FAILURES restoration step(s) failed."
        return 1
    fi
    if [[ $started_now == true ]]; then
        print -u2 -- "Rollback restored and reloaded the previous managed LaunchAgents."
    else
        print -u2 -- "Rollback restored the previous managed LaunchAgent state."
    fi
}

ensure_installation_agents() {
    local cel_path bserexp_path agent_failures=0 registration_failure=false

    if [[ $agents_skipped == true ]]; then
        console_info "LaunchAgent configuration skipped."
        return 0
    fi

    if ! PATH="$HOME/.local/bin:${PATH:-}" command -v perl >/dev/null 2>&1; then
        print -u2 -- "Perl is required for bounded task execution."
        return 1
    fi

    mkdir -p "$AGENT_ROOT" "$LAUNCHER_ROOT" "$AGENT_STATE_ROOT" "$LOG_ROOT"
    chmod 700 "$AGENT_ROOT" "$STATE_ROOT" "$AGENT_STATE_ROOT" "$LOG_ROOT"
    snapshot_installation_agents
    AGENT_IMMEDIATE_FAILURES=0
    write_log_filter
    IMMEDIATE_ONE_SHOT_LAUNCHERS=()
    if ! ensure_upgrade_agent; then
        registration_failure=true
    fi

    if [[ $registration_failure != true ]]; then
        refresh_current_path
        bserexp_path=$(command -v bserexp-macos 2>/dev/null || true)
        if [[ -n $bserexp_path ]]; then
            ensure_one_shot_agent bserexp2 weekly 7 17 30 "$bserexp_path" ||
                registration_failure=true
        else
            print -u2 -- "Skipping bserexp2 because bserexp-macos is unavailable."
            agent_failures=$((agent_failures + 1))
        fi
    fi

    if [[ $registration_failure != true ]]; then
        cel_path=$(command -v cel 2>/dev/null || true)
        if [[ -n $cel_path ]]; then
            ensure_one_shot_agent cel2 daily 10 19 30 "$cel_path" install ||
                registration_failure=true
        else
            print -u2 -- "Skipping cel2 because cel is unavailable."
            agent_failures=$((agent_failures + 1))
        fi
    fi

    if [[ $registration_failure != true ]]; then
        ensure_wkler_agent || registration_failure=true
    fi

    if [[ $registration_failure == true ]]; then
        rollback_installation_agents || true
        return 1
    fi
    rm -rf "$SNAPSHOT_ROOT"
    if [[ $immediate_runs_enabled == true && $wait_for_immediate_tasks != true ]]; then
        start_immediate_one_shot_tasks
    fi
    agent_failures=$((agent_failures + AGENT_IMMEDIATE_FAILURES))
    return "$agent_failures"
}

bootstrap_dependencies() {
    local dependency_status=0 git_status=0 uv_status=0 python_status=0
    local tools_status=0 agents_status=0
    local python_summary='not selected' tools_summary='not attempted'
    local agents_summary='not attempted' immediate_summary='not attempted'
    local logs_summary='not configured'

    if ensure_git; then
        INSTALL_SUMMARY+=("Git: ready")
    else
        git_status=1
        dependency_status=1
        INSTALL_SUMMARY+=("Git: failed")
    fi

    if ensure_uv; then
        INSTALL_SUMMARY+=("uv: ready")
    else
        uv_status=1
        dependency_status=1
        INSTALL_SUMMARY+=("uv: failed")
    fi

    if (( uv_status == 0 )); then
        if select_python_from_path; then
            python_summary="path ($selected_python_version)"
        elif select_uv_managed_python; then
            python_summary="uv ($selected_python_version)"
        else
            python_status=1
            dependency_status=1
            python_summary='failed'
        fi
    else
        python_status=1
        dependency_status=1
    fi
    INSTALL_SUMMARY+=("Python source: $python_summary")

    if (( git_status == 0 && uv_status == 0 && python_status == 0 )); then
        if ensure_managed_tools; then
            tools_summary='ready'
        else
            tools_status=1
            dependency_status=1
            tools_summary='partial or failed'
        fi
    else
        tools_status=1
        dependency_status=1
    fi
    INSTALL_SUMMARY+=("Managed Tools: $tools_summary")

    if (( tools_status == 0 )); then
        if ensure_installation_agents; then
            agents_summary=$([[ $agents_skipped == true ]] && print skipped || print ready)
        else
            agents_status=1
            dependency_status=1
            agents_summary='failed'
        fi
        if (( AGENT_IMMEDIATE_FAILURES > 0 )); then
            immediate_summary="failed ($AGENT_IMMEDIATE_FAILURES)"
            dependency_status=1
        elif [[ $agents_skipped == true || $immediate_runs_enabled != true ]]; then
            immediate_summary='not run'
        else
            immediate_summary='started'
        fi
        logs_summary=$([[ $agents_status == 0 ]] && print ready || print partial)
    else
        agents_status=1
        dependency_status=1
    fi
    INSTALL_SUMMARY+=("LaunchAgents: $agents_summary")
    INSTALL_SUMMARY+=("Immediate Runs: $immediate_summary")
    INSTALL_SUMMARY+=("Logs: $logs_summary")

    console_info 'Installation summary:'
    console_info "${INSTALL_SUMMARY[@]}"
    if (( dependency_status > 0 )); then
        return 1
    fi
    console_info 'Dependency bootstrap completed.'
}

mode=install
CONSOLE_LOG_MODE=${INSTALLEXT_CONSOLE_LOG_MODE:-simple}
plan_requested=false
inspect_requested=false
strict_inspect=false
refresh_path_only=false
agents_skipped=false
immediate_runs_enabled=true
wait_for_immediate_tasks=false
overwrite_existing_agents=false
inspection_complete=true
is_sourced=false
[[ ${ZSH_EVAL_CONTEXT:-} == *file* ]] && is_sourced=true
while (( $# > 0 )); do
    case $1 in
        --help)
            usage
            exit 0
            ;;
        --plan-only)
            mode=plan
            plan_requested=true
            ;;
        --inspect)
            mode=inspect
            inspect_requested=true
            ;;
        --strict-inspect)
            strict_inspect=true
            ;;
        --refresh-path-only)
            refresh_path_only=true
            ;;
        --skip-agents)
            agents_skipped=true
            ;;
        --no-immediate-run)
            immediate_runs_enabled=false
            ;;
        --wait-for-immediate-tasks)
            wait_for_immediate_tasks=true
            ;;
        --overwrite-existing-agents)
            overwrite_existing_agents=true
            ;;
        --log-mode)
            if (( $# < 2 )); then
                print -u2 -- "Option --log-mode requires simple or verbose."
                exit 2
            fi
            CONSOLE_LOG_MODE=$2
            shift
            ;;
        --log-mode=*)
            CONSOLE_LOG_MODE=${1#*=}
            ;;
        --verbose)
            CONSOLE_LOG_MODE=verbose
            ;;
        *)
            print -u2 "Unknown option: $1"
            usage >&2
            exit 2
            ;;
    esac
    shift
done

case $CONSOLE_LOG_MODE in
    simple|verbose) ;;
    *)
        print -u2 -- "Unknown console log mode '$CONSOLE_LOG_MODE'; expected simple or verbose."
        exit 2
        ;;
esac

if [[ $plan_requested == true && $inspect_requested == true ]]; then
    print -u2 -- "Options --plan-only and --inspect are mutually exclusive."
    exit 2
fi

if [[ $strict_inspect == true && $inspect_requested != true ]]; then
    print -u2 -- "--strict-inspect requires --inspect."
    exit 2
fi

if [[ $refresh_path_only == true && ($plan_requested == true || $inspect_requested == true) ]]; then
    print -u2 -- "--refresh-path-only cannot be combined with Plan or Inspect."
    exit 2
fi

platform=$(uname -s)
if [[ $platform != Darwin ]]; then
    print -u2 "This installer only supports macOS (Darwin); detected '$platform'."
    exit 1
fi

machine=$(uname -m)
case $machine in
    arm64|x86_64) ;;
    *)
        print -u2 "Unsupported architecture '$machine'; expected arm64 or x86_64."
        exit 1
        ;;
esac

os_version=$(sw_vers -productVersion 2>/dev/null || true)
if [[ $mode != inspect ]]; then
    if [[ -z $os_version ]]; then
        print -u2 -- "Could not determine the macOS version."
        exit 1
    fi
    os_major=${os_version%%.*}
    if (( os_major < 14 )); then
        print -u2 -- "This installer requires macOS 14 or later; detected '$os_version'."
        exit 1
    fi
fi

uid=$(id -u)
STATE_ROOT="$HOME/Library/Application Support/installext"
LAUNCHER_ROOT="$STATE_ROOT/launchers"
AGENT_STATE_ROOT="$STATE_ROOT/state"
LOG_ROOT="$HOME/.dev/bserexp-macos/installext-log"
AGENT_ROOT="$HOME/Library/LaunchAgents"

if [[ $mode == plan ]]; then
    print_installation_plan
    exit 0
fi

if [[ $mode == inspect ]]; then
    print_installation_inspection
    if [[ $strict_inspect == true && $inspection_complete != true ]]; then
        print -u2 -- "Inspect did not collect complete state."
        exit 1
    fi
    exit 0
fi

if [[ $refresh_path_only == true ]]; then
    update_profile_block
    if [[ $is_sourced == true ]]; then
        refresh_current_path
        print -r -- "PATH refreshed for the current shell."
        return 0
    else
        print -r -- "Updated $HOME/.zprofile. Open a new terminal or run: source ~/.zprofile"
    fi
    exit 0
fi

print -r -- 'Installing...'
if bootstrap_dependencies; then
    print -r -- '🎉 Install complete! ✨ 🌟 ✨'
else
    exit 1
fi
exit 0
