#!/bin/bash
# Tests echo cancellation without a meeting. The app plays a sentence through the speakers and records
# itself with echo cancellation off and on, then asks you to speak once. Needs the speakers on (no
# headphones), a quiet room and about a minute. Run ./scripts/reinstall.sh first so the installed app is current.
# --no-voice skips the step where you speak. Exit code: 0 pass, 1 fail, 2 could not decide.
set -euo pipefail
APP=/Applications/MeetingNotes.app
[ -d "$APP" ] || { echo "Install the app first: ./scripts/reinstall.sh"; exit 2; }

REPORT="$(mktemp -d)/report.txt"
pkill -x MeetingNotes 2>/dev/null || true  # a running copy would take the microphone
sleep 1
echo "Running. Stay quiet until asked, keep the sound on and the headphones off..."
open -n -W "$APP" --args --self-test "$REPORT" "$@"

echo
if [ ! -f "$REPORT" ]; then
  echo "No report was written. Allow Screen Recording and Microphone for MeetingNotes and run it again."
  exit 2
fi
cat "$REPORT"
case "$(grep -m1 '^RESULT:' "$REPORT")" in
  "RESULT: PASS"*) exit 0 ;;
  "RESULT: INCONCLUSIVE"*) exit 2 ;;
  *) exit 1 ;;
esac
