#!/usr/bin/env bash
# Stream the EGX board to YouTube over RTMP for the trading session.
# Waits for the start time (Cairo), keeps a headless Chrome alive, and
# restarts the capture->ffmpeg pipeline if it ever drops.
set -uo pipefail

BOARD_URL="${BOARD_URL:-https://egx-pulse.pages.dev/board}"
START_HHMM="${START_HHMM:-}"
END_HHMM="${END_HHMM:-}"
TZ_NAME="Africa/Cairo"
FPS="${FPS:-1}"
DPR="${DPR:-2}"
export DPR
PORT="${CDP_PORT:-9222}"
export CDP_PORT="$PORT"

if [ -n "${DRY_RUN:-}" ]; then
  RTMP_URL="${DRY_RUN_OUT:-/tmp/dry.flv}"
  OUT_ARGS=(-f flv "$RTMP_URL")
else
  RTMP_URL="rtmp://a.rtmp.youtube.com/live2/${STREAM_KEY:?STREAM_KEY is required}"
  OUT_ARGS=(-f flv "$RTMP_URL")
fi

now() { TZ=$TZ_NAME date +%H%M; }
log() { echo "[$(TZ=$TZ_NAME date '+%F %T')] $*"; }

# A manual run (Actions "Run workflow") streams right away for TEST_MINUTES,
# so the pipeline can be proven without waiting for the session window.
if [ -z "$START_HHMM" ] && [ "${GITHUB_EVENT_NAME:-}" = "workflow_dispatch" ]; then
  START_HHMM=$(now)
  END_HHMM=$(TZ=$TZ_NAME date -d "+${TEST_MINUTES:-20} minutes" +%H%M)
  log "manual run: test window $START_HHMM-$END_HHMM"
fi
START_HHMM="${START_HHMM:-0930}"
END_HHMM="${END_HHMM:-1440}"

# If the 1920x1080 stream layout is present, serve it locally (same origin for
# the board API) and capture that instead of the public phone board.
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
TV_DIR="$ROOT_DIR/egx-board-tv"
[ -f "$TV_DIR/serve.py" ] || TV_DIR="$ROOT_DIR"
if [ -f "$TV_DIR/serve.py" ] && [ -f "$TV_DIR/board-tv.html" ]; then
  ( cd "$TV_DIR" && python3 serve.py >/tmp/serve.log 2>&1 ) &
  SERVE_PID=$!
  BOARD_URL="http://127.0.0.1:8765/"
  log "tv layout: serving $TV_DIR on 127.0.0.1:8765"
fi

log "start; now=$(now) window=$START_HHMM-$END_HHMM fps=$FPS dpr=$DPR url=$BOARD_URL"

while [ "$(now)" -lt "$START_HHMM" ]; do
  sleep 20
done
if [ "$(now)" -ge "$END_HHMM" ]; then
  log "started too late ($(now) >= $END_HHMM); nothing to do"
  exit 0
fi
log "window open; launching browser"

launch_chrome() {
  local bin=""
  for c in google-chrome google-chrome-stable chromium chromium-browser; do
    if command -v "$c" >/dev/null 2>&1; then bin="$c"; break; fi
  done
  if [ -z "$bin" ]; then log "ERROR: no chrome binary found"; sleep 60; return 1; fi
  log "chrome: $bin"
  "$bin" --headless=new --no-sandbox --disable-gpu --hide-scrollbars --mute-audio \
    --disable-dev-shm-usage --window-size=1920,1080 --force-device-scale-factor=1 \
    --remote-debugging-port="$PORT" --user-data-dir=/tmp/chrome-profile \
    about:blank >>/tmp/chrome.log 2>&1
}

( while :; do launch_chrome; sleep 3; done ) &
CHROME_LOOP=$!
trap 'kill $CHROME_LOOP 2>/dev/null; pkill -f capture.mjs 2>/dev/null; exit 0' INT TERM

attempt=0
while [ "$(now)" -lt "$END_HHMM" ]; do
  attempt=$((attempt+1))
  # Seconds left in the window: ffmpeg stops itself when it runs out, so the
  # stream always ends on time even though it runs until it is killed.
  END_S=$(TZ=$TZ_NAME date -d "$(TZ=$TZ_NAME date +%Y-%m-%d) ${END_HHMM:0:2}:${END_HHMM:2:2}" +%s)
  LEFT=$(( END_S - $(date +%s) ))
  [ "$LEFT" -lt 10 ] && LEFT=10
  [ "$LEFT" -gt 20000 ] && LEFT=20000
  log "pipeline attempt $attempt (limit ${LEFT}s)"
  node capture.mjs "$BOARD_URL" "$FPS" 1920 1080 2>/tmp/capture.log | \
  ffmpeg -hide_banner -loglevel warning \
    -f image2pipe -framerate "$FPS" -i - \
    -f lavfi -i anullsrc \
    -vf "scale=1920:1080:flags=lanczos" \
    -c:v libx264 -preset veryfast -tune stillimage -pix_fmt yuv420p \
    -r 30 -g 60 -b:v 2500k -maxrate 3000k -bufsize 6000k \
    -c:a aac -b:a 128k -ar 44100 -t "$LEFT" -shortest \
    "${OUT_ARGS[@]}" 2>/tmp/ffmpeg.log
  rc=$?
  log "pipeline exited rc=$rc; ffmpeg tail: $(tail -2 /tmp/ffmpeg.log | tr '\n' ' ')"
  if [ -n "${DRY_RUN:-}" ]; then break; fi
  sleep 5
done

log "session over; stopping"
kill "$CHROME_LOOP" 2>/dev/null
pkill -f capture.mjs 2>/dev/null
exit 0
