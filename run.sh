#!/usr/bin/env bash
# Stream the EGX board to YouTube over RTMP for the trading session.
# Waits for the start time (Cairo), keeps a headless Chrome alive, and
# restarts the capture->ffmpeg pipeline if it drops OR if it stalls.
set -uo pipefail

BOARD_URL="${BOARD_URL:-https://egx-pulse.pages.dev/board}"
START_HHMM="${START_HHMM:-}"
END_HHMM="${END_HHMM:-}"
TZ_NAME="Africa/Cairo"
FPS="${FPS:-6}"
CAPTURE_GAP_MS="${CAPTURE_GAP_MS:-40}"
# screenshot = capture.mjs grabs CDP screenshots as fast as it can (the old
# path). x11 = a real 1920x1080 X display, headful chrome on it, and ffmpeg
# x11grab pulling a true 30 fps off the display no matter how fast the page
# repaints. Roll back with CAPTURE_MODE=screenshot.
CAPTURE_MODE="${CAPTURE_MODE:-x11}"
XDISP="${XDISP:-:99}"
OUT_FPS="${OUT_FPS:-30}"
DPR="${DPR:-1}"
BEAT="${BEAT_FILE:-/tmp/frame.beat}"
STALL_SECS="${STALL_SECS:-20}"
STARTUP_GRACE="${STARTUP_GRACE:-75}"
export DPR BEAT_FILE="$BEAT" CAPTURE_GAP_MS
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
START_HHMM="${START_HHMM:-0900}"
END_HHMM="${END_HHMM:-1450}"

# If the 1920x1080 stream layout is present, serve it locally (same origin for
# the board API) and capture that instead of the public phone board.
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
TV_DIR="$ROOT_DIR/egx-board-tv"
[ -f "$TV_DIR/serve.py" ] || TV_DIR="$ROOT_DIR"
API_BASE="https://egx-pulse.pages.dev"
if [ -f "$TV_DIR/serve.py" ] && [ -f "$TV_DIR/board-tv.html" ]; then
  ( cd "$TV_DIR" && python3 serve.py >/tmp/serve.log 2>&1 ) &
  SERVE_PID=$!
  BOARD_URL="http://127.0.0.1:8765/"
  API_BASE="http://127.0.0.1:8765"
  log "tv layout: serving $TV_DIR on 127.0.0.1:8765"
fi

# Before capturing anything, ask the feed which session it is serving. On a
# market holiday the upstream keeps serving the previous session, so the board
# would sit frozen on the last close for hours on a public channel. Positive
# evidence of a stale session stands the day down; a feed that will not answer
# does not, because a network blip must not cost a real trading day.
feed_session_ok() {
  local today sess json i rowtick rowdate
  today="$(TZ=$TZ_NAME date +%F)"
  for i in 1 2 3 4 5; do
    json="$(curl -s -m 20 "$API_BASE/api/tick?symbols=COMI&idx=1&v=0" 2>/dev/null || true)"
    sess="$(printf '%s' "$json" | jq -r '.idx[0].sess // empty' 2>/dev/null || true)"
    # The index block keeps yesterday's session label until the index itself
    # ticks, which can be past 09:20, while the quote rows are already live for
    # today. Either signal proves the feed is serving today.
    rowtick="$(printf '%s' "$json" | jq -r '[.rows[]?.tick // 0] | max' 2>/dev/null || true)"
    rowdate=""
    case "$rowtick" in
      ''|*[!0-9]*) rowdate="" ;;
      0) rowdate="" ;;
      *) rowdate="$(TZ=$TZ_NAME date -d "@$((rowtick/1000))" +%F 2>/dev/null || true)" ;;
    esac
    if [ "$sess" = "$today" ]; then
      log "feed session is today ($sess); capturing"
      return 0
    fi
    if [ "$rowdate" = "$today" ]; then
      log "feed rows are ticking today ($rowdate, index label still $sess); capturing"
      return 0
    fi
    if [ -n "$sess" ] || [ -n "$rowdate" ]; then
      log "feed is not serving today (session label $sess, last row tick ${rowdate:-none}, today $today): market looks closed - standing down"
      return 1
    fi
    log "feed session unreadable (try $i); waiting 30s"
    sleep 30
  done
  log "feed session still unreadable after 5 tries; capturing anyway"
  return 0
}

