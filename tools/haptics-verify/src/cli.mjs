#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import { analyzeCapture } from './analyze.mjs';
import { readCapture } from './capture.mjs';
import { renderHtml } from './report.mjs';

const IOS_CAPTURE_PATH = 'Library/Caches/PulsarSensorCapture/session.log';
const ANDROID_PROPERTY = 'debug.pulsar.sensor_capture';
const ANDROID_CAPTURE_PATH = 'PulsarSensorCapture/session.log';
const FAILING = new Set(['not-felt', 'dropped', 'partial', 'weak-match', 'false-positive']);

const USAGE = `Usage:
  haptics-verify enable|disable --platform android [--device <serial>]
  haptics-verify pull --bundle <bundle id | package> [--platform ios|android] [--device <udid | serial>] [--out capture.log]
  haptics-verify analyze <capture.log> [--json] [--html report.html] [--expect played|silent]

The Pulsar SDK records a capture when it is switched on:
  iOS      launch the app with \`-PulsarSensorCapture YES\` (read at launch)
  Android  \`haptics-verify enable --platform android\` (adb setprop ${ANDROID_PROPERTY} 1; picked up
           within ~2 s while haptics play, no relaunch needed)
\`analyze\` exits with 1 when a haptic the SDK reported as played was not felt, felt only in part or
matched the expected shape poorly; \`--expect silent\` inverts that, for checking that nothing played.`;

const [command, ...rest] = process.argv.slice(2);
const { values, positionals } = parseArgs({
  args: rest,
  allowPositionals: true,
  options: {
    platform: { type: 'string', default: 'ios' },
    device: { type: 'string' },
    bundle: { type: 'string' },
    out: { type: 'string' },
    json: { type: 'boolean' },
    html: { type: 'string' },
    expect: { type: 'string', default: 'played' },
  },
});

if (command === 'pull') pull();
else if (command === 'analyze') analyze();
else if ((command === 'enable' || command === 'disable') && values.platform === 'android') {
  adb(['shell', 'setprop', ANDROID_PROPERTY, command === 'enable' ? '1' : '0']);
} else {
  console.error(USAGE);
  process.exit(2);
}

function adb(args, options = { stdio: ['ignore', 'inherit', 'inherit'] }) {
  return execFileSync('adb', [...(values.device ? ['-s', values.device] : []), ...args], options);
}

function pull() {
  if (!values.bundle || (values.platform === 'ios' && !values.device)) {
    console.error(USAGE);
    process.exit(2);
  }
  const out = path.resolve(values.out ?? 'capture.log');
  if (values.platform === 'android') pullAndroid(out);
  else pullIos(out);
  console.log(out);
}

function pullIos(out) {
  execFileSync('xcrun', [
    'devicectl', 'device', 'copy', 'from',
    '--device', values.device,
    '--domain-type', 'appDataContainer',
    '--domain-identifier', values.bundle,
    '--source', IOS_CAPTURE_PATH,
    '--destination', out,
  ], { stdio: ['ignore', 'ignore', 'inherit'] });
}

// The SDK writes to the app's shared-storage files dir when there is one, else to its cache dir,
// which only `run-as` can read (debuggable builds).
function pullAndroid(out) {
  try {
    adb(['pull', `/sdcard/Android/data/${values.bundle}/files/${ANDROID_CAPTURE_PATH}`, out], { stdio: 'ignore' });
  } catch {
    fs.writeFileSync(out, adb(['exec-out', 'run-as', values.bundle, 'cat', `cache/${ANDROID_CAPTURE_PATH}`], { maxBuffer: 256 * 1024 * 1024 }));
  }
}

function analyze() {
  const file = positionals[0];
  if (!file) {
    console.error(USAGE);
    process.exit(2);
  }
  const report = analyzeCapture(readCapture(file));

  if (values.html) fs.writeFileSync(values.html, renderHtml(report, path.basename(file)));
  if (values.json) {
    const { signal, ...rest } = report;
    console.log(JSON.stringify({ ...rest, plays: rest.plays.map(({ expected, measured, ...p }) => p) }, null, 2));
  } else {
    printTable(report);
  }

  const plays = report.plays.filter((p) => !p.control);
  const failed = values.expect === 'silent'
    ? plays.filter((p) => !['not-felt', 'dropped', 'below-sensitivity'].includes(p.verdict))
    : plays.filter((p) => FAILING.has(p.verdict));
  process.exit(failed.length || report.plays.some((p) => p.verdict === 'false-positive') ? 1 : 0);
}

function printTable(report) {
  const { device, sampleRateHz, thresholdDb, axisWeights } = report;
  console.log(`${device.model} ${device.os} · ${sampleRateHz} Hz · threshold ${thresholdDb} dB`);
  const topAxes = Object.entries(axisWeights).filter(([, w]) => w > 0.05).sort((a, b) => b[1] - a[1]);
  console.log(`axes: ${topAxes.map(([n, w]) => `${n} ${(w * 100).toFixed(0)}%`).join(', ')}\n`);
  const columns = ['label', 'verdict', 'dur', 'lag', 'corr', 'p', 'cover', 'peak', 'felt to', 'notes'];
  const rows = report.plays.map((p) => [
    p.label.replace(/Preset$/, ''),
    p.verdict,
    `${p.durationMs}`,
    `${p.latencyMs}`,
    p.correlation.toFixed(2),
    p.pNull == null ? '-' : p.pNull.toFixed(2),
    p.coverage.toFixed(2),
    p.peakDb == null ? '-' : p.peakDb.toFixed(0),
    p.feltUntilMs == null ? '-' : `${p.feltUntilMs}`,
    [
      p.sdkFailure && `sdk ${p.sdkFailure}`,
      p.stoppedByAppAtMs != null && `stopped by app at ${p.stoppedByAppAtMs} ms`,
      p.baselineNoisy && 'noisy baseline',
      p.systemFeedback && 'UIKit feedback',
    ].filter(Boolean).join('; '),
  ]);
  const widths = columns.map((c, i) => Math.max(c.length, ...rows.map((r) => r[i].length)));
  const line = (cells) => cells.map((c, i) => (i < 2 || i === 9 ? c.padEnd(widths[i]) : c.padStart(widths[i]))).join('  ');
  console.log(line(columns));
  rows.forEach((r) => console.log(line(r)));
  if (report.aggregates.length) {
    console.log('\nrepeated plays combined:');
    for (const a of report.aggregates) {
      console.log(`  ${a.label.replace(/Preset$/, '')} ×${a.plays}: ${a.felt ? 'felt' : 'not confirmed'} (p ${a.pCombined})`);
    }
  }
}
