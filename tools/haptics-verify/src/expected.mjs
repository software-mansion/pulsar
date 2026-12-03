export const TRANSIENT_MS = 40;

// Intensity below which the motion sensors stop seeing the actuator, by sharpness, measured with the
// Sensor Lab amplitude sweep on one phone per platform.
const FLOORS = {
  // iPhone 14: low sharpness (a low actuator frequency) is attenuated most, and a 40 ms transient needs
  // more intensity than a sustained vibration.
  ios: {
    continuous: [[0, 0.4], [0.5, 0.2], [1, 0.15]],
    transient: [[0, 0.45], [0.5, 0.45], [1, 0.3]],
  },
  // Pixel 10: its sensors see almost the whole range, sharp transients best.
  android: {
    continuous: [[0, 0.05], [0.5, 0.1], [1, 0.15]],
    transient: [[0, 0.2], [0.5, 0.15], [1, 0.05]],
  },
};

export function patternDurationMs(pattern) {
  const times = [
    ...pattern.amplitude.map(([t]) => t),
    ...pattern.discrete.map(([t]) => t + TRANSIENT_MS),
  ];
  return times.length ? Math.max(...times) : 0;
}

function interpolate(points, t, outside = 0) {
  if (!points.length) return outside;
  if (t < points[0][0] || t > points.at(-1)[0]) return outside;
  for (let i = 1; i < points.length; i++) {
    const [t0, v0] = points[i - 1];
    const [t1, v1] = points[i];
    if (t <= t1) return t1 === t0 ? v1 : v0 + ((v1 - v0) * (t - t0)) / (t1 - t0);
  }
  return points.at(-1)[1];
}

function response(intensity, floor) {
  return Math.min(1, Math.max(0, (intensity - floor) / (1 - floor)));
}

/** How strongly the motion sensors are expected to respond at `t` ms, from 0 (not at all) to 1. */
export function responseAt(pattern, t, platform = 'ios') {
  const floors = FLOORS[platform];
  const sharpness = interpolate(pattern.frequency, Math.min(t, pattern.frequency.at(-1)?.[0] ?? 0), 0.5);
  let value = response(interpolate(pattern.amplitude, t), interpolate(floors.continuous, sharpness));
  for (const [time, amplitude, transientSharpness] of pattern.discrete) {
    if (t >= time && t < time + TRANSIENT_MS) {
      value = Math.max(value, response(amplitude, interpolate(floors.transient, transientSharpness)));
    }
  }
  return value;
}

export function expectedEnvelope(pattern, stepMs, platform = 'ios') {
  const length = Math.ceil(patternDurationMs(pattern) / stepMs) + 1;
  return Array.from({ length }, (_, i) => responseAt(pattern, i * stepMs, platform));
}