# One quick look at the feed's session label, no retries: 0 = today, 1 = not.
# The start no longer stands the run down on a stale label (Ans, 31 Dec: the
# stream starts at 08:40 whatever the feed says); this only decides whether a
# warning is logged and whether the re-check loop runs.
feed_session_today() {
  local today sess rowtick rowdate json
  today="$(TZ=$TZ_NAME date +%F)"
  json="$(curl -s -m 20 "$API_BASE/api/tick?symbols=COMI&idx=1&v=0" 2>/dev/null || true)"
  sess="$(printf '%s' "$json" | jq -r '.idx[0].sess // empty' 2>/dev/null || true)"
  rowtick="$(printf '%s' "$json" | jq -r '[.rows[]?.tick // 0] | max' 2>/dev/null || true)"
  rowdate=""
  case "$rowtick" in
    ''|*[!0-9]*) rowdate="" ;;
    0) rowdate="" ;;
    *) rowdate="$(TZ=$TZ_NAME date -d "@$((rowtick/1000))" +%F 2>/dev/null || true)" ;;
  esac
  if [ "$sess" = "$today" ]; then return 0; fi
  if [ "$rowdate" = "$today" ]; then return 0; fi
  log "feed session label ${sess:-none}, last row tick ${rowdate:-none}, today $today"
  return 1
}

# Real EGX closures come from holidays.txt (one YYYY-MM-DD per line, sourced
# from the Egyptian Exchange trading calendar). A holiday stands the run down;
# a late feed does not. If the calendar lists today but the feed is actually
# serving today's session, the calendar is treated as wrong and the stream runs.
is_market_holiday() {
  local today f
  today="$(TZ=$TZ_NAME date +%F)"
  for f in "$ROOT_DIR/holidays.txt" "$ROOT_DIR/egx-board-tv/holidays.txt"; do
    if [ -f "$f" ] && grep -qx "$today" "$f" 2>/dev/null; then
      log "today ($today) is listed as an EGX holiday in $f"
      return 0
    fi
  done
  return 1
}

launch_chrome() {
  local bin=""
  for c in google-chrome google-chrome-stable chromium chromium-browser; do
    if command -v "$c" >/dev/null 2>&1; then bin="$c"; break; fi
  done
  if [ -z "$bin" ]; then log "ERROR: no chrome binary found"; sleep 60; return 1; fi
  log "chrome: $bin (pre-warm)"
  if [ "$CAPTURE_MODE" = "x11" ]; then
    DISPLAY="$XDISP" "$bin" --no-sandbox --disable-gpu --hide-scrollbars --mute-audio \
      --disable-dev-shm-usage --window-size=1920,1080 --force-device-scale-factor=1 \
      --no-first-run --no-default-browser-check --noerrdialogs --disable-infobars \
      --disable-sync --disable-component-update \
      --disable-background-timer-throttling --disable-backgrounding-occluded-windows \
      --disable-renderer-backgrounding \
      --lang=en-US --disable-translate \
      --disable-features=Translate,TranslateUI,TranslateRanker,ChromeWhatsNewUI,CalculateNativeWinOcclusion \
      --kiosk --app="$BOARD_URL" --remote-debugging-port="$PORT" \
      --user-data-dir=/tmp/chrome-profile >>/tmp/chrome.log 2>&1
  else
    "$bin" --headless=new --no-sandbox --disable-gpu --hide-scrollbars --mute-audio \
      --disable-dev-shm-usage --window-size=1920,1080 --force-device-scale-factor=1 \
      --lang=en-US --disable-translate \
      --disable-features=Translate,TranslateUI,TranslateRanker \
      --remote-debugging-port="$PORT" --user-data-dir=/tmp/chrome-profile \
      "$BOARD_URL" >>/tmp/chrome.log 2>&1
  fi
}

# Google Translate put its "Arabic / English" bubble over the board twice, and
# the command-line switches alone did not stop it. Disable it for real: a
# managed policy (survives a fresh profile) plus the profile preference.
(
  sudo mkdir -p /etc/opt/chrome/policies/managed 2>/dev/null &&
  printf '%s\n' '{"TranslateEnabled": false}' |
    sudo tee /etc/opt/chrome/policies/managed/egx-no-translate.json >/dev/null 2>&1
  mkdir -p /tmp/chrome-profile/Default
  [ -f /tmp/chrome-profile/Default/Preferences ] || \
    printf '%s\n' '{"translate":{"enabled":false}}' > /tmp/chrome-profile/Default/Preferences
) 2>/dev/null

