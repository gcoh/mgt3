#!/usr/bin/env bash

# ─── Paths ─────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${SCRIPT_DIR}/orchestrator.conf"
LAUNCH_LIST="${SCRIPT_DIR}/launch_list.txt"
STATE_FILE="${SCRIPT_DIR}/.state/launched.log"

# ─── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

# ─── Logging ───────────────────────────────────────────────────────────────────
ts()        { date '+%Y-%m-%d %H:%M:%S'; }
log_info()  { printf "$(ts) ${CYAN}[INFO ]${NC} [%-8s] [%s] %s\n"  "${1}" "${2}" "${3}"; }
log_ok()    { printf "$(ts) ${GREEN}[OK   ]${NC} [%-8s] [%s] %s\n"  "${1}" "${2}" "${3}"; }
log_warn()  { printf "$(ts) ${YELLOW}[WARN ]${NC} [%-8s] [%s] %s\n" "${1}" "${2}" "${3}"; }
log_error() { printf "$(ts) ${RED}[ERROR]${NC} [%-8s] [%s] %s\n"   "${1}" "${2}" "${3}"; }

# ─── Bootstrap ─────────────────────────────────────────────────────────────────
[[ -f "$CONF_FILE" ]] || { echo "ERROR: config not found: $CONF_FILE"; exit 1; }
# shellcheck source=/dev/null
source "$CONF_FILE"
mkdir -p "$(dirname "$STATE_FILE")"
touch "$STATE_FILE"

# ─── Config helpers ────────────────────────────────────────────────────────────
get_scripts_dir() {
    if [[ "$1" == "LOCAL" ]]; then
        echo "${LOCAL_SCRIPTS_DIR}"
    else
        local v="${1}_SCRIPTS_DIR"
        echo "${!v}"
    fi
}

get_server_attr() {
    local v="${1}_${2}"
    echo "${!v}"
}

# ─── SSH helper ────────────────────────────────────────────────────────────────
run_ssh() {
    local server="$1"; shift
    ssh \
        -i "$(get_server_attr "$server" SSH_KEY)" \
        -o StrictHostKeyChecking=no \
        -o BatchMode=yes \
        -o ConnectTimeout=10 \
        "$(get_server_attr "$server" USER)@$(get_server_attr "$server" HOST)" \
        "$@"
}

# ─── Parse a KEY=VALUE token from a launch_list line ──────────────────────────
# Matches VALUE up to the next ,UPPERCASE_KEY= or end-of-line.
# This allows values to contain spaces (e.g. SUCCESS_TEXT=App is ready).
get_param() {
    echo "$1" | grep -oP "(?<=${2}=).*?(?=,[A-Z_]+=|$)" 2>/dev/null || true
}

# ─── State helpers ─────────────────────────────────────────────────────────────
is_launched()   { grep -qxF "$1" "$STATE_FILE" 2>/dev/null; }
mark_launched() { echo "$1" >> "$STATE_FILE"; }

# ─── Timeout/abort handler ─────────────────────────────────────────────────────
handle_timeout() {
    local server="$1" script="$2" abort="$3" reason="$4"
    if [[ "$abort" == "1" ]]; then
        log_error "$server" "$script" "${reason} — aborting all (ABORT_ON_TIMEOUT=1)"
        exit 1
    else
        log_warn  "$server" "$script" "${reason} — continuing (ABORT_ON_TIMEOUT=0)"
    fi
}

# ─── Find Java PID by pattern ──────────────────────────────────────────────────
# Polls every 2s up to 15 attempts (30s). Prints PID or empty string.
find_java_pid() {
    local server="$1" pattern="$2"
    local pid="" attempts=0
    while [[ -z "$pid" && $attempts -lt 15 ]]; do
        if [[ "$server" == "LOCAL" ]]; then
            pid=$(ps aux | grep java | grep "$pattern" | grep -v grep \
                  | awk '{print $2}' | head -1 || true)
        else
            pid=$(run_ssh "$server" \
                  "ps aux | grep java | grep '$pattern' | grep -v grep | awk '{print \$2}' | head -1" \
                  2>/dev/null || true)
        fi
        if [[ -z "$pid" ]]; then
            sleep 2
            attempts=$(( attempts + 1 ))
        fi
    done
    echo "$pid"
}

