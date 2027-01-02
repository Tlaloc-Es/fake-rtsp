#!/usr/bin/env bash
#
# End-to-end check that the image really serves a playable RTSP stream.
# Used by CI and safe to run locally:  ./scripts/smoke-test.sh fake-rtsp:local
#
set -euo pipefail

IMAGE="${1:-fake-rtsp:local}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VIDEO="${VIDEO:-videos/parking.mp4}"

CONTAINERS=()
TEMP_DIRS=()

cleanup() {
  for c in "${CONTAINERS[@]:-}"; do
    if [[ -n "$c" ]]; then docker rm -f "$c" >/dev/null 2>&1 || true; fi
  done
  for d in "${TEMP_DIRS[@]:-}"; do
    if [[ -n "$d" ]]; then rm -rf "$d"; fi
  done
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

wait_for_healthy() {
  local name="$1" state status
  for _ in $(seq 1 45); do
    state="$(docker inspect -f '{{.State.Status}}' "$name")"
    if [[ "$state" != "running" ]]; then
      docker logs "$name" || true
      fail "container $name stopped early (state: $state)"
    fi
    status="$(docker inspect -f '{{.State.Health.Status}}' "$name")"
    if [[ "$status" == "healthy" ]]; then
      return 0
    fi
    sleep 2
  done
  docker logs "$name" || true
  fail "container $name never became healthy"
}

# Probes the stream from outside the container, using the image's own ffprobe,
# so the test does not depend on ffmpeg being installed on the host or runner.
probe() {
  local url="$1"
  docker run --rm --network host --entrypoint ffprobe "$IMAGE" \
    -v error -rtsp_transport tcp -i "$url" \
    -show_entries stream=codec_type,codec_name,width,height \
    -of default=noprint_wrappers=1
}

# Fast success/failure probe used while a fault window is active. A one-second
# I/O timeout keeps the expected outage from stalling the smoke test.
probe_quick() {
  local url="$1"
  docker run --rm --network host --entrypoint ffprobe "$IMAGE" \
    -v error -rw_timeout 1000000 -rtsp_transport tcp -i "$url" \
    -show_entries stream=codec_name -of csv=p=0 >/dev/null 2>&1
}

echo "==> Case 1: default port and stream name"
docker rm -f fake-rtsp-smoke-1 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-1")
docker run -d --name fake-rtsp-smoke-1 \
  -p 8554:8554 \
  -v "${REPO_ROOT}/$(dirname "$VIDEO"):/videos:ro" \
  -e "VIDEO_PATH=/videos/$(basename "$VIDEO")" \
  -e STREAM_NAME=parking \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-1
OUT="$(probe rtsp://127.0.0.1:8554/parking)"
echo "$OUT"
grep -q "codec_name=h264" <<<"$OUT" || fail "expected an h264 stream on the default port"

echo "==> Case 2: custom RTSP_PORT (regression check, the port used to be hardcoded)"
docker rm -f fake-rtsp-smoke-2 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-2")
docker run -d --name fake-rtsp-smoke-2 \
  -p 9000:9000 \
  -v "${REPO_ROOT}/$(dirname "$VIDEO"):/videos:ro" \
  -e "VIDEO_PATH=/videos/$(basename "$VIDEO")" \
  -e RTSP_PORT=9000 \
  -e STREAM_NAME=warehouse \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-2
OUT="$(probe rtsp://127.0.0.1:9000/warehouse)"
echo "$OUT"
grep -q "codec_name=h264" <<<"$OUT" || fail "expected an h264 stream on the custom port"

echo "==> Case 3: zero-argument run streams a generated test pattern"
docker rm -f fake-rtsp-smoke-3 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-3")
docker run -d --name fake-rtsp-smoke-3 -p 8556:8554 "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-3
OUT="$(probe rtsp://127.0.0.1:8556/stream)"
echo "$OUT"
grep -q "codec_name=h264" <<<"$OUT" || fail "expected an h264 test pattern with no arguments"

echo "==> Case 4: missing video file fails fast with a clear message"
if docker run --rm -e VIDEO_PATH=/videos/does-not-exist.mp4 "$IMAGE" >/tmp/fake-rtsp-missing.log 2>&1; then
  fail "expected a non-zero exit code when the video file is missing"
fi
grep -q "Video file not found" /tmp/fake-rtsp-missing.log \
  || fail "expected a 'Video file not found' error message"
cat /tmp/fake-rtsp-missing.log

echo "==> Case 5: TEST_PATTERN=never disables the fallback"
if docker run --rm -e TEST_PATTERN=never "$IMAGE" >/tmp/fake-rtsp-never.log 2>&1; then
  fail "expected a non-zero exit code with TEST_PATTERN=never and no video mounted"
fi
grep -q "Video file not found" /tmp/fake-rtsp-never.log \
  || fail "expected a 'Video file not found' error message"

echo "==> Case 6: SIGTERM shuts the container down promptly"
START="$(date +%s)"
docker stop fake-rtsp-smoke-1 >/dev/null
ELAPSED=$(( $(date +%s) - START ))
[[ "$ELAPSED" -le 5 ]] || fail "shutdown took ${ELAPSED}s, expected a graceful stop under 5s"
echo "stopped in ${ELAPSED}s"

echo "==> Case 7: scheduled publisher drop is observable and recovers"
docker rm -f fake-rtsp-smoke-7 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-7")
docker run -d --name fake-rtsp-smoke-7 \
  -p 8557:8554 \
  -e TEST_PATTERN=always \
  -e FAULT_DROP_EVERY=4 \
  -e FAULT_DROP_FOR=2 \
  "$IMAGE" >/dev/null

SEEN_HEALTHY=false
for _ in $(seq 1 8); do
  if probe_quick rtsp://127.0.0.1:8557/stream; then
    SEEN_HEALTHY=true
    break
  fi
  sleep 1
done
[[ "$SEEN_HEALTHY" == true ]] || fail "fault-injection stream never became readable"

SEEN_GAP=false
for _ in $(seq 1 8); do
  if ! probe_quick rtsp://127.0.0.1:8557/stream; then
    SEEN_GAP=true
    break
  fi
  sleep 1
done
[[ "$SEEN_GAP" == true ]] || fail "client did not observe the configured stream gap"

SEEN_RECOVERY=false
for _ in $(seq 1 8); do
  if probe_quick rtsp://127.0.0.1:8557/stream; then
    SEEN_RECOVERY=true
    break
  fi
  sleep 1
done
[[ "$SEEN_RECOVERY" == true ]] || fail "stream did not recover after the configured gap"

grep -q "Recovering stream after injected drop" <<<"$(docker logs fake-rtsp-smoke-7 2>&1)" \
  || fail "fault supervisor did not log a deterministic recovery"

echo "==> Case 8: audio and video survive stream copy"
AUDIO_FIXTURE_DIR="$(mktemp -d)"
TEMP_DIRS+=("$AUDIO_FIXTURE_DIR")
docker run --rm --entrypoint ffmpeg \
  -v "${AUDIO_FIXTURE_DIR}:/fixture" \
  "$IMAGE" \
  -v error \
  -f lavfi -i "testsrc2=size=320x240:rate=25" \
  -f lavfi -i "sine=frequency=1000:sample_rate=48000" \
  -t 2 -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest \
  /fixture/audio-video.mp4

docker rm -f fake-rtsp-smoke-8 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-8")
docker run -d --name fake-rtsp-smoke-8 \
  -p 8558:8554 \
  -v "${AUDIO_FIXTURE_DIR}:/videos:ro" \
  -e VIDEO_PATH=/videos/audio-video.mp4 \
  -e STREAM_NAME=audio-video \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-8
# ffprobe lists a track as soon as it is announced, so count packets as well.
OUT="$(docker run --rm --network host --entrypoint ffprobe "$IMAGE" \
  -v error -rtsp_transport tcp -i rtsp://127.0.0.1:8558/audio-video \
  -read_intervals %+2 -count_packets \
  -show_entries stream=codec_name,codec_type,nb_read_packets -of csv=p=0)"
echo "$OUT"
grep -q "^h264,video,[1-9]" <<<"$OUT" || fail "expected h264 video to reach the client"
grep -q "^aac,audio,[1-9]" <<<"$OUT" || fail "expected AAC audio to reach the client"

echo "==> Case 9: large keyframes reach the client whole"
docker run --rm --entrypoint ffmpeg \
  -v "${AUDIO_FIXTURE_DIR}:/fixture" \
  "$IMAGE" \
  -v error \
  -f lavfi -i "testsrc2=size=1920x1080:rate=5,noise=alls=40:allf=t" \
  -t 3 -c:v libx264 -preset ultrafast -qp 27 -g 5 -pix_fmt yuv420p \
  /fixture/large.mp4

docker rm -f fake-rtsp-smoke-9 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-9")
docker run -d --name fake-rtsp-smoke-9 \
  -p 8559:8554 \
  -v "${AUDIO_FIXTURE_DIR}:/videos:ro" \
  -e VIDEO_PATH=/videos/large.mp4 \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-9
docker run --rm --network host --entrypoint ffmpeg "$IMAGE" \
  -v error -rtsp_transport tcp -i rtsp://127.0.0.1:8559/stream -t 6 -c copy -f null -
# mediamtx logs every packet it loses or drops
LOG="$(docker logs fake-rtsp-smoke-9 2>&1)"
if grep -E "packets? lost|too slow" <<<"$LOG"; then
  fail "video was lost inside the container"
fi

echo "==> Case 10: RTSP_TRANSPORT=tcp needs nothing but the RTSP port"
docker rm -f fake-rtsp-smoke-10 fake-rtsp-smoke-10b >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-10" "fake-rtsp-smoke-10b")
docker run -d --name fake-rtsp-smoke-10 \
  -p 8560:8554 \
  -e RTSP_TRANSPORT=tcp \
  "$IMAGE" >/dev/null
# Two cameras can share one network, as with --network host or in a Kubernetes pod
docker run -d --name fake-rtsp-smoke-10b \
  --network container:fake-rtsp-smoke-10 \
  -e RTSP_TRANSPORT=tcp \
  -e RTSP_PORT=8555 \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-10
wait_for_healthy fake-rtsp-smoke-10b
# A client with no transport option asks for UDP first and has to end up on TCP.
# Without the setting it can wait forever for packets a firewall drops.
OUT="$(docker run --rm --network host --entrypoint timeout "$IMAGE" 30 \
  ffprobe -v error -i rtsp://127.0.0.1:8560/stream \
  -show_entries stream=codec_name -of csv=p=0 || true)"
echo "$OUT"
grep -q "h264" <<<"$OUT" || fail "expected a client with default options to read the stream"

echo "==> Case 11: RTSP_USER and RTSP_PASSWORD protect the stream"
PORT=8561
for METHOD in basic digest; do
  docker rm -f "fake-rtsp-smoke-11-$METHOD" >/dev/null 2>&1 || true
  CONTAINERS+=("fake-rtsp-smoke-11-$METHOD")
  docker run -d --name "fake-rtsp-smoke-11-$METHOD" \
    -p "$PORT:8554" \
    -e RTSP_USER=admin \
    -e RTSP_PASSWORD='p@ss' \
    -e RTSP_AUTH_METHOD="$METHOD" \
    "$IMAGE" >/dev/null
  PORT=$((PORT + 1))
done
PORT=8561
for METHOD in basic digest; do
  wait_for_healthy "fake-rtsp-smoke-11-$METHOD"
  # ffprobe speaks both methods, so look at which one the camera asks for
  OUT="$(docker exec "fake-rtsp-smoke-11-$METHOD" ffprobe -v trace -rtsp_transport tcp \
    -i rtsp://127.0.0.1:8554/stream 2>&1 || true)"
  grep -qi "WWW-Authenticate: $METHOD " <<<"$OUT" || fail "$METHOD: the camera asks for another login method"
  # The healthcheck login is public, so it must only work inside the container
  for LOGIN in "" "admin:wrong@" "healthcheck:healthcheck@"; do
    OUT="$(probe "rtsp://${LOGIN}127.0.0.1:${PORT}/stream" 2>&1 || true)"
    grep -q "401 Unauthorized" <<<"$OUT" || fail "$METHOD: expected a 401 for login '${LOGIN}', got: $OUT"
  done
  OUT="$(probe "rtsp://admin:p%40ss@127.0.0.1:${PORT}/stream")"
  grep -q "codec_name=h264" <<<"$OUT" || fail "$METHOD: expected the right password to play the stream"
  echo "$METHOD: no password and a wrong one are rejected, the right one plays"
  PORT=$((PORT + 1))
done

echo "==> Case 12: the stream catches up after a stall"
docker rm -f fake-rtsp-smoke-12 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-12")
docker run -d --name fake-rtsp-smoke-12 \
  -p 8563:8554 \
  -v "${REPO_ROOT}/${VIDEO}:/videos/video.mp4:ro" \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-12
docker pause fake-rtsp-smoke-12 >/dev/null
sleep 8
docker unpause fake-rtsp-smoke-12 >/dev/null
# It is 8 seconds behind, so for 8 seconds it has to run at double speed
OUT="$(docker run --rm --network host --entrypoint ffmpeg "$IMAGE" \
  -v error -stats -rtsp_transport tcp -i rtsp://127.0.0.1:8563/stream \
  -t 6 -c copy -copyinkf -f null - 2>&1 | tr '\r' '\n')"
SPEED="$(sed -n 's/.*speed= *\([0-9.]*\)x.*/\1/p' <<<"$OUT" | tail -1)"
echo "speed after the stall: ${SPEED}x"
awk -v speed="$SPEED" 'BEGIN { exit !(speed > 1.7) }' || fail "the stream stays behind after a stall"

echo "==> Case 13: an AVI keeps its speed when it loops"
docker run --rm --entrypoint ffmpeg \
  -v "${AUDIO_FIXTURE_DIR}:/fixture" \
  "$IMAGE" \
  -v error -i /fixture/audio-video.mp4 -c:v copy -an /fixture/silent.avi

docker rm -f fake-rtsp-smoke-13 >/dev/null 2>&1 || true
CONTAINERS+=("fake-rtsp-smoke-13")
docker run -d --name fake-rtsp-smoke-13 \
  -p 8564:8554 \
  -v "${AUDIO_FIXTURE_DIR}:/videos:ro" \
  -e VIDEO_PATH=/videos/silent.avi \
  "$IMAGE" >/dev/null
wait_for_healthy fake-rtsp-smoke-13
# The clip lasts 2 seconds. If its clock stops at the first loop, a client never
# gets to second 6.
docker run --rm --network host --entrypoint timeout "$IMAGE" 30 \
  ffmpeg -v error -rtsp_transport tcp -i rtsp://127.0.0.1:8564/stream \
  -t 6 -c copy -f null - || fail "the clock of the stream stops when an AVI loops"

echo
echo "All smoke tests passed for $IMAGE"
