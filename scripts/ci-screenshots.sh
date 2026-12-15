#!/bin/bash
# CI only: open the freshly built app (NotiMessage.app) on the macOS runner, play a short demo conversation through
# the engine's API (demo mode: no Claude account, fake replies), and capture screenshots and a short
# screen recording of a message being sent. Nothing here ships in the app.
set -uo pipefail

APP="$1"
OUT="${2:-screenshots}"
mkdir -p "$OUT"
HOME_DIR="$HOME/Library/Application Support/Crew"
BASE="http://127.0.0.1:4747"

launch() { # launch [ARGS...]: extra arguments go to the app
  open -n "$APP" ${1:+--args "$@"}
  for _ in $(seq 1 60); do
    curl -sf "$BASE/health" >/dev/null && break
    sleep 1
  done
  TOKEN="$(grep '^CREW_TOKEN=' "$HOME_DIR/.env" | head -1 | cut -d= -f2-)"
  sleep 4 # let the window draw and connect
}

api() { # api METHOD PATH [JSON]
  curl -sf -X "$1" "$BASE$2" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" ${3:+-d "$3"}
}

say() { # say CHAT_ID TEXT
  api POST "/chats/$1/messages" "$(jq -n --arg t "$2" '{text: $t}')" | jq -r .id
}

quit_app() {
  pkill -x NotiMessage || true
  for _ in $(seq 1 20); do pgrep -x NotiMessage >/dev/null || break; sleep 0.5; done
  # The bundled engine notices its app is gone within a few seconds and stops; wait for the port.
  for _ in $(seq 1 30); do curl -sf "$BASE/health" >/dev/null || break; sleep 0.5; done
}

DEBUG_LOG="$(cd "$OUT" && pwd)/debug.log" # absolute: the app runs from /
launch -DebugLog "$DEBUG_LOG"
GROUP="$(api GET /chats | jq -r '.[] | select(.title == "The Crew") | .id' | head -1)"
echo "group chat: $GROUP"

say "$GROUP" "@comet what can you all do?" >/dev/null; sleep 3
say "$GROUP" "@moth how did the overnight sessions go?" >/dev/null; sleep 4
say "$GROUP" "@moth kill the broken one" >/dev/null; sleep 4
say "$GROUP" "@gremlin I ordered a 10k resistor pack from adafruit" >/dev/null; sleep 3
COMET_MSG="$(api GET "/chats/$GROUP/messages?limit=50" | jq -r '[.[] | select(.sender == "comet")][0].id')"
[ -n "$COMET_MSG" ] && api PUT "/messages/$COMET_MSG/reactions/%E2%9D%A4%EF%B8%8F" >/dev/null
say "$GROUP" "Nice one, all of you" >/dev/null; sleep 1
say "$GROUP" "👍" >/dev/null; sleep 4

screencapture -x "$OUT/crew-light.png" && echo "captured light"

# Is the app still responsive? Its CPU use and where its main thread is, in the log.
PID="$(pgrep -x NotiMessage | head -1)"
if [ -n "$PID" ]; then
  echo "app CPU: $(ps -o %cpu= -p "$PID")%"
  sample "$PID" 2 -file "$OUT/sample.txt" >/dev/null 2>&1 || true
  awk '/Call graph:/{f=1} f' "$OUT/sample.txt" 2>/dev/null | head -70 | cut -c1-170
fi

# A few seconds of video around one send, to see the message fly out of the compose field and the reply
# pop in. Typed for real, with keystrokes, if this machine allows it; otherwise sent through the API.
LINE="@comet are we all set for tonight?"
screencapture -x -v -V 8 "$OUT/crew-send.mov" &
REC=$!
sleep 1.5
osascript - "$LINE" >/dev/null 2>&1 <<'OSA' &
on run argv
  tell application "NotiMessage" to activate
  delay 0.4
  tell application "System Events"
    keystroke (item 1 of argv)
    delay 0.5
    key code 36
  end tell
