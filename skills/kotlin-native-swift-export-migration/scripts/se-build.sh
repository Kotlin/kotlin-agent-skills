#!/usr/bin/env bash
# Run a long build (Gradle, xcodebuild, verify.sh) in the background and wait for it in ONE call; print the exit
# code and the error lines instead of the log. bash 3.2 / BSD tools.
#
# Usage:
#   se-build.sh <LOG> -- <command> [args...]   start, wait up to SE_BUILD_WAIT s (default 100), summarize
#   se-build.sh --wait <LOG>                    still running: wait again, summarize
#   se-build.sh --summarize <LOG>               summarize an existing log now
#
#   The command's output goes to <LOG>; "exit=<code>" is appended when it ends. The ANSI-stripped copy is
#   <LOG minus .log>.clean.log (grep that one). Keep SE_BUILD_WAIT ~20 s below your shell tool's timeout.
#   Exit code: the command's; 75 = still running (rerun with --wait); 2 = usage error.
#   Summary (deduplicated; the first 40 lines, then "+N more"): failed Gradle tasks, Gradle "What went wrong"
#   blocks, Kotlin "e:" lines, every "error:" line (Swift, clang, xcodebuild), linker "ld:" lines with the first
#   undefined symbols, "removed from export due to conflicts" warnings, verify.sh FAIL/WARN lines with their
#   indented details; then verify.sh's "INFO app" and RESULT lines and the final BUILD status line.
# Paths may contain spaces. Never reads stdin.
exec </dev/null
set -u

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
MODE="" LOG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --wait|--summarize) [ $# -ge 2 ] || usage; MODE="${1#--}"; LOG="$2"; shift 2; break ;;
    -h|--help|--) usage ;;
    *) LOG="$1"; shift; MODE=start
       [ $# -ge 2 ] && [ "$1" = "--" ] || usage
       shift; break ;;
  esac
done
[ -n "$MODE" ] && [ -n "$LOG" ] || usage
WAIT="${SE_BUILD_WAIT:-100}"
case "$WAIT" in ''|*[!0-9]*) WAIT=100 ;; esac
case "$LOG" in *.log) CLEAN="${LOG%.log}.clean.log" ;; *) CLEAN="$LOG.clean.log" ;; esac
PIDF="$LOG.pid"

finished() { [ -f "$LOG" ] && tail -n 3 "$LOG" 2>/dev/null | grep -qE '^exit=[0-9]+$'; }
alive() { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; }

if [ "$MODE" = start ]; then
  mkdir -p "$(dirname "$LOG")" || exit 2
  : > "$LOG" || exit 2
  rm -f "$PIDF"
  # own session (perl setsid): the build survives the calling shell; the wrapper appends exit=<code>
  perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or die "exec: $!\n"' \
    bash -c 'echo $$ > "$1"; shift; log="$1"; shift; "$@" >> "$log" 2>&1 </dev/null; echo "exit=$?" >> "$log"' \
    se-build "$PIDF" "$LOG" "$@" </dev/null >/dev/null 2>&1 &
  echo "started: $* (log: $LOG)"
fi

if [ "$MODE" != summarize ]; then
  [ -f "$LOG" ] || { echo "no such log: $LOG" >&2; exit 2; }
  t=0
  while ! finished; do
    # the pid file appears right after the start; no pid and no exit line after a few seconds = not started by us
    [ $t -ge 10 ] && ! alive && { finished || echo "the process is gone and $LOG has no exit= line (killed, or not started by se-build.sh)"; break; }
    [ $t -ge "$WAIT" ] && break
    sleep 2; t=$((t + 2))
  done
fi

[ -f "$LOG" ] || { echo "no such log: $LOG" >&2; exit 2; }
sed $'s/\x1b\\[[0-9;]*[A-Za-z]//g' "$LOG" > "$CLEAN" 2>/dev/null || CLEAN="$LOG"
RC=$(tail -n 3 "$LOG" | grep -E '^exit=[0-9]+$' | tail -n 1 | sed 's/^exit=//')
if [ -z "$RC" ] && alive; then
  echo "STILL RUNNING ($(wc -l < "$LOG" | tr -d ' ') log lines so far) — rerun: $0 --wait $LOG"
  echo "(don't start another watcher or a long sleep: one --wait call at a time; each waits up to ${WAIT} s)"
  [ "$MODE" = summarize ] || exit 75
elif [ -z "$RC" ]; then
  echo "status: no exit= line in $LOG (not written by se-build.sh, or the process was killed); errors so far:"
else
  echo "exit=$RC   log: $LOG   clean copy: $CLEAN"
fi
# "What went wrong" + its next 3 lines (the cause is often on the second line, e.g. a KSP NoSuchMethodError);
# verify.sh FAIL/WARN + their indented detail lines; "Undefined symbols" + the first 4 symbols
SUM=$(awk '
  /^\* What went wrong:/ { w = 3; print; next }
  w > 0 { if ($0 ~ /^\* Try:/) w = 0; else if ($0 !~ /^[ \t]*$/) { print "  " $0; w-- }; next }
  /^(FAIL|WARN) [A-Za-z0-9_.-]+: / { v = 1; print; next }
  v && /^    / { print; next }
  { v = 0 }
  /^(ld: )?Undefined symbols/ { u = 4; print; next }
  u > 0 && /^ +"/ { u--; print; next }
  /^ld: warning/ { next }
  /^> Task .* FAILED$|(^|: )error: |^e: |^ld: |removed from export due to conflicts/ { print }
' "$CLEAN" | grep -v '^ *export ' | cut -c1-300 | awk '!s[$0]++')
N=$(printf '%s\n' "$SUM" | sed '/^$/d' | wc -l | tr -d ' ')
if [ "$N" -gt 0 ]; then
  printf '%s\n' "$SUM" | head -n 40
  [ "$N" -gt 40 ] && echo "... +$((N - 40)) more lines like these in $CLEAN"
elif [ -n "$RC" ] && [ "$RC" != 0 ]; then echo "(no error lines recognized; last log lines:)"; tail -n 12 "$CLEAN" | cut -c1-240; fi
grep -E '^INFO app: |^RESULT=' "$CLEAN" | cut -c1-300          # verify.sh: the built .app and the result
grep -E '^\*\* BUILD (FAILED|SUCCEEDED) \*\*|^BUILD (SUCCESSFUL|FAILED) in ' "$CLEAN" | tail -n 1

[ -n "$RC" ] && exit "$RC"
[ "$MODE" = summarize ] && exit 0
exit 1