# ─── Extract --logpath value from Java process cmdline ────────────────────────
get_logpath() {
    local server="$1" pid="$2"
    if [[ "$server" == "LOCAL" ]]; then
        ps -o args= -p "$pid" 2>/dev/null \
            | grep -oP '(?<=--logpath )\S+' || true
    else
        run_ssh "$server" \
            "ps -o args= -p '$pid' 2>/dev/null | grep -oP '(?<=--logpath )\\S+'" \
            || true
    fi
}

# ─── Watch log for success string ─────────────────────────────────────────────
# Returns 0 on match, 124 on timeout, non-zero on error.
watch_log() {
    local server="$1" log_full="$2" success_text="$3" timeout_sec="$4"
    if [[ "$server" == "LOCAL" ]]; then
        timeout "$timeout_sec" \
            bash -c "tail -F '${log_full}' | grep -m1 '${success_text}'" \
            >/dev/null 2>&1
    else
        timeout "$timeout_sec" \
            ssh \
                -i "$(get_server_attr "$server" SSH_KEY)" \
                -o StrictHostKeyChecking=no \
                -o BatchMode=yes \
                -o ConnectTimeout=10 \
            "$(get_server_attr "$server" USER)@$(get_server_attr "$server" HOST)" \
            "tail -F '${log_full}' | grep -m1 '${success_text}'" \
            >/dev/null 2>&1
    fi
}

# ─── Launch one script ─────────────────────────────────────────────────────────
process_launch() {
    local server="$1"  script="$2"        wait_log="$3"
    local abort="$4"   app_pattern="$5"   success_text="$6"
    local start_time scripts_dir
    start_time=$(date +%s)
    scripts_dir=$(get_scripts_dir "$server")

    # 1. Check script exists
    log_info "$server" "$script" "Checking script..."
    local found=false
    if [[ "$server" == "LOCAL" ]]; then
        [[ -f "${scripts_dir}/${script}" ]] && found=true
    else
        if run_ssh "$server" "test -f '${scripts_dir}/${script}'" 2>/dev/null; then
            found=true
        fi
    fi

    if [[ "$found" == "false" ]]; then
        if [[ "${SKIP_MISSING_SCRIPT:-0}" == "1" ]]; then
            log_warn  "$server" "$script" "Script not found — skipping (SKIP_MISSING_SCRIPT=1)"
            return 0
        else
            log_error "$server" "$script" "Script not found — aborting (SKIP_MISSING_SCRIPT=0)"
            exit 1
        fi
    fi

    # 2. Launch
    log_info "$server" "$script" "Launching..."
    if [[ "$server" == "LOCAL" ]]; then
        nohup bash "${scripts_dir}/${script}" >/dev/null 2>&1 &
    else
        run_ssh "$server" "nohup bash '${scripts_dir}/${script}' >/dev/null 2>&1 &"
    fi

    # 3. Record in global state
    mark_launched "$script"

    # 4. No wait requested
    if [[ "$wait_log" == "0" ]]; then
        log_ok "$server" "$script" "Launched (no wait)"
        return 0
    fi

    # 5. Find Java PID
    log_info "$server" "$script" "Waiting for Java process (pattern: ${app_pattern})..."
    local pid
    pid=$(find_java_pid "$server" "$app_pattern")

    if [[ -z "$pid" ]]; then
        handle_timeout "$server" "$script" "$abort" \
            "Java process '${app_pattern}' not found after 30s"
        return 0
    fi
    log_info "$server" "$script" "Java PID: ${pid}"

    # 6. Extract --logpath
    log_info "$server" "$script" "Resolving --logpath from PID ${pid}..."
    local logpath
    logpath=$(get_logpath "$server" "$pid")

    if [[ -z "$logpath" ]]; then
        handle_timeout "$server" "$script" "$abort" \
            "--logpath not found in Java cmdline"
        return 0
    fi

    local log_full="${logpath%/}/${LOG_FILE}"
    log_info "$server" "$script" "Watching: ${log_full}"
    log_info "$server" "$script" "Expecting: \"${success_text}\" (timeout: ${LOG_TIMEOUT}s)"

    # 7. Watch log
    local rc=0
    watch_log "$server" "$log_full" "$success_text" "$LOG_TIMEOUT" || rc=$?

    # 8. Evaluate result
    local elapsed=$(( $(date +%s) - start_time ))
    if [[ $rc -eq 0 ]]; then
        log_ok "$server" "$script" "Started in ${elapsed}s"
    elif [[ $rc -eq 124 ]]; then
        handle_timeout "$server" "$script" "$abort" "Timeout after ${LOG_TIMEOUT}s"
    else
        handle_timeout "$server" "$script" "$abort" "Log watch error (rc=${rc})"
    fi
}

