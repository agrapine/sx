# A script sources this file before it uses its arguments. On macOS the script
# starts again below no_crash_reports.py, for a shell cannot clear the port itself.
if [ "$(uname -s)" = Darwin ] && [ -z "${SX_NO_CRASH_REPORTS:-}" ]; then
    export SX_NO_CRASH_REPORTS=1
    exec python3 "$(dirname "${BASH_SOURCE[0]}")/no_crash_reports.py" "$BASH" "$0" "$@"
fi
