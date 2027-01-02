#!/bin/bash
set -euo pipefail

# The value baked into the Dockerfile. Used to tell "the user did not pick a
# video" apart from "the user picked a video and it is missing".
readonly DEFAULT_VIDEO_PATH="/videos/video.mp4"
readonly FONT="/usr/share/fonts/dejavu/DejaVuSansMono.ttf"

VIDEO_PATH="${VIDEO_PATH:-$DEFAULT_VIDEO_PATH}"
STREAM_NAME="${STREAM_NAME:-stream}"
RTSP_PORT="${RTSP_PORT:-8554}"
RTSP_TRANSPORT="${RTSP_TRANSPORT:-any}"
TEST_PATTERN="${TEST_PATTERN:-auto}"
TEST_PATTERN_SIZE="${TEST_PATTERN_SIZE:-1280x720}"
TEST_PATTERN_FPS="${TEST_PATTERN_FPS:-25}"
FAULT_DROP_EVERY="${FAULT_DROP_EVERY:-}"
FAULT_DROP_FOR="${FAULT_DROP_FOR:-}"

case "$TEST_PATTERN" in
  auto | always | never) ;;
  *)
    echo "[fake-rtsp] ERROR: TEST_PATTERN must be auto, always or never (got: ${TEST_PATTERN})" >&2
    exit 1
    ;;
esac

case "$RTSP_TRANSPORT" in
  any | tcp) ;;
  *)
    echo "[fake-rtsp] ERROR: RTSP_TRANSPORT must be any or tcp (got: ${RTSP_TRANSPORT})" >&2
    exit 1
    ;;
esac

if [[ -n "$FAULT_DROP_EVERY" || -n "$FAULT_DROP_FOR" ]]; then
  if [[ -z "$FAULT_DROP_EVERY" || -z "$FAULT_DROP_FOR" ]]; then
    echo "[fake-rtsp] ERROR: FAULT_DROP_EVERY and FAULT_DROP_FOR must be set together" >&2
    exit 1
  fi
  if [[ ! "$FAULT_DROP_EVERY" =~ ^[1-9][0-9]*$ ]]; then
    echo "[fake-rtsp] ERROR: FAULT_DROP_EVERY must be a positive integer (got: ${FAULT_DROP_EVERY})" >&2
    exit 1
  fi
  if [[ ! "$FAULT_DROP_FOR" =~ ^[1-9][0-9]*$ ]]; then
    echo "[fake-rtsp] ERROR: FAULT_DROP_FOR must be a positive integer (got: ${FAULT_DROP_FOR})" >&2
    exit 1
  fi
fi

# Decide between re-streaming a file and generating a synthetic pattern
USE_TEST_PATTERN=false
if [[ "$TEST_PATTERN" == "always" ]]; then
  USE_TEST_PATTERN=true
elif [[ ! -f "$VIDEO_PATH" ]]; then
  if [[ "$TEST_PATTERN" == "auto" && "$VIDEO_PATH" == "$DEFAULT_VIDEO_PATH" ]]; then
    # Nothing was mounted and no video was requested: stream a test pattern so
    # the container is useful with no arguments at all.
    USE_TEST_PATTERN=true
  else
    echo "[fake-rtsp] ERROR: Video file not found: $VIDEO_PATH" >&2
    echo "[fake-rtsp] Mount a video file and set VIDEO_PATH accordingly," >&2
    echo "[fake-rtsp] or set TEST_PATTERN=always to stream a generated pattern instead." >&2
    exit 1
  fi
fi

echo "[fake-rtsp] Starting mediamtx on port ${RTSP_PORT}..."

# mediamtx reads MTX_* variables and they take precedence over mediamtx.yml.
# This is what makes RTSP_PORT actually move the listening port.
export MTX_RTSPADDRESS=":${RTSP_PORT}"

if [[ "$RTSP_TRANSPORT" == "tcp" ]]; then
  export MTX_RTSPTRANSPORTS=tcp
fi

/mediamtx /mediamtx.yml &
MEDIAMTX_PID=$!
FFMPEG_PID=""
TIMER_PID=""

# Clean shutdown on SIGTERM/SIGINT
# shellcheck disable=SC2317,SC2329  # invoked through trap
cleanup() {
  echo "[fake-rtsp] Shutting down..."
  if [[ -n "$FFMPEG_PID" ]]; then
    kill "$FFMPEG_PID" 2>/dev/null || true
  fi
  if [[ -n "$TIMER_PID" ]]; then
    kill "$TIMER_PID" 2>/dev/null || true
  fi
  kill "$MEDIAMTX_PID" 2>/dev/null || true
  exit 0
}
trap cleanup SIGTERM SIGINT

