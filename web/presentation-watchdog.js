const DEFAULT_CHECK_INTERVAL_MS = 3000;
const DEFAULT_MIN_DECODED_DELTA = 15;
const DEFAULT_REQUIRED_STALL_CHECKS = 2;

export function createPresentationWatchdog({
  video,
  isSessionActive,
  isSuppressed = () => false,
  readDiag,
  onResumeVideo,
  onRequestKeyframe,
  onNudge,
  onReconnect,
  checkIntervalMs = DEFAULT_CHECK_INTERVAL_MS,
  minDecodedDelta = DEFAULT_MIN_DECODED_DELTA,
  requiredStallChecks = DEFAULT_REQUIRED_STALL_CHECKS,
  getVisibilityState = () => (typeof document !== 'undefined' ? document.visibilityState : 'visible'),
}) {
  let running = false;
  let checking = false;
  let checkTimer = null;
  let rvfcHandle = null;
  let presentedFrames = 0;
  let prevDecoded = null;
  let prevPresented = null;
  let stalledDecoded = 0;
  let stalledChecks = 0;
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
    if (video.videoWidth > 0 && video.readyState >= 2) {
      stalledDecoded = 0;
      stalledChecks = 0;
      stage = 0;
    }
    scheduleRvfc();
  };

  const reset = () => {
    prevDecoded = null;
    prevPresented = null;
    stalledDecoded = 0;
    stalledChecks = 0;
    stage = 0;
  };

  const isEligible = () => (
    running &&
    isSessionActive() &&
    getVisibilityState() === 'visible' &&
    (typeof document === 'undefined' || typeof document.hasFocus !== 'function' || document.hasFocus()) &&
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
      const afterPresented = presentedFrames;
      if (prevDecoded === null || prevPresented === null) {
        prevDecoded = afterDecoded;
        prevPresented = afterPresented;
        return;
      }
      const deltaDecoded = afterDecoded - prevDecoded;
      const deltaPresented = afterPresented - prevPresented;
      prevDecoded = afterDecoded;
      prevPresented = afterPresented;
      const videoBroken = !(video.videoWidth > 0) || video.readyState < 2;
      if (!videoBroken && deltaPresented > 0) {
        stalledDecoded = 0;
        stalledChecks = 0;
        stage = 0;
        return;
      }
      if (deltaDecoded > 0) {
        stalledDecoded += deltaDecoded;
        stalledChecks++;
      }
      const brokenStall = videoBroken && stalledDecoded >= 3;
      const presentationStall = deltaPresented === 0 && stalledDecoded >= minDecodedDelta && stalledChecks >= requiredStallChecks;
      if (brokenStall || presentationStall) {
        stalledDecoded = 0;
        stalledChecks = 0;
        if (stage === 0) {
          stage = 1;
          // Non-destructive nudge only: never clear video.srcObject in WKWebView,
          // which collapses an active WebRTC <video> to w=0 ready=0 (black screen).
          if (typeof onNudge === 'function') {
            onNudge(afterDecoded, afterPresented);
          } else {
            onRequestKeyframe?.();
            onResumeVideo?.();
          }
          cancelRvfc();
          scheduleRvfc();
        } else if (stage === 1) {
          stage = 2;
          stop();
          onReconnect?.(afterDecoded, afterPresented);
        }
      }
    } finally {
      checking = false;
    }
  };

  const start = () => {
    if (running || !hasRvfc()) return;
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
