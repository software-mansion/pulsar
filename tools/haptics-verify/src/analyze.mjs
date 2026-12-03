import { expectedEnvelope, patternDurationMs } from './expected.mjs';
import { STEP_MS, median, pearson, percentile, resample, responseWeightedLevel, vibrationLevel } from './signal.mjs';

// Weak Android actuators (ERMs) spin up much more slowly than an iPhone's Taptic Engine.
const MAX_LATENCY_MS = { ios: 150, android: 250 };
const SEGMENT_MS = 50;
const MIN_MISSING_TAIL_MS = 150;
const DETECTABLE_RESPONSE = 0.35;
const MATCH_CORRELATION = 0.4;
const MATCH_COVERAGE = 0.6;
const NULL_TRIALS = 100;
const BASELINE_S = 0.8;
const MIN_IN_PLACE_TRIALS = 40;
const MIN_POOLED_QUIET_S = 3;
const REALTIME_SESSION_GAP_S = 1;
const MAX_P_DETECTED = 0.05;

const CONTROL_PATTERN = { amplitude: [[0, 1], [1000, 1]], frequency: [], discrete: [] };
const SDK_FAILURES = new Set(['player-missing', 'player-skipped', 'player-start-failed', 'engine-start-failed']);

export function analyzeCapture(capture) {
  const platform = capture.header.platform === 'android' ? 'android' : 'ios';
  const maxLatencyMs = MAX_LATENCY_MS[platform];
  const plays = collectPlays(capture.events);
  const realPlays = plays.filter((p) => !p.control);
  const busy = busyWindows(capture.events, realPlays);
  const isQuiet = (t) => !busy.some(([a, b]) => t >= a && t <= b);
  const playWindows = realPlays.map((p) => [p.t + 0.05, p.t + p.durationMs / 1000 + 0.1]);

  // Two views of the same sensors: the actuator's main axis, which suits strong and transient-heavy
  // patterns, and all gyro axes equally, which catches soft ones. A play is judged on whichever view
  // stands out more from its own quiet stretches, and every quiet stretch is judged the same way, so
  // looking twice doesn't make chance vibrations look significant.
  const views = [responseWeightedLevel(capture, isQuiet, playWindows), vibrationLevel(capture, isQuiet)].map((signal) => {
    const quietLevels = signal.level.filter((_, i) => isQuiet(signal.times[i]));
    return { signal, quiet: pooledQuiet(signal, quietLevels), threshold: Math.max(6, percentile(quietLevels, 0.8) + 3) };
  });
  const quietSeconds = Math.min(...views.map((v) => v.quiet.level.length * v.quiet.stepS));
  const quietStarts = findQuietStarts(views[0].signal.times, isQuiet);

  const results = plays.map((play, index) => {
    const windowEnd = Math.min(play.t + (play.durationMs + maxLatencyMs + 200) / 1000, plays[index + 1]?.t ?? Infinity);
    const sdk = sdkOutcome(capture.events, play, windowEnd);
    const windowS = windowEnd - play.t;
    const inPlace = quietStarts
      .filter((t) => isQuietSpan(t, play.durationMs, isQuiet) && Math.abs(t - play.t) > 1)
      .slice(0, NULL_TRIALS);
    const pooled = inPlace.length >= MIN_IN_PLACE_TRIALS ? [] : spreadStarts(quietSeconds, NULL_TRIALS - inPlace.length);
    const perView = views.map(({ signal, quiet, threshold }) => {
      const trial = (source) => (t) => measure(play.pattern, t, t + windowS, sdk.stoppedAtMs, source, threshold, platform);
      const loop = pooled.length ? loopedQuiet(quiet, quietSeconds + BASELINE_S + windowS + 1) : null;
      return {
        metrics: measure(play.pattern, play.t, windowEnd, sdk.stoppedAtMs, signal, threshold, platform),
        nulls: [...inPlace.map(trial(signal)), ...pooled.map(trial(loop))],
      };
    });
    const significance = (key) => maxStatisticPValue(perView, key);
    const { best } = significance('score');
    return describe(play, perView[best].metrics, sdk, significance('score').p, significance('energy').p);
  });

  return {
    device: capture.header,
    sampleRateHz: estimateRate(capture.gyro),
    thresholdDb: +views[0].threshold.toFixed(1),
    axisWeights: views[0].signal.weights,
    plays: results,
    aggregates: aggregateByLabel(results),
    signal: views[0].signal,
  };
}

