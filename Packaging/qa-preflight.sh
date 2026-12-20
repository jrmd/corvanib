#!/bin/bash
set -euo pipefail

readonly PROCESS_NAME="Corvanib (dev)"
# macOS pgrep evaluates patterns as extended regular expressions, so escape parentheses.
readonly PROCESS_NAME_REGEX='Corvanib \(dev\)'
readonly PASTE_NOTIFICATION="com.bonusobjective.murmur.dev.qa.triggerPaste"
readonly LOG_FILE="$HOME/Library/Logs/Corvanib (dev)/corvanib.log"
readonly CRASH_DIR="$HOME/Library/Logs/DiagnosticReports"

usage() {
    cat >&2 <<EOF
Usage: $(basename "$0") <subcommand> [options]

Subcommands:
  build
      Run l10n check, swift test, and ./Packaging/dev.sh; wait up to 10s for
      "$PROCESS_NAME" to launch; print QA_START_EPOCH and DEV_PID.

  crash-check --since <epoch> [--pid <pid>]
      Verify "$PROCESS_NAME" is running (and matches --pid if supplied), and
      check DiagnosticReports and corvanib.log for new crashes since <epoch>.

  trigger-paste
      Post $PASTE_NOTIFICATION via DistributedNotificationCenter.
EOF
}

find_dev_pids() {
    pgrep -x "$PROCESS_NAME_REGEX" || true
}

