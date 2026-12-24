#!/bin/bash
# Drive the installed Serval through its serval:// control URLs. Launches the
# app in the background if it isn't running. Commands and keys: INTENTS.md.
#
#   Scripts/serval-ctl.sh configure codec=av1 hdr=on
#   Scripts/serval-ctl.sh configure width=2560 height=1440 fps=120
#   Scripts/serval-ctl.sh configure matchdisplay=1 display=window launchmode=fullscreen
#   Scripts/serval-ctl.sh bitrate scope=local preset=balanced
#   Scripts/serval-ctl.sh controls pointer=relative cursor=1
#   Scripts/serval-ctl.sh start host=HOST-NAME fullscreen=0
#   Scripts/serval-ctl.sh reconnect
#   Scripts/serval-ctl.sh stop session=0        # keep the host session running
#   Scripts/serval-ctl.sh status host=HOST-NAME refresh=0
#   Scripts/serval-ctl.sh diagnostics kind=stream   # or live, full, summary, elements
#   Scripts/serval-ctl.sh record seconds=5      # then: stop, replay fullscreen=1
#
# SERVAL_APP=/path/to/Serval.app drives another build instead.
#
# The reply is a tagged CTL-001 line in serval.log. This waits for it, prints
# it, and exits 0 on ok, 1 on error, 3 on no reply within 10 s.
set -euo pipefail
[[ $# -ge 1 ]] || { echo "usage: serval-ctl.sh <command> [key=value ...]" >&2; exit 2; }

COMMAND="$1"; shift
TAG="ctl-$$-$RANDOM"
QUERY="tag=$TAG"
for kv in "$@"; do QUERY="$QUERY&$kv"; done

APPLOG="$HOME/Library/Containers/com.rootbloader.serval/Data/Library/Application Support/Serval/Diagnostics/serval.log"

open -g -a "${SERVAL_APP:-/Applications/Serval.app}" "serval://$COMMAND?$QUERY"

for _ in $(seq 1 100); do
  if [[ -f "$APPLOG" ]]; then
    LINE=$(grep " $TAG " "$APPLOG" | tail -1 || true)
    if [[ -n "$LINE" ]]; then
      # Line shape: HH:mm:ss.SSS [CTL-001] <tag> <ok|error> <text>
      STATUS=$(echo "$LINE" | awk '{print $4}')
      echo "$LINE" | cut -d' ' -f5-
      [[ "$STATUS" == "ok" ]] && exit 0 || exit 1
    fi
  fi
  sleep 0.1
done
echo "no reply from Serval within 10s (is it running?)" >&2
exit 3