/**
 * Combines the p-values of every play of the same haptic (Fisher's method), so that a pattern too
 * soft to confirm from one play can still be confirmed from several.
 */
function aggregateByLabel(results) {
  const byLabel = new Map();
  for (const r of results) {
    if (r.control || r.realtime || r.pNull == null || r.sdkFailure) continue;
    byLabel.set(r.label, [...(byLabel.get(r.label) ?? []), r]);
  }
  return [...byLabel.entries()]
    .filter(([, plays]) => plays.length >= 2)
    .map(([label, plays]) => {
      const statistic = -2 * plays.reduce((sum, p) => sum + Math.log(p.pNull), 0);
      const pCombined = chiSquareSurvival(statistic, 2 * plays.length);
      return { label, plays: plays.length, pCombined: +pCombined.toFixed(4), felt: pCombined <= MAX_P_DETECTED };
    });
}

/**
 * Standardizes each view's statistic by its own null trials and takes the largest, for the play and for
 * every null trial alike, so the p-value stays exact however many views are compared.
 */
function maxStatisticPValue(perView, key) {
  const count = perView[0].nulls.length;
  if (count < 10) return { p: null, best: 0 };
  const standardize = perView.map(({ nulls }) => {
    const values = nulls.map((n) => n[key]);
    const mean = values.reduce((s, v) => s + v, 0) / count;
    const sd = Math.sqrt(values.reduce((s, v) => s + (v - mean) ** 2, 0) / count) || 1;
    return (v) => (v - mean) / sd;
  });
  const observed = perView.map((view, v) => standardize[v](view.metrics[key]));
  const best = observed.indexOf(Math.max(...observed));
  const nullMax = Array.from({ length: count }, (_, i) => Math.max(...perView.map((view, v) => standardize[v](view.nulls[i][key]))));
  return { p: (1 + nullMax.filter((z) => z >= observed[best]).length) / (1 + count), best };
}

function chiSquareSurvival(x, degreesOfFreedom) {
  let term = 1;
  let sum = 1;
  for (let j = 1; j < degreesOfFreedom / 2; j++) {
    term *= x / 2 / j;
    sum += term;
  }
  return Math.min(1, Math.exp(-x / 2) * sum);
}

function collectPlays(events) {
  const plays = [];
  for (const e of events) {
    if ((e.type === 'play' || e.type === 'play-audio-only') && e.pattern) {
      plays.push({ t: e.t, label: e.label, pattern: e.pattern, systemFeedback: e.type === 'play-audio-only', durationMs: patternDurationMs(e.pattern) });
    } else if (e.type === 'realtime-discrete') {
      const pattern = { amplitude: [], frequency: [], discrete: [[0, e.amplitude, e.frequency]] };
      plays.push({ t: e.t, label: 'RealtimeComposer.playDiscrete', pattern, realtime: true, durationMs: patternDurationMs(pattern) });
    } else if (e.type === 'note' && e.text === 'control-silent') {
      const pattern = plays.findLast((p) => !p.control)?.pattern ?? CONTROL_PATTERN;
      plays.push({ t: e.t + 0.4, label: 'control-silent', pattern, control: true, durationMs: patternDurationMs(pattern) });
    }
  }
  return [...plays, ...realtimeSessions(events)].sort((a, b) => a.t - b.t);
}

/** Turns each run of `RealtimeComposer.set` calls, up to its `stop`, into one stepped pattern. */
function realtimeSessions(events) {
  const sessions = [];
  let current = null;
  const close = (end) => {
    if (!current) return;
    const steps = current.sets.map((e) => [Math.round((e.t - current.t) * 1000), e]);
    const endMs = Math.round((end - current.t) * 1000);
    const curve = (key) => steps.flatMap(([ms, e], i) => [[ms, e[key]], [Math.max(ms, (steps[i + 1]?.[0] ?? endMs) - 1), e[key]]]);
    const pattern = { amplitude: curve('amplitude'), frequency: curve('frequency'), discrete: [] };
    sessions.push({ t: current.t, label: 'RealtimeComposer', pattern, realtime: true, durationMs: patternDurationMs(pattern) });
    current = null;
  };
  for (const e of events) {
    if (e.type === 'realtime-set') {
      if (current && e.t - current.sets.at(-1).t > REALTIME_SESSION_GAP_S) close(current.sets.at(-1).t + 0.1);
      current ??= { t: e.t, sets: [] };
      current.sets.push(e);
    } else if (e.type === 'realtime-stop') {
      close(e.t);
    }
  }
  close(current ? current.sets.at(-1).t + 0.1 : 0);
  return sessions;
}