if [ "$CAPTURE_MODE" = "x11" ]; then
  if ! command -v Xvfb >/dev/null 2>&1; then
    log "xvfb missing; installing"
    (sudo apt-get update -qq && sudo apt-get install -y -qq --no-install-recommends xvfb) || log "xvfb install failed"
  fi
  Xvfb "$XDISP" -screen 0 1920x1080x24 >/tmp/xvfb.log 2>&1 &
  XVFB_PID=$!
  sleep 2
  log "xvfb up on $XDISP"
fi

if [ "$CAPTURE_MODE" = "x11" ]; then
  # Reload the board every 20 minutes: capture.mjs used to do this, and without
  # it a wedged tab would freeze the picture for the rest of the session.
  ( while :; do
      sleep 1200
      node -e '
        fetch("http://127.0.0.1:" + process.env.CDP_PORT + "/json/list")
          .then(r => r.json())
          .then(l => { const p = l.find(t => t.type === "page"); if (!p) return;
            const ws = new WebSocket(p.webSocketDebuggerUrl);
            ws.onopen = () => { ws.send(JSON.stringify({id:1,method:"Page.reload",params:{ignoreCache:false}})); setTimeout(() => ws.close(), 2000); };
          }).catch(() => {});
      ' >/dev/null 2>&1 || true
      log "reloaded the board page"
    done ) &
  RELOAD_PID=$!
fi

( while :; do launch_chrome; sleep 3; done ) &
CHROME_LOOP=$!
trap 'kill $CHROME_LOOP 2>/dev/null; pkill -f capture.mjs 2>/dev/null; exit 0' INT TERM

log "start; now=$(now) window=$START_HHMM-$END_HHMM fps=$FPS dpr=$DPR url=$BOARD_URL stall=${STALL_SECS}s"

# Wait to the second, not in 20s steps: a 20s poll used to let the first frame
# land up to 19s after the window opened.
while [ "$(now)" -lt "$START_HHMM" ]; do
  now_s=$(date +%s)
  target_s=$(TZ=$TZ_NAME date -d "$(TZ=$TZ_NAME date +%F) ${START_HHMM:0:2}:${START_HHMM:2:2}:00" +%s)
  left=$(( target_s - now_s ))
  if [ "$left" -gt 25 ]; then sleep 20; else sleep 1; fi
done
if [ "$(now)" -ge "$END_HHMM" ]; then
  log "started too late ($(now) >= $END_HHMM); nothing to do"
  exit 0
fi
if is_market_holiday; then
  if feed_session_today; then
    log "calendar lists today as a holiday, but the feed is serving today's session; streaming"
  else
    log "market holiday; no stream today"
    kill "$CHROME_LOOP" 2>/dev/null
    exit 0
  fi
fi
log "window open; checking the feed session (page is pre-warmed)"
# A stale feed label used to stand the whole run down. It no longer does: the
# stream starts on time and the board keeps showing the last known prices until
# the feed catches up, with the label re-checked once a minute in the background.
if feed_session_today; then
  log "feed is serving today's session"
else
  log "WARNING: feed is not serving today's session yet; streaming anyway (board shows the last known prices until the feed updates)"
  (
    while :; do
      sleep 60
      if feed_session_today; then
        log "feed is now serving today's session"
        break
      fi
    done
  ) &
  FEEDWATCH_PID=$!
fi


# Diagnostics from the last attempt, printed so the Actions log carries the
# reason the pipeline died instead of losing it with the runner.
show_tails() {
  log "capture tail: $(tail -6 /tmp/capture.log 2>/dev/null | tr '\n' ' ')"
  log "ffmpeg  tail: $(tail -4 /tmp/ffmpeg.log 2>/dev/null | tr '\n' ' ')"
}

