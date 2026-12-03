import assert from 'node:assert/strict';
import { test } from 'node:test';
import { analyzeCapture } from '../src/analyze.mjs';
import { parseCapture } from '../src/capture.mjs';
import { responseAt } from '../src/expected.mjs';

const HAMMER = {
  amplitude: [[0, 0], [8, 0.75], [90, 0.05], [180, 0], [220, 0.8], [310, 0.05], [380, 0], [420, 0.88], [508, 0.05], [550, 0], [590, 0.92], [678, 0.05], [710, 0], [740, 1], [816, 0.05], [840, 0], [870, 1], [950, 0.05], [1050, 0]],
  frequency: [[0, 0.28], [1050, 0.28]],
  discrete: [[0, 0.75, 0.3], [220, 0.8, 0.32], [420, 0.88, 0.3], [590, 0.92, 0.32], [740, 1, 0.3], [870, 1, 0.3]],
};
const LATENCY_S = 0.06;

function random(seed) {
  let state = seed;
  return () => {
    state = (state * 1664525 + 1013904223) % 4294967296;
    return state / 4294967296;
  };
}

/**
 * Builds a capture like the SDK writes: gyro noise at 100 Hz, plus aliased actuator jitter that follows
 * each scripted haptic's pattern after the actuator latency, until `feltUntilMs`.
 */
function synthesize(script, { platform = 'ios', rateHz = 100, latencyS = LATENCY_S } = {}) {
  const next = random(7);
  const gaussian = () => Math.sqrt(-2 * Math.log(next() + 1e-12)) * Math.cos(2 * Math.PI * next());
  const lines = [`H ${JSON.stringify({ model: 'test', os: 'test', platform })}`];
  const end = Math.max(...script.map((s) => s.t)) + 4;
  for (let t = 0; t < end; t += 1 / rateHz) {
    let gain = 1;
    for (const s of script.filter((entry) => !entry.control)) {
      const ms = (t - s.t - latencyS) * 1000;
      if (s.felt !== false && ms >= 0 && ms < (s.feltUntilMs ?? Infinity)) gain = Math.max(gain, 10 ** ((32 * responseAt(s.pattern, ms, platform)) / 20));
    }
    const noise = 0.003;
    lines.push(`G ${t.toFixed(4)} ${(noise * gaussian()).toFixed(6)} ${(noise * gaussian()).toFixed(6)} ${(noise * gain * gaussian()).toFixed(6)}`);
    if (platform === 'android') lines.push(`A ${(t + 0.0013).toFixed(4)} ${(0.01 * gaussian()).toFixed(6)} ${(0.01 * gaussian()).toFixed(6)} ${(1 + 0.01 * gaussian()).toFixed(6)}`);
  }
  for (const s of script) {
    if (s.control) {
      lines.push(`E ${JSON.stringify({ t: s.t, type: 'note', text: 'control-silent' })}`);
      continue;
    }
    lines.push(`E ${JSON.stringify({ t: s.t, type: 'play', label: s.label, pattern: s.pattern })}`);
    if (s.sdkEvent) lines.push(`E ${JSON.stringify({ t: s.t + 0.001, type: s.sdkEvent })}`);
    if (s.realtimeTap) {
      lines.pop();
      lines.push(`E ${JSON.stringify({ t: s.t, type: 'realtime-discrete', amplitude: s.realtimeTap, frequency: 0.5 })}`);
    }
    if (s.stopAtMs) lines.push(`E ${JSON.stringify({ t: s.t + s.stopAtMs / 1000, type: 'stop', label: s.label })}`);
  }
  return parseCapture(lines.join('\n'));
}

function verdicts(script) {
  return analyzeCapture(synthesize(script)).plays.map((p) => p.verdict);
}

const quietSession = (scenario) => [
  { t: 3, label: 'Hammer', pattern: HAMMER },
  { t: 12, label: 'Hammer', pattern: HAMMER, ...scenario },
  { t: 21, label: 'Hammer', pattern: HAMMER },
];