end run
OSA
OSA_PID=$!
( sleep 8; kill "$OSA_PID" 2>/dev/null ) &
wait "$OSA_PID" 2>/dev/null
sleep 0.5
LAST="$(api GET "/chats/$GROUP/messages?limit=5" | jq -r '[.[] | select(.sender == "me")] | last | .text')"
if [ "$LAST" = "$LINE" ]; then echo "typed it"; else echo "typing not allowed here; sending through the API"; say "$GROUP" "$LINE" >/dev/null; fi
wait $REC && echo "captured video"
sleep 2
screencapture -x "$OUT/crew-after.png" && echo "captured after"
echo "last messages in the group (sender id):"
api GET "/chats/$GROUP/messages?limit=4" | jq -r '.[] | "  \(.sender) \(.id)"'
echo "app trace around the send:"
sed -n '/ flight /,$p' "$DEBUG_LOG" 2>/dev/null | head -90 | sed 's/^/  /'
echo "(trace lines in all: $(wc -l < "$DEBUG_LOG" 2>/dev/null || echo none))"

# A group without Comet, with its own name and photo: @comet only gets a note (Comet isn't in it, so it
# doesn't join), and @all reaches both agents in the group. Made the most recent chat so it opens on relaunch.
LAB="$(api POST /chats '{"kind":"group","title":"Flex Hand Lab","members":["gremlin","moth"]}' | jq -r .id)"
PHOTO="$(mktemp -d)/group.png"
python3 - "$PHOTO" <<'PY'
import struct, sys, zlib
# A 256 px warm gradient with a soft circle: stands in for a photo of the project.
n = 256
rows = bytearray()
for y in range(n):
    rows.append(0)
    for x in range(n):
        t = (x + y) / (2 * n)
        r, g, b = int(255 - 40 * t), int(150 - 90 * t), int(60 + 120 * t)
        if (x - 150) ** 2 + (y - 110) ** 2 < 60 ** 2:
            r, g, b = (255, 236, 200)
        rows += bytes((r, g, b))
chunk = lambda k, d: struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d) & 0xFFFFFFFF)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", n, n, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(rows))) + chunk(b"IEND", b"")
open(sys.argv[1], "wb").write(png)
PY
curl -sf -X PUT "$BASE/chats/$LAB/photo" -H "Authorization: Bearer $TOKEN" -H "Content-Type: image/png" --data-binary @"$PHOTO" | jq -r '"group photo: \(.photo)"'
say "$LAB" "@comet can you check the servo order?" >/dev/null; sleep 2
say "$LAB" "@all morning! where are we at?" >/dev/null; sleep 5
# @gremlin once, then a follow-up with no @name: only Gremlin answers it.
say "$LAB" "@gremlin which servo for the index finger?" >/dev/null; sleep 3
say "$LAB" "and the thumb?" >/dev/null; sleep 3
echo "Flex Hand Lab (members: $(api GET /chats | jq -r --arg id "$LAB" '.[] | select(.id == $id) | .members | join(", ")'); talking to: $(api GET /chats | jq -r --arg id "$LAB" '.[] | select(.id == $id) | .focus | join(", ")')):"
api GET "/chats/$LAB/messages?limit=20" | jq -r '.[] | "  \(.sender) [\(.kind)] \(.text[0:110])"'
quit_app
GROUP_LOG="$(cd "$OUT" && pwd)/debug-group.log"
launch -DebugLog "$GROUP_LOG"
screencapture -x "$OUT/crew-group-before.png" && echo "captured group before the details panel"
osascript -e 'tell application "NotiMessage" to activate' -e 'delay 0.4' \
  -e 'tell application "System Events" to keystroke "i" using command down' >/dev/null 2>&1 || echo "(couldn't press ⌘I here)"
sleep 2
screencapture -x "$OUT/crew-group.png" && echo "captured group"
echo "app trace while the details panel opened:"
grep -E "width|end visible" "$GROUP_LOG" 2>/dev/null | tail -12 | sed 's/^/  /'

# Dark mode: a DM with Comet, made the most recent chat so it opens on relaunch.
DM="$(api POST /chats '{"kind":"dm","members":["comet"]}' | jq -r .id)"
say "$DM" "hey Comet" >/dev/null; sleep 3
say "$DM" "Here's the plan for tomorrow https://www.apple.com/macos/" >/dev/null; sleep 3
quit_app
launch -ForceAppearance dark
sleep 4
screencapture -x "$OUT/crew-dark.png" && echo "captured dark"
quit_app
ls -la "$OUT"
