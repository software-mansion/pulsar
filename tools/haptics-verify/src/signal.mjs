export const STEP_MS = 10;

export const median = (values) => {
  if (!values.length) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[sorted.length >> 1];
};

export const percentile = (values, p) => {
  if (!values.length) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor(p * sorted.length))];
};

const db = (power) => 10 * Math.log10(Math.max(power, 1e-12));

/**
 * Turns raw sensor samples into one vibration level per sample, in dB over the quiet noise floor.
 *
 * At ~100 Hz the actuator's vibration (150–250 Hz) is aliased, so it shows up as wide-band
 * sample-to-sample jitter rather than at its own frequency. The first difference keeps that jitter
 * and drops slow motion (gravity, the phone being moved). Each gyroscope axis is normalized by its
 * own quiet noise and the three are summed with equal weight: which axis the actuator shakes most
 * depends on sharpness and on taps versus sustained vibration, so favouring the strongest axis loses
 * soft haptics. The accelerometer adds more noise than signal and is used only without a gyroscope.
 */
export function vibrationLevel(capture, isQuiet) {
  const samples = capture.gyro.length >= 3 ? capture.gyro : capture.accelerometer;
  const sensor = samples === capture.gyro ? 'gyro' : 'accelerometer';
  const times = samples.map((s) => s[0]);
  const quiet = times.map(isQuiet);

  const axes = [1, 2, 3].map((axis) => {
    const jitter = samples.map((s, i) => (i ? (s[axis] - samples[i - 1][axis]) ** 2 : 0));
    const floor = median(jitter.filter((_, i) => quiet[i])) || median(jitter) || 1;
    return jitter.map((v) => v / floor);
  });

  const combined = times.map((_, i) => (axes[0][i] + axes[1][i] + axes[2][i]) / 3);
  const smoothed = combined.map((_, i) => mean(combined.slice(Math.max(0, i - 1), i + 2)));
  const quietFloor = median(smoothed.filter((_, i) => quiet[i])) || 1;
  return {
    times,
    level: smoothed.map((v) => db(v / quietFloor)),
    weights: Object.fromEntries(['x', 'y', 'z'].map((a) => [`${sensor}.${a}`, 0.333])),
  };
}

/**
 * Like `vibrationLevel`, but each axis of both sensors is weighted by how much it responded to the
 * haptics in this capture. That concentrates on the actuator's main axis, which suits strong and
 * transient-heavy patterns better than the equal mix.
 */
export function responseWeightedLevel(capture, isQuiet, playWindows) {
  const series = [];
  for (const [sensor, samples] of [['gyro', capture.gyro], ['accelerometer', capture.accelerometer]]) {
    if (samples.length < 3) continue;
    for (const axis of [1, 2, 3]) {
      const jitter = samples.map((s, i) => (i ? (s[axis] - samples[i - 1][axis]) ** 2 : 0));
      series.push({ name: `${sensor}.${'xyz'[axis - 1]}`, times: samples.map((s) => s[0]), jitter });
    }
  }

  const times = series[0].times;
  const quiet = times.map(isQuiet);
  const windows = playWindows.map(([a, b]) => [nearestIndex(times, a), nearestIndex(times, b)]);

  const axes = series.map(({ name, jitter, times: own }) => {
    const resampled = own === times ? jitter : times.map((t) => jitter[nearestIndex(own, t)]);
    const floor = median(resampled.filter((_, i) => quiet[i])) || median(resampled) || 1;
    const normalized = resampled.map((v) => v / floor);
    const responses = windows.map(([a, b]) => db(mean(normalized.slice(a, b + 1))) - db(median(normalized.slice(Math.max(0, a - 80), a)) || 1));
    return { name, normalized, weight: Math.max(0, median(responses) - 1) ** 2 };
  });

  let total = axes.reduce((s, a) => s + a.weight, 0);
  if (total === 0) {
    axes.forEach((a) => (a.weight = a.name.startsWith('gyro') ? 1 : 0));
    total = 3;
  }

  const combined = times.map((_, i) => axes.reduce((s, a) => s + a.weight * a.normalized[i], 0) / total);
  const smoothed = combined.map((_, i) => mean(combined.slice(Math.max(0, i - 1), i + 2)));
  const quietFloor = median(smoothed.filter((_, i) => quiet[i])) || 1;
  return {
    times,
    level: smoothed.map((v) => db(v / quietFloor)),
    weights: Object.fromEntries(axes.map((a) => [a.name, +(a.weight / total).toFixed(3)])),
  };
}

function mean(values) {
  return values.length ? values.reduce((s, v) => s + v, 0) / values.length : 0;
}

function nearestIndex(sorted, t) {
  let lo = 0;
  let hi = sorted.length - 1;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (sorted[mid] < t) lo = mid + 1;
    else hi = mid;
  }
  return lo > 0 && t - sorted[lo - 1] < sorted[lo] - t ? lo - 1 : lo;
}

/** Samples `level` on a regular grid starting at `start` seconds. */
export function resample(signal, start, count) {
  const out = [];
  let j = 0;
  for (let i = 0; i < count; i++) {
    const t = start + (i * STEP_MS) / 1000;
    while (j < signal.times.length - 1 && signal.times[j + 1] <= t) j++;
    out.push(j < signal.times.length && Math.abs(signal.times[j] - t) < 0.05 ? signal.level[j] : 0);
  }
  return out;
}

export function pearson(a, b) {
  const n = Math.min(a.length, b.length);
  if (n < 3) return 0;
  let ma = 0;
  let mb = 0;
  for (let i = 0; i < n; i++) {
    ma += a[i];
    mb += b[i];
  }
  ma /= n;
  mb /= n;
  let cov = 0;
  let va = 0;
  let vb = 0;
  for (let i = 0; i < n; i++) {
    cov += (a[i] - ma) * (b[i] - mb);
    va += (a[i] - ma) ** 2;
    vb += (b[i] - mb) ** 2;
  }
  return va && vb ? cov / Math.sqrt(va * vb) : 0;
}