cmd_build() {
    if [[ $# -ne 0 ]]; then
        echo "ERROR: 'build' does not accept arguments." >&2
        usage
        exit 2
    fi

    local root
    root="$(cd "$(dirname "$0")/.." && pwd)"
    cd "$root"

    local qa_start_epoch
    qa_start_epoch="$(date +%s)"

    python3 Packaging/l10n.py check
    swift test
    ./Packaging/dev.sh

    local dev_pid=""
    local attempt=0
    local max_attempts=20
    while (( attempt < max_attempts )); do
        dev_pid="$(find_dev_pids | head -n 1 || true)"
        if [[ -n "$dev_pid" ]]; then
            break
        fi
        attempt=$((attempt + 1))
        sleep 0.5
    done

    if [[ -z "$dev_pid" ]]; then
        echo "ERROR: '$PROCESS_NAME' did not launch within 10s." >&2
        exit 1
    fi

    echo "QA_START_EPOCH=$qa_start_epoch"
    echo "DEV_PID=$dev_pid"
}

cmd_crash_check() {
    local since_epoch=""
    local expected_pid=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --since)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --since requires a numeric Unix epoch value." >&2
                    usage
                    exit 2
                fi
                since_epoch="$2"
                shift 2
                ;;
            --since=*)
                since_epoch="${1#--since=}"
                shift
                ;;
            --pid)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: --pid requires a numeric PID value." >&2
                    usage
                    exit 2
                fi
                expected_pid="$2"
                shift 2
                ;;
            --pid=*)
                expected_pid="${1#--pid=}"
                shift
                ;;
            *)
                echo "ERROR: Unknown option for 'crash-check': $1" >&2
                usage
                exit 2
                ;;
        esac
    done

    if [[ -z "$since_epoch" ]]; then
        echo "ERROR: --since <epoch> is required." >&2
        usage
        exit 2
    fi

    if ! [[ "$since_epoch" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo "ERROR: --since must be a numeric Unix epoch (got '$since_epoch')." >&2
        exit 2
    fi

    if [[ -n "$expected_pid" ]] && ! [[ "$expected_pid" =~ ^[0-9]+$ ]]; then
        echo "ERROR: --pid must be a numeric PID (got '$expected_pid')." >&2
        exit 2
    fi

    local failed=0

    # 1. Process / PID check
    local pids_raw
    pids_raw="$(find_dev_pids)"
    local pid_list=()
    if [[ -n "$pids_raw" ]]; then
        while IFS= read -r line; do
            [[ -n "$line" ]] && pid_list+=("$line")
        done <<< "$pids_raw"
    fi

    if [[ ${#pid_list[@]} -eq 0 ]]; then
        echo "FAIL [pid]: '$PROCESS_NAME' is not running"
        failed=1
    elif [[ ${#pid_list[@]} -gt 1 ]]; then
        local joined_pids
        joined_pids="$(IFS=,; echo "${pid_list[*]}")"
        echo "FAIL [pid]: expected single '$PROCESS_NAME' process, found multiple PIDs: $joined_pids"
        failed=1
    else
        local current_pid="${pid_list[0]}"
        if [[ -n "$expected_pid" && "$current_pid" != "$expected_pid" ]]; then
            echo "FAIL [pid]: PID changed (expected $expected_pid, current $current_pid)"
            failed=1
        elif [[ -n "$expected_pid" ]]; then
            echo "PASS [pid]: '$PROCESS_NAME' running with expected PID $current_pid"
        else
            echo "PASS [pid]: '$PROCESS_NAME' running with PID $current_pid"
        fi
    fi

    # 2 & 3. DiagnosticReports and corvanib.log checks
    if ! python3 - "$since_epoch" "$CRASH_DIR" "$LOG_FILE" <<'PY'
import datetime
import fnmatch
import os
import re
import sys

since_epoch = float(sys.argv[1])
crash_dir = sys.argv[2]
log_file = sys.argv[3]

any_failed = False

# Check 2: DiagnosticReports
if not os.path.exists(crash_dir):
    print(f"PASS [diagnostic-reports]: directory does not exist ({crash_dir})")
else:
    try:
        matches = []
        for entry in os.scandir(crash_dir):
            if not entry.is_file():
                continue
            if fnmatch.fnmatch(entry.name, "Corvanib*.ips") or fnmatch.fnmatch(entry.name, "Corvanib*.crash"):
                mtime = entry.stat().st_mtime
                if mtime > since_epoch:
                    matches.append((mtime, entry.name))
        if matches:
            any_failed = True
            matches.sort()
            print(f"FAIL [diagnostic-reports]: found {len(matches)} new crash report(s) after {since_epoch}:")
            for mtime, name in matches:
                ts = datetime.datetime.fromtimestamp(mtime, tz=datetime.timezone.utc).isoformat()
                print(f"  - {name} (mtime={mtime:.3f}, utc={ts})")
        else:
            print(f"PASS [diagnostic-reports]: no new Corvanib*.ips/.crash reports in {crash_dir} after {since_epoch}")
    except OSError as exc:
        any_failed = True
        print(f"FAIL [diagnostic-reports]: unable to scan {crash_dir}: {exc}")

# Check 3: corvanib.log [crash] lines
iso_prefix_re = re.compile(
    r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)"
)

def parse_iso_epoch(raw: str):
    text = raw
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    elif re.search(r"[+-]\d{4}$", text):
        text = text[:-2] + ":" + text[-2:]
    dt = datetime.datetime.fromisoformat(text)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.timestamp()

if not os.path.exists(log_file):
    print(f"PASS [corvanib-log]: file does not exist ({log_file})")
else:
    try:
        crash_lines = []
        session_starts_seen = 0
        in_first_session_header = False
        ignored_restart_marker = None
        restart_marker = "[crash] previous session did not end cleanly ("
        with open(log_file, "r", encoding="utf-8", errors="replace") as fh:
            for lineno, line in enumerate(fh, start=1):
                m = iso_prefix_re.match(line)
                if not m:
                    continue
                try:
                    epoch = parse_iso_epoch(m.group(1))
                except ValueError:
                    continue
                if epoch < since_epoch:
                    continue
                stripped = line.rstrip("\r\n")
                if "[app] ---- session start:" in line:
                    session_starts_seen += 1
                    in_first_session_header = (session_starts_seen == 1)
                    continue
                if in_first_session_header:
                    if restart_marker in line and ignored_restart_marker is None:
                        ignored_restart_marker = (lineno, m.group(1), stripped)
                        in_first_session_header = False
                        continue
                    if "[app] " not in line:
                        in_first_session_header = False
                if "[crash]" in line:
                    crash_lines.append((lineno, m.group(1), stripped))
        if crash_lines:
            any_failed = True
            print(f"FAIL [corvanib-log]: found {len(crash_lines)} [crash] line(s) at/after {since_epoch}:")
            for lineno, ts, text in crash_lines:
                print(f"  - line {lineno} ({ts}): {text[:300]}")
            if ignored_restart_marker is not None:
                lineno, ts, _ = ignored_restart_marker
                print(f"  (ignored 1 expected dev.sh restart marker at line {lineno}, {ts})")
        elif ignored_restart_marker is not None:
            lineno, ts, _ = ignored_restart_marker
            print(f"PASS [corvanib-log]: no crash lines in {log_file} at/after {since_epoch} (ignored 1 expected dev.sh restart marker at line {lineno}, {ts})")
        else:
            print(f"PASS [corvanib-log]: no [crash] lines in {log_file} at/after {since_epoch}")
    except OSError as exc:
        any_failed = True
        print(f"FAIL [corvanib-log]: unable to read {log_file}: {exc}")

sys.exit(1 if any_failed else 0)
PY
    then
        failed=1
    fi

    if [[ "$failed" -ne 0 ]]; then
        echo "RESULT: FAIL"
        exit 1
    fi
    echo "RESULT: PASS"
}

cmd_trigger_paste() {
    if [[ $# -ne 0 ]]; then
        echo "ERROR: 'trigger-paste' does not accept arguments." >&2
        usage
        exit 2
    fi

    osascript -l JavaScript - "$PASTE_NOTIFICATION" <<'JXA'
ObjC.import("Foundation");
function run(argv) {
    var name = $(argv[0]);
    $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
        name,
        $(),
        $(),
        true
    );
}
JXA
}

main() {
    if [[ $# -lt 1 ]]; then
        usage
        exit 2
    fi

    local subcommand="$1"
    shift

    case "$subcommand" in
        build)
            cmd_build "$@"
            ;;
        crash-check)
            cmd_crash_check "$@"
            ;;
        trigger-paste)
            cmd_trigger_paste "$@"
            ;;
        -h|--help|help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown subcommand: $subcommand" >&2
            usage
            exit 2
            ;;
    esac
}

main "$@"