test('a haptic that vibrated in the expected shape is played', () => {
  assert.deepEqual(verdicts(quietSession({})), ['played', 'played', 'played']);
});

test('a haptic the sensors did not see is not felt', () => {
  assert.equal(verdicts(quietSession({ felt: false }))[1], 'not-felt');
});

test('a haptic the SDK failed to start is dropped', () => {
  assert.equal(verdicts(quietSession({ felt: false, sdkEvent: 'player-missing' }))[1], 'dropped');
});

test('a haptic that stopped vibrating half way through is partial', () => {
  const report = analyzeCapture(synthesize(quietSession({ feltUntilMs: 500 })));
  assert.equal(report.plays[1].verdict, 'partial');
  assert.ok(Math.abs(report.plays[1].feltUntilMs - 550) <= 100, `felt until ${report.plays[1].feltUntilMs}`);
});

test('a haptic the app stopped is compared only up to the stop', () => {
  const report = analyzeCapture(synthesize(quietSession({ feltUntilMs: 500, stopAtMs: 500 })));
  assert.equal(report.plays[1].verdict, 'played');
  assert.equal(report.plays[1].stoppedByAppAtMs, 500);
});

test('silence where nothing played is quiet', () => {
  assert.deepEqual(verdicts([...quietSession({}), { t: 30, control: true }]).at(-1), 'quiet');
});

test('a pattern too weak for the sensors is below sensitivity rather than not felt', () => {
  const whisper = { amplitude: [[0, 0.1], [500, 0.1]], frequency: [[0, 0.5], [500, 0.5]], discrete: [] };
  assert.equal(verdicts(quietSession({ pattern: whisper, felt: false }))[1], 'below-sensitivity');
});

test('the actuator latency is recovered', () => {
  const report = analyzeCapture(synthesize(quietSession({})));
  for (const play of report.plays) assert.ok(Math.abs(play.latencyMs - LATENCY_S * 1000) <= 20, `latency ${play.latencyMs}`);
});

test('an Android capture at 200 Hz with a slow actuator is analyzed the same way', () => {
  const options = { platform: 'android', rateHz: 200, latencyS: 0.2 };
  const report = analyzeCapture(synthesize(quietSession({ felt: false }), options));
  assert.deepEqual(report.plays.map((p) => p.verdict), ['played', 'not-felt', 'played']);
  assert.ok(Math.abs(report.plays[0].latencyMs - 200) <= 20, `latency ${report.plays[0].latencyMs}`);
});

test('a RealtimeComposer tap is judged like a one-tap pattern', () => {
  const tap = { amplitude: [], frequency: [], discrete: [[0, 1, 0.5]] };
  const report = analyzeCapture(synthesize([...quietSession({}), { t: 30, pattern: tap, realtimeTap: 1 }, { t: 34, pattern: tap, realtimeTap: 1, felt: false }]));
  const taps = report.plays.filter((p) => p.label === 'RealtimeComposer.playDiscrete');
  assert.deepEqual(taps.map((p) => p.verdict), ['played', 'not-felt']);
});

test('repeated plays of one haptic are combined into one verdict', () => {
  const report = analyzeCapture(synthesize(quietSession({})));
  assert.deepEqual(report.aggregates.map(({ label, plays, felt }) => ({ label, plays, felt })), [{ label: 'Hammer', plays: 3, felt: true }]);
});

test('a long haptic is still confirmed in a capture with no quiet stretch as long as it', () => {
  const drone = { amplitude: [[0, 0.8], [3000, 0.8]], frequency: [[0, 0.5], [3000, 0.5]], discrete: [] };
  const script = Array.from({ length: 6 }, (_, i) => ({ t: 3 + 4 * i, label: 'Drone', pattern: drone }));
  assert.deepEqual(verdicts(script), Array(6).fill('played'));
});
