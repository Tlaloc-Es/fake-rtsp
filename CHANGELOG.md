# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.0] - 2027-01-02

### Added

- Password-protected cameras: `RTSP_USER` and `RTSP_PASSWORD` make clients log
  in, and `RTSP_AUTH_METHOD` chooses between `basic` and `digest`.
- `RTSP_TRANSPORT=tcp` makes every client use TCP, so the camera works behind a
  firewall that blocks UDP, and several cameras can run with `--network host` or in
  one Kubernetes pod, each on its own `RTSP_PORT`.
- Opt-in fault injection: `FAULT_DROP_EVERY` and `FAULT_DROP_FOR` take the stream
  offline on a fixed schedule and bring it back, so client reconnection can be
  tested deterministically.
- Audio passthrough is covered by the smoke test, and the README lists which
  codecs and tracks are published and which need converting first.
- The smoke test also runs on a real arm64 machine before anything is published.

### Changed

- The image now carries mediamtx 1.23.0 (was 1.19.3) and ffmpeg 8.1.4 (was
  8.1.2).
- ffmpeg hands the video to mediamtx over TCP instead of UDP. If you limit mediamtx
  yourself, with `MTX_RTSPTRANSPORTS` or your own `mediamtx.yml`, keep `tcp` in the
  list: with `udp` alone the container now stops. In your own `mediamtx.yml` also
  add `writeQueueSize: 4096`, or 4K clips still arrive damaged. Some pictures of a
  mounted video reach the client about 40 ms later than before.
- The queue towards each client holds about 6 MB of video instead of 1 MB, so a
  client that cannot keep up falls further behind before it loses pictures.
  `MTX_WRITEQUEUESIZE=512` brings back the old limit, and with it damaged 4K clips.

### Fixed

- Damaged and missing pictures. ffmpeg handed the video to mediamtx over UDP, and
  a keyframe larger than the socket buffer lost packets, which spoiled every
  picture up to the next keyframe. It now uses TCP, and the queue towards each
  client has room for a 4K keyframe. 4K clips suffered constantly, smaller ones
  now and then. A client that reads over UDP can still lose part of a 4K keyframe:
  use TCP, or `RTSP_TRANSPORT=tcp`, for those clips.
- The delay added up on a busy machine: after every stall ffmpeg caught up at only
  1.05 times the normal speed. It now does so at double speed.
- H.264 without sound in an AVI or WMV file played too fast from the second loop
  on, and some players stuttered or froze.
- The quickstart command in the README showed no picture where UDP is blocked. It
  now asks for TCP.
- The container stops at once when mediamtx rejects a setting, instead of after
  ten seconds.
- The MoQ server that mediamtx enables by default is switched off, like the other
  protocols that are not used.

## [1.0.0] - 2026-08-03

First tagged release, and the first one with a published container image.

### Added

- Container images published to `ghcr.io/tlaloc-es/fake-rtsp` for `linux/amd64`,
  `linux/arm64` and `linux/arm/v7`, with build provenance attestation.
- Zero-argument mode: with no video mounted, the container streams a generated
  720p test pattern with a burnt-in clock, so `docker run -p 8554:8554 ghcr.io/tlaloc-es/fake-rtsp`
  is enough to get a live stream. Controlled by `TEST_PATTERN`,
  `TEST_PATTERN_SIZE` and `TEST_PATTERN_FPS`.
- `HEALTHCHECK` in the image, so `docker ps`, Compose and CI service containers
  can tell when a stream stops serving.
- `scripts/smoke-test.sh`, an end-to-end check that starts the image and asserts
  a real client can read the stream. Run in CI on every pull request and before
  every publish.
- CI workflow running ShellCheck, hadolint, `docker compose config` and the smoke
  test.
- OCI image labels linking the image back to this repository.
- `.dockerignore`, keeping videos and documentation assets out of the build
  context.

### Fixed

- `RTSP_PORT` had no effect: `mediamtx.yml` hardcoded port 8554, so any value
  other than the default left ffmpeg pushing to a port nothing was listening on
  and the container exited immediately. The port is now applied through
  `MTX_RTSPADDRESS`.
- The startup race between mediamtx and ffmpeg is now resolved by waiting for the
  port to accept connections instead of sleeping for a fixed second.
- `SIGTERM` now stops both processes, so `docker stop` returns immediately
  instead of waiting for the kill timeout.
- If either mediamtx or ffmpeg dies, the container now exits so the restart
  policy can recreate it, instead of lingering with a dead stream.
- Quickstart in the README referenced an image that was never published, under a
  reference Docker rejects for having uppercase characters.
- `docker-compose.yml` mixed `build: .` with `image: fake-rtsp`, so the second
  and third services could not start without building first. All services now
  use the published image.
- README: stars badge pointed at a non-existent repository name, the Docker Hub
  pulls badge rendered as "invalid", and `Build from source` cloned `fake-rtsp`
  then changed into `fake_rtsp`.

[1.1.0]: https://github.com/Tlaloc-Es/fake-rtsp/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/Tlaloc-Es/fake-rtsp/releases/tag/v1.0.0