# Wait for mediamtx to accept connections instead of guessing with a fixed sleep
for _ in $(seq 1 100); do
  if (exec 3<>"/dev/tcp/127.0.0.1/${RTSP_PORT}") 2>/dev/null; then
    break
  fi
  # mediamtx exits at once when it rejects a value, and has already said why
  if ! kill -0 "$MEDIAMTX_PID" 2>/dev/null; then
    wait "$MEDIAMTX_PID"
    exit 1
  fi
  sleep 0.1
done

RTSP_URL="rtsp://127.0.0.1:${RTSP_PORT}/${STREAM_NAME}"

# Publish over TCP: ffmpeg defaults to UDP, where a keyframe larger than the
# socket buffer loses packets and every picture that depends on it is damaged.
start_ffmpeg() {
  if [[ "$USE_TEST_PATTERN" == true ]]; then
    echo "[fake-rtsp] Streaming a generated ${TEST_PATTERN_SIZE}@${TEST_PATTERN_FPS}fps test pattern"
    echo "[fake-rtsp] → rtsp://0.0.0.0:${RTSP_PORT}/${STREAM_NAME}"

    # A burnt-in clock makes the stream obviously live and lets you eyeball latency
    local overlay="drawtext=fontfile=${FONT}:text='fake-rtsp %{localtime\\:%X}'"
    overlay+=":x=32:y=32:fontsize=44:fontcolor=white:box=1:boxcolor=black@0.5:boxborderw=12"

    ffmpeg \
      -loglevel warning \
      -re \
      -f lavfi -i "testsrc2=size=${TEST_PATTERN_SIZE}:rate=${TEST_PATTERN_FPS}" \
      -vf "$overlay" \
      -c:v libx264 -preset veryfast -tune zerolatency \
      -pix_fmt yuv420p -g "$(( TEST_PATTERN_FPS * 2 ))" \
      -f rtsp -rtsp_transport tcp \
      "$RTSP_URL" &
  else
    echo "[fake-rtsp] Streaming '${VIDEO_PATH}' → rtsp://0.0.0.0:${RTSP_PORT}/${STREAM_NAME}"

    # Loop the video indefinitely and push it to mediamtx via RTSP.
    # -c copy passes the original codec through: no re-encode, no quality loss.
    ffmpeg \
      -loglevel warning \
      -re \
      -stream_loop -1 \
      -i "$VIDEO_PATH" \
      -c copy \
      -f rtsp -rtsp_transport tcp \
      "$RTSP_URL" &
  fi
  FFMPEG_PID=$!
}

start_ffmpeg

if [[ -z "$FAULT_DROP_EVERY" ]]; then
  # Exit as soon as either process dies, so the container restart policy can react.
  set +e
  wait -n "$MEDIAMTX_PID" "$FFMPEG_PID"
  STATUS=$?
  echo "[fake-rtsp] A process exited with status ${STATUS}, stopping the container..."
  kill "$FFMPEG_PID" "$MEDIAMTX_PID" 2>/dev/null
  exit "$STATUS"
fi

echo "[fake-rtsp] Fault injection: drop every ${FAULT_DROP_EVERY}s for ${FAULT_DROP_FOR}s"

# A fixed healthy/drop cycle is deterministic by construction. The timer is a
# third supervised process: if mediamtx or ffmpeg exits before it, the container
# still fails exactly as it did before fault injection was enabled.
while true; do
  sleep "$FAULT_DROP_EVERY" &
  TIMER_PID=$!
  FINISHED_PID=""
  set +e
  wait -n -p FINISHED_PID "$MEDIAMTX_PID" "$FFMPEG_PID" "$TIMER_PID"
  STATUS=$?
  set -e

  if [[ "$FINISHED_PID" != "$TIMER_PID" ]]; then
    kill "$TIMER_PID" "$FFMPEG_PID" "$MEDIAMTX_PID" 2>/dev/null || true
    echo "[fake-rtsp] A supervised process exited with status ${STATUS}, stopping the container..."
    exit "$STATUS"
  fi

  TIMER_PID=""
  echo "[fake-rtsp] Injecting stream drop for ${FAULT_DROP_FOR}s"
  kill "$FFMPEG_PID" 2>/dev/null || true
  wait "$FFMPEG_PID" 2>/dev/null || true
  FFMPEG_PID=""

  sleep "$FAULT_DROP_FOR" &
  TIMER_PID=$!
  FINISHED_PID=""
  set +e
  wait -n -p FINISHED_PID "$MEDIAMTX_PID" "$TIMER_PID"
  STATUS=$?
  set -e

  if [[ "$FINISHED_PID" != "$TIMER_PID" ]]; then
    kill "$TIMER_PID" "$MEDIAMTX_PID" 2>/dev/null || true
    echo "[fake-rtsp] mediamtx exited with status ${STATUS}, stopping the container..."
    exit "$STATUS"
  fi

  TIMER_PID=""
  echo "[fake-rtsp] Recovering stream after injected drop"
  start_ffmpeg
done