function busyWindows(events, plays) {
  const windows = plays.map((p) => [p.t - 0.1, p.t + p.durationMs / 1000 + 0.6]);
  for (const e of events) {
    if (e.type.startsWith('realtime')) windows.push([e.t - 0.1, e.t + 1.0]);
  }
  return windows;
}

function findQuietStarts(times, isQuiet) {
  const starts = [];
  if (!times.length) return starts;
  for (let t = times[0] + 1; t < times.at(-1) - 1; t += 0.37) {
    if (isQuiet(t)) starts.push(t);
  }
  const stride = Math.max(1, Math.floor(starts.length / (NULL_TRIALS * 2)));
  return starts.filter((_, i) => i % stride === 0);
}

function isQuietSpan(t, durationMs, isQuiet) {
  for (let x = t - BASELINE_S; x <= t + durationMs / 1000 + 0.4; x += 0.1) if (!isQuiet(x)) return false;
  return true;
}

/**
 * The quiet parts of a view joined end to end into a loop. A capture busy with haptics may have too few
 * quiet stretches as long as a pattern; null trials are then topped up from this loop, which fits a trial
 * of any length.
 */
function pooledQuiet(signal, quietLevels) {
  const stepS = median(signal.times.slice(1, 200).map((t, i) => t - signal.times[i])) || 0.01;
  return { stepS, level: quietLevels };
}

function loopedQuiet({ stepS, level }, seconds) {
  const length = Math.ceil(seconds / stepS);
  const looped = Array.from({ length }, (_, i) => level[i % level.length]);
  return { times: looped.map((_, i) => i * stepS), level: looped };
}

function spreadStarts(quietSeconds, count) {
  if (quietSeconds < MIN_POOLED_QUIET_S) return [];
  return Array.from({ length: count }, (_, i) => BASELINE_S + (quietSeconds * i) / count);
}

function measure(pattern, start, end, stoppedAtMs, signal, globalThreshold, platform) {
  const maxLatencyMs = MAX_LATENCY_MS[platform];
  const fullExpected = expectedEnvelope(pattern, STEP_MS, platform);
  const expected = stoppedAtMs == null ? fullExpected : fullExpected.slice(0, Math.ceil(stoppedAtMs / STEP_MS));
  const measured = resample(signal, start, Math.max(1, Math.round(((end - start) * 1000) / STEP_MS)));
  const baseline = resample(signal, start - BASELINE_S, 78);
  const threshold = Math.max(globalThreshold, percentile(baseline, 0.9) + 2);
  const strongResponse = Math.max(0.15, 0.5 * Math.max(0, ...expected));

  const { lagMs, correlation, score } = bestAlignment(expected, measured, maxLatencyMs);
  const aligned = measured.slice(lagMs / STEP_MS);
  const span = aligned.slice(0, expected.length + 5);
  const energy = span.reduce((sum, v) => sum + Math.max(0, v), 0) / (span.length || 1);
  const strongSegments = segments(expected, aligned, threshold, strongResponse);
  const covered = strongSegments.filter((s) => s.felt).length;
  const aboveThreshold = span.filter((v) => v > threshold).length >= 2;
  const detected = aboveThreshold && (covered > 0 || !strongSegments.length);

  const lastFeltMs = lastIndex(span, (v) => v > threshold) * STEP_MS;
  const missingTail = missingTailStart(strongSegments);
  const total = expected.reduce((sum, v) => sum + v, 0) || 1;
  const tailShare = missingTail == null ? 0 : expected.slice(missingTail / STEP_MS).reduce((sum, v) => sum + v, 0) / total;
  const cutShort = detected && tailShare >= 0.2 && expected.length * STEP_MS - missingTail >= MIN_MISSING_TAIL_MS;

  return {
    lagMs,
    correlation,
    score,
    energy,
    aboveThreshold,
    coverage: strongSegments.length ? covered / strongSegments.length : 0,
    detected,
    detectable: Math.max(0, ...expected) >= DETECTABLE_RESPONSE,
    cutShort,
    peakDb: Math.max(...span, -Infinity),
    threshold,
    baselineNoisy: threshold > globalThreshold + 6,
    lastFeltMs: cutShort ? missingTail : lastFeltMs,
    fullExpected,
    aligned,
  };
}