# Seconds since the last good frame. Before the first frame ever lands there
# is no beat file, so measure from the attempt's start instead: Chrome and the
# first page load legitimately take tens of seconds and must not be mistaken
# for a stall.
beat_age() {
  if [ -f "$BEAT" ]; then
    echo $(( $(date +%s) - $(stat -c %Y "$BEAT" 2>/dev/null || echo 0) ))
  else
    echo $(( $(date +%s) - ${ATTEMPT_START:-$(date +%s)} ))
  fi
}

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
  rm -f "$BEAT"
  ATTEMPT_START=$(date +%s)
  if [ "$CAPTURE_MODE" = "x11" ]; then
    # Frames come off the display at a fixed 30 fps: chrome repaints the board
    # when it repaints, but the grabber does not care and the encoder always
    # sees a full 30 fps timeline.
    DISPLAY="$XDISP" ffmpeg -hide_banner -loglevel info -stats \
      -f x11grab -framerate "$OUT_FPS" -video_size 1920x1080 -i "$XDISP" \
      -f lavfi -i anullsrc \
      -c:v libx264 -preset superfast -tune zerolatency -pix_fmt yuv420p \
      -g 60 -b:v 4500k -minrate 4500k -maxrate 4500k -bufsize 9000k -nal-hrd cbr \
      -c:a aac -b:a 128k -ar 44100 -t "$LEFT" -shortest \
      "${OUT_ARGS[@]}" 2>/tmp/ffmpeg.log &
    PIPE_PID=$!
  else
    SKIP_NAV=1 node capture.mjs "$BOARD_URL" "$FPS" 1920 1080 2>/tmp/capture.log | \
    ffmpeg -hide_banner -loglevel warning \
      -f image2pipe -framerate "$FPS" -i - \
      -f lavfi -i anullsrc \
      -vf "scale=1920:1080:flags=lanczos" \
      -c:v libx264 -preset superfast -pix_fmt yuv420p \
      -r 30 -g 60 -b:v 4500k -minrate 4500k -maxrate 4500k -bufsize 9000k -nal-hrd cbr \
      -c:a aac -b:a 128k -ar 44100 -t "$LEFT" -shortest \
      "${OUT_ARGS[@]}" 2>/tmp/ffmpeg.log &
    PIPE_PID=$!
  fi

  if [ "$CAPTURE_MODE" != "x11" ]; then
  # Frame watchdog: capture.mjs touches $BEAT on every good frame. If the
  # heartbeat goes quiet the pipeline is wedged (a hung screenshot used to
  # freeze the picture for hours while everything still looked alive), so kill
  # it and let the loop above start a fresh one.
  (
    while kill -0 "$PIPE_PID" 2>/dev/null; do
      sleep 5
      kill -0 "$PIPE_PID" 2>/dev/null || break
      age=$(beat_age)
      elapsed=$(( $(date +%s) - ATTEMPT_START ))
      limit=$STALL_SECS
      if [ ! -f "$BEAT" ]; then limit=$STARTUP_GRACE; fi
      if [ "$age" -gt "$limit" ]; then
        log "watchdog: no new frame for ${age}s (limit ${limit}s, attempt ${elapsed}s old); restarting pipeline"
        show_tails
        pkill -f capture.mjs 2>/dev/null
        pkill -x ffmpeg 2>/dev/null
        break
      fi
    done
  ) &
  WD_PID=$!
  else
    WD_PID=""
  fi

  # Report the real capture rate into the job log every minute: what matters
  # is how many frames actually reached ffmpeg on this runner.
  (
    while kill -0 "$PIPE_PID" 2>/dev/null; do
      sleep 60
      kill -0 "$PIPE_PID" 2>/dev/null || break
      if [ "$CAPTURE_MODE" = "x11" ]; then
        log "cap: $(tr '\r' '\n' < /tmp/ffmpeg.log 2>/dev/null | tail -1)"
      else
        log "cap: $(tail -1 /tmp/capture.log 2>/dev/null | tr -d '\n')"
      fi
    done
  ) &
  CAPLOG_PID=$!

  wait "$PIPE_PID"
  rc=$?
  kill "$WD_PID" 2>/dev/null
  kill "$CAPLOG_PID" 2>/dev/null
  log "pipeline exited rc=$rc after $(( $(date +%s) - ATTEMPT_START ))s"
  show_tails
  if [ -n "${DRY_RUN:-}" ]; then break; fi
  sleep 5
done

log "session over; stopping"
kill "$CHROME_LOOP" 2>/dev/null
kill "${FEEDWATCH_PID:-}" 2>/dev/null
pkill -f capture.mjs 2>/dev/null
exit 0
