const DEFAULT_CHECK_INTERVAL_MS = 3000;
const DEFAULT_MIN_PACKETS_STALL = 25;
const DEFAULT_REQUIRED_STALL_CHECKS = 2;

export function createPresentationWatchdog({
  video,
  isSessionActive,
  isSuppressed = () => false,
  readDiag,
  sampleLuma,
  onResumeVideo,
  onRequestKeyframe,
  onNudge,
  onReconnect,
  checkIntervalMs = DEFAULT_CHECK_INTERVAL_MS,
  minPacketsStall = DEFAULT_MIN_PACKETS_STALL,
  requiredStallChecks = DEFAULT_REQUIRED_STALL_CHECKS,
  getVisibilityState = () => (typeof document !== 'undefined' ? document.visibilityState : 'visible'),
}) {
  let running = false;
  let checking = false;
  let checkTimer = null;
  let rvfcHandle = null;
  let presentedFrames = 0;
  let prevDecoded = null;
  let prevPackets = null;
  let stalledChecks = 0;
  let stalledPackets = 0;
  let lumaTick = 0;
  let stage = 0;

  const hasRvfc = () => typeof video?.requestVideoFrameCallback === 'function';

  const cancelRvfc = () => {
    if (rvfcHandle !== null) {
      if (typeof video?.cancelVideoFrameCallback === 'function') {
        video.cancelVideoFrameCallback(rvfcHandle);
      }
      rvfcHandle = null;
    }
  };

  const scheduleRvfc = () => {
    if (!running || !hasRvfc() || rvfcHandle !== null || !isSessionActive()) return;
    rvfcHandle = video.requestVideoFrameCallback(onFrame);
  };

  const onFrame = () => {
    rvfcHandle = null;
    if (!running || !isSessionActive()) return;
    presentedFrames++;
    scheduleRvfc();
  };

  const reset = () => {
    prevDecoded = null;
    prevPackets = null;
    stalledChecks = 0;
    stalledPackets = 0;
    lumaTick = 0;
    stage = 0;
  };

  const isEligible = () => (
    running &&
    isSessionActive() &&
    getVisibilityState() === 'visible' &&
    !video.paused &&
    Boolean(video.srcObject) &&
    !isSuppressed()
  );

  const check = async () => {
    if (!isEligible()) {
      reset();
      return;
    }
    if (checking) return;
    checking = true;
    try {
      const diag = await readDiag();
      if (!isEligible()) {
        reset();
        return;
      }
      if (!diag || typeof diag.framesDecoded !== 'number') return;
      const afterDecoded = diag.framesDecoded;
      const afterPackets = typeof diag.packetsReceived === 'number' ? diag.packetsReceived : 0;
      if (prevDecoded === null || prevPackets === null) {
        prevDecoded = afterDecoded;
        prevPackets = afterPackets;
        return;
      }
      const deltaDecoded = afterDecoded - prevDecoded;
      const deltaPackets = afterPackets - prevPackets;
      prevDecoded = afterDecoded;
      prevPackets = afterPackets;

      // Note: WKWebView's requestVideoFrameCallback frequently stops firing on live
      // WebRTC <video> elements even while decoding and rendering at 30-60 fps.
      // Only trigger recovery on real video/decoder failures (collapsed dimensions,
      // solid black pixels, or packets arriving with zero decoded frames).
      // Throttle GPU->CPU canvas luma readbacks to every 10th check (30s) while healthy,
      // sampling immediately whenever decode stalls or recovery is already in progress.
      const videoCollapsed = !(video.videoWidth > 0) || video.readyState < 2;
      const shouldProbeLuma = !videoCollapsed && typeof sampleLuma === 'function' && (
        stage > 0 || stalledChecks > 0 || deltaDecoded === 0 || (lumaTick % 10) === 0
      );
      lumaTick++;
      const luma = shouldProbeLuma ? sampleLuma() : -1;
      const videoBlack = !videoCollapsed && luma === 0;
      const hasTraffic = deltaPackets > 0 || deltaDecoded > 0;
      const decoderStalled = deltaPackets >= minPacketsStall && deltaDecoded === 0;

      if (!videoCollapsed && !videoBlack && !decoderStalled) {
        stalledChecks = 0;
        stalledPackets = 0;
        stage = 0;
        return;
      }

      if (hasTraffic) {
        stalledChecks++;
        stalledPackets += Math.max(0, deltaPackets);
      }

      const collapsedReady = videoCollapsed && hasTraffic;
      const blackReady = videoBlack && stalledChecks >= requiredStallChecks;
      const decodeReady = decoderStalled && stalledChecks >= requiredStallChecks && stalledPackets >= minPacketsStall * requiredStallChecks;

      if (collapsedReady || blackReady || decodeReady) {
        stalledChecks = 0;
        stalledPackets = 0;
        if (stage === 0) {
          stage = 1;
          // Non-destructive nudge only: never clear video.srcObject in WKWebView,
          // which collapses an active WebRTC <video> to w=0 ready=0 (black screen).
          if (typeof onNudge === 'function') {
            onNudge(afterDecoded, presentedFrames);
          } else {
            onRequestKeyframe?.();
            onResumeVideo?.();
          }
        } else if (stage === 1) {
          stage = 2;
          stop();
          onReconnect?.(afterDecoded, presentedFrames);
        }
      }
    } finally {
      checking = false;
    }
  };

  const start = () => {
    if (running) return;
    running = true;
    reset();
    scheduleRvfc();
    checkTimer = setInterval(check, checkIntervalMs);
  };

  const stop = () => {
    running = false;
    if (checkTimer !== null) {
      clearInterval(checkTimer);
      checkTimer = null;
    }
    cancelRvfc();
    reset();
  };

  const onPause = () => {
    reset();
  };

  const onPlaying = () => {
    if (!running || !isSessionActive()) return;
    cancelRvfc();
    scheduleRvfc();
  };

  const getPresentedFrames = () => presentedFrames;

  return {
    start,
    stop,
    reset,
    onPause,
    onPlaying,
    getPresentedFrames,
  };
}
