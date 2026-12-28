export function summarizeRtcStats(stats) {
  if (!stats) return null;
  let rxBytes = 0;
  let decFrames = 0;
  let selectedPairId = null;
  let bestPair = null;
  let bestRank = -1;
  const local = new Set();
  const remote = new Set();
  const pairRank = (p) => {
    if (p.selected) return 6;
    if (p.nominated && p.state === 'succeeded') return 5;
    if (p.state === 'succeeded') return 4;
    if (p.nominated) return 3;
    if (p.state === 'in-progress') return 2;
    if (p.state === 'failed') return 1;
    return 0;
  };
  for (const r of stats.values()) {
    if (r.type === 'inbound-rtp' && (r.kind === 'video' || r.mediaType === 'video')) {
      rxBytes = Number(r.bytesReceived || 0);
      decFrames = Number(r.framesDecoded || 0);
    } else if (r.type === 'transport' && r.selectedCandidatePairId) {
      selectedPairId = r.selectedCandidatePairId;
    } else if (r.type === 'candidate-pair') {
      const rank = pairRank(r);
      if (rank > bestRank) {
        bestRank = rank;
        bestPair = r;
      }
    } else if (r.type === 'local-candidate') {
      local.add(`${r.candidateType || '?'}/${r.protocol || '?'}`);
    } else if (r.type === 'remote-candidate') {
      remote.add(`${r.candidateType || '?'}/${r.protocol || '?'}`);
    }
  }
  const pair = (selectedPairId && stats.get?.(selectedPairId)) || bestPair;
  let pairStr = 'none';
  if (pair) {
    const lc = pair.localCandidateId ? stats.get?.(pair.localCandidateId) : null;
    const rc = pair.remoteCandidateId ? stats.get?.(pair.remoteCandidateId) : null;
    const proto = lc?.protocol || rc?.protocol || '?';
    pairStr = `${pair.state || 'unknown'}(${lc?.candidateType || '?'}->${rc?.candidateType || '?'},${proto})`;
  }
  return [
    `rxBytes=${rxBytes}`,
    `decFrames=${decFrames}`,
    `pair=${pairStr}`,
    `local=${local.size ? [...local].join('+') : 'none'}`,
    `remote=${remote.size ? [...remote].join('+') : 'none'}`,
  ].join(', ');
}

export function classifyDropSource(dropped, packetsLost) {
  if (!Number.isFinite(dropped) || dropped <= 0) return '';
  if (!Number.isFinite(packetsLost) || packetsLost <= 0) return 'local';
  if (dropped > packetsLost * 4) return 'local+net';
  return 'net';
}

export function formatDropSummary(dropped, packetsLost, decodeFpsCap = null) {
  const count = Number.isFinite(dropped) && dropped > 0 ? Math.round(dropped) : 0;
  const cap = Number.isFinite(decodeFpsCap) && decodeFpsCap > 0 ? Math.round(decodeFpsCap) : null;
  if (count === 0) return cap !== null ? `drop 0 · CPU→${cap}fps` : 'drop 0';
  const source = classifyDropSource(count, packetsLost);
  const detail = cap !== null ? `${source} · CPU→${cap}fps` : source;
  return `drop ${count} (${detail})`;
}

export function createDecodeBackoff({
  downStreakRequired = 2,
  recoverTicks = 12,
  cooldownTicks = 4,
} = {}) {
  let cap = null;
  let downStreak = 0;
  let cleanStreak = 0;
  let cooldown = 0;
  return {
    getCap() {
      return cap;
    },
    reset() {
      const changed = cap !== null;
      cap = null;
      downStreak = 0;
      cleanStreak = 0;
      cooldown = 0;
      return { changed, cap: null };
    },
    sample({
      eligible = true,
      baseFps = 60,
      framesDroppedDelta = 0,
      lossPct = 0,
      pktsDelta = 0,
      decodeMs = null,
    } = {}) {
      if (!eligible || !Number.isFinite(baseFps) || baseFps <= 30) {
        return this.reset();
      }
      if (cooldown > 0) cooldown--;
      const dropped = Number.isFinite(framesDroppedDelta) ? framesDroppedDelta : 0;
      const loss = Number.isFinite(lossPct) ? lossPct : 0;
      const pkts = Number.isFinite(pktsDelta) ? pktsDelta : 0;
      const dec = Number.isFinite(decodeMs) ? decodeMs : null;
      const localOverload =
        loss < 1 &&
        pkts >= 10 &&
        (dropped >= 3 || (dropped >= 2 && dec !== null && dec >= 16));
      if (localOverload) {
        cleanStreak = 0;
        downStreak++;
        if (downStreak >= downStreakRequired && cooldown === 0) {
          const current = cap !== null ? Math.min(cap, baseFps) : baseFps;
          const nextCap = current > 60 ? 60 : current > 30 ? 30 : null;
          if (nextCap !== null && nextCap !== cap) {
            cap = nextCap;
            downStreak = 0;
            cooldown = cooldownTicks;
            return { changed: true, cap };
          }
        }
        return { changed: false, cap };
      }
      downStreak = 0;
      if (cap !== null) {
        const clean = dropped === 0 && (dec === null || dec < 14);
        if (clean) {
          cleanStreak++;
          if (cleanStreak >= recoverTicks) {
            const nextCap = cap < 60 && baseFps > 60 ? 60 : null;
            cap = nextCap;
            cleanStreak = 0;
            cooldown = cooldownTicks;
            return { changed: true, cap };
          }
        } else {
          cleanStreak = 0;
        }
      }
      return { changed: false, cap };
    },
  };
}

export async function readInboundVideoDiag(pc, onStats) {
  try {
    const stats = await pc.getStats();
    onStats?.(stats, pc);
    for (const report of stats.values()) {
      if (report.type === 'inbound-rtp' && (report.kind === 'video' || report.mediaType === 'video')) {
        const codec = report.codecId ? stats.get?.(report.codecId)?.mimeType || '' : '';
        return {
          framesDecoded: typeof report.framesDecoded === 'number' ? report.framesDecoded : null,
          framesReceived: Number(report.framesReceived || 0),
          packetsReceived: Number(report.packetsReceived || 0),
          packetsLost: Number(report.packetsLost || 0),
          codec,
        };
      }
    }
  } catch {}
  return null;
}