function describe(play, m, sdk, pNull, pEnergy) {
  const detected = m.detected && (pNull == null || pNull <= MAX_P_DETECTED);
  const vibratedElsewhere = !detected && m.aboveThreshold && pEnergy != null && pEnergy <= MAX_P_DETECTED;
  const matches = m.correlation >= MATCH_CORRELATION || m.coverage >= MATCH_COVERAGE;

  let verdict;
  if (play.control) verdict = detected ? 'false-positive' : 'quiet';
  else if (!detected && sdk.failure) verdict = 'dropped';
  else if (detected && m.cutShort) verdict = 'partial';
  else if (detected && matches) verdict = 'played';
  else if (detected || vibratedElsewhere) verdict = 'weak-match';
  else if (m.baselineNoisy) verdict = 'inconclusive';
  else if (!m.detectable) verdict = 'below-sensitivity';
  else verdict = 'not-felt';

  return {
    t: +play.t.toFixed(3),
    label: play.label,
    control: !!play.control,
    realtime: play.realtime || undefined,
    systemFeedback: play.systemFeedback || undefined,
    verdict,
    durationMs: Math.round(play.durationMs),
    latencyMs: m.lagMs,
    correlation: +m.correlation.toFixed(2),
    pNull: pNull == null ? null : +pNull.toFixed(3),
    coverage: +m.coverage.toFixed(2),
    peakDb: Number.isFinite(m.peakDb) ? +m.peakDb.toFixed(1) : null,
    thresholdDb: +m.threshold.toFixed(1),
    feltUntilMs: detected ? m.lastFeltMs : null,
    stoppedByAppAtMs: sdk.stoppedAtMs,
    sdkFailure: sdk.failure,
    baselineNoisy: m.baselineNoisy,
    expected: m.fullExpected,
    measured: m.aligned.slice(0, m.fullExpected.length + 10),
  };
}

/**
 * Finds the actuator latency. `score` is the mean vibration level weighted by the expected response, so
 * it rewards energy at the right moments (a matched filter); `correlation` compares only the shapes.
 */
function bestAlignment(expected, measured, maxLatencyMs) {
  const weight = expected.reduce((s, v) => s + v, 0) || 1;
  const uniform = expected.every((v) => v === 0);
  let best = { lagMs: 0, correlation: -1, score: -Infinity };
  for (let lagMs = 0; lagMs <= maxLatencyMs; lagMs += STEP_MS) {
    const window = measured.slice(lagMs / STEP_MS, lagMs / STEP_MS + expected.length).map((v) => Math.max(0, v));
    const score = window.reduce((s, v, i) => s + v * (uniform ? 1 : expected[i]), 0) / (uniform ? window.length || 1 : weight);
    if (score > best.score) best = { lagMs, correlation: pearson(expected, window), score };
  }
  return best;
}

function segments(expected, measured, threshold, strongResponse) {
  const size = SEGMENT_MS / STEP_MS;
  const out = [];
  for (let i = 0; i < expected.length; i += size) {
    const strong = expected.slice(i, i + size).some((v) => v >= strongResponse);
    if (!strong) continue;
    const felt = measured.slice(Math.max(0, i - 2), i + size + 2).some((v) => v > threshold);
    out.push({ startMs: i * STEP_MS, felt });
  }
  return out;
}

/** Start of the run of strong segments at the end that were all missed, if something was felt before it. */
function missingTailStart(strongSegments) {
  let start = null;
  for (let i = strongSegments.length - 1; i >= 0 && !strongSegments[i].felt; i--) start = i;
  return start != null && start > 0 ? strongSegments[start].startMs : null;
}

function lastIndex(values, predicate) {
  for (let i = values.length - 1; i >= 0; i--) if (predicate(values[i])) return i;
  return -1;
}

function sdkOutcome(events, play, windowEnd) {
  const inside = events.filter((e) => e.t >= play.t - 0.001 && e.t < windowEnd);
  const failure = inside.find((e) => SDK_FAILURES.has(e.type));
  const stop = inside.find((e) => e.type === 'stop' && e.label === play.label);
  return {
    failure: failure ? failure.type + (failure.error ? `: ${failure.error}` : '') : null,
    stoppedAtMs: stop ? Math.round((stop.t - play.t) * 1000) : null,
  };
}

function estimateRate(samples) {
  if (samples.length < 2) return 0;
  return Math.round((samples.length - 1) / (samples.at(-1)[0] - samples[0][0]));
}