# ─── ALL: launch every unlaunched script on a server ──────────────────────────
process_all() {
    local server="$1"  wait_log="$2"  abort="$3"
    local app_pattern="$4"  success_text="$5"
    local scripts_dir
    scripts_dir=$(get_scripts_dir "$server")

    log_info "$server" "ALL" "Listing scripts in ${scripts_dir}..."

    local scripts=()
    if [[ "$server" == "LOCAL" ]]; then
        while IFS= read -r -d '' f; do
            scripts+=("$(basename "$f")")
        done < <(find "${scripts_dir}" -maxdepth 1 -name "*.sh" -print0 2>/dev/null | sort -z)
    else
        while IFS= read -r f; do
            [[ -n "$f" ]] && scripts+=("$f")
        done < <(run_ssh "$server" \
            "find '${scripts_dir}' -maxdepth 1 -name '*.sh' -exec basename {} \; 2>/dev/null | sort" \
            2>/dev/null || true)
    fi

    if [[ ${#scripts[@]} -eq 0 ]]; then
        log_warn "$server" "ALL" "No .sh scripts found in ${scripts_dir}"
        return 0
    fi

    for script in "${scripts[@]}"; do
        if is_launched "$script"; then
            log_info "$server" "$script" "Already launched — skipping (global dedup)"
            continue
        fi
        process_launch "$server" "$script" "$wait_log" "$abort" \
            "$app_pattern" "$success_text"
    done
}

# ─── Main ──────────────────────────────────────────────────────────────────────
main() {
    [[ -f "$LAUNCH_LIST" ]] || {
        log_error "-" "-" "Launch list not found: ${LAUNCH_LIST}"
        exit 1
    }

    log_info "-" "-" "=== mgt.sh starting ==="
    log_info "-" "-" "Config:      ${CONF_FILE}"
    log_info "-" "-" "Launch list: ${LAUNCH_LIST}"
    log_info "-" "-" "State file:  ${STATE_FILE}"

    local line_num=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_num=$(( line_num + 1 ))
        # Skip blank lines and comments
        [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue

        local server script wait_log abort app_pattern success_text
        server=$(get_param "$line" "SERVER")
        script=$(get_param "$line" "SCRIPT")
        wait_log=$(get_param "$line" "WAIT_LOG")
        abort=$(get_param "$line" "ABORT_ON_TIMEOUT")
        app_pattern=$(get_param "$line" "APP_PATTERN")
        success_text=$(get_param "$line" "SUCCESS_TEXT")

        wait_log="${wait_log:-0}"
        abort="${abort:-0}"
        success_text="${success_text:-${DEFAULT_SUCCESS_TEXT:-started successfully}}"

        if [[ -z "$server" || -z "$script" ]]; then
            log_warn "-" "-" "Line ${line_num}: missing SERVER or SCRIPT — skipping"
            continue
        fi

        echo ""
        if [[ "$script" == "ALL" ]]; then
            process_all "$server" "$wait_log" "$abort" "$app_pattern" "$success_text"
        else
            process_launch "$server" "$script" "$wait_log" "$abort" \
                "$app_pattern" "$success_text"
        fi
    done < "$LAUNCH_LIST"

    echo ""
    log_ok "-" "-" "=== All entries processed ==="
}

main "$@"
