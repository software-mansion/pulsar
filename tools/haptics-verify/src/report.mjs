import { STEP_MS } from './signal.mjs';

const VERDICT_COLORS = {
  played: '#1a7f37',
  quiet: '#1a7f37',
  partial: '#9a6700',
  'weak-match': '#9a6700',
  inconclusive: '#6e7781',
  'below-sensitivity': '#6e7781',
  'not-felt': '#cf222e',
  dropped: '#cf222e',
  'false-positive': '#cf222e',
};

const escape = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);

function chart(play, thresholdDb) {
  const width = 520;
  const height = 110;
  const maxDb = 45;
  const length = Math.max(play.measured.length, play.expected.length);
  const x = (i) => (i / Math.max(1, length - 1)) * width;
  const yDb = (v) => height - (Math.min(maxDb, Math.max(0, v)) / maxDb) * height;
  const yExp = (v) => height - v * height * 0.9;
  const pathOf = (values, y) => values.map((v, i) => `${i ? 'L' : 'M'}${x(i).toFixed(1)},${y(v).toFixed(1)}`).join('');
  const area = `${pathOf(play.expected, yExp)}L${x(play.expected.length - 1)},${height}L0,${height}Z`;
  const stop = play.stoppedByAppAtMs != null
    ? `<line x1="${x(play.stoppedByAppAtMs / STEP_MS)}" x2="${x(play.stoppedByAppAtMs / STEP_MS)}" y1="0" y2="${height}" class="stop"/>`
    : '';
  return `<svg viewBox="0 0 ${width} ${height}" role="img" aria-label="Expected and measured vibration for ${escape(play.label)}">
    <path d="${area}" class="expected"/>
    <line x1="0" x2="${width}" y1="${yDb(thresholdDb)}" y2="${yDb(thresholdDb)}" class="threshold"/>
    <path d="${pathOf(play.measured, yDb)}" class="measured"/>${stop}
  </svg>`;
}

export function renderHtml(report, title) {
  const cards = report.plays.map((p) => `
    <section class="card">
      <header>
        <h2>${escape(p.label.replace(/Preset$/, ''))}</h2>
        <span class="verdict" style="background:${VERDICT_COLORS[p.verdict]}">${p.verdict}</span>
      </header>
      ${chart(p, report.thresholdDb)}
      <p class="meta">${p.durationMs} ms · latency ${p.latencyMs} ms · correlation ${p.correlation} · coverage ${p.coverage} · peak ${p.peakDb ?? '–'} dB${p.sdkFailure ? ` · <b>SDK ${escape(p.sdkFailure)}</b>` : ''}${p.stoppedByAppAtMs != null ? ` · stopped by app at ${p.stoppedByAppAtMs} ms` : ''}${p.baselineNoisy ? ' · noisy baseline' : ''}</p>
    </section>`).join('');

  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Haptics verification · ${escape(title)}</title>
<style>
  :root { color-scheme: light dark; --fg: #1f2328; --muted: #656d76; --bg: #fff; --card: #f6f8fa; --exp: #8250df33; --meas: #0969da; }
  @media (prefers-color-scheme: dark) { :root { --fg: #e6edf3; --muted: #8d96a0; --bg: #0d1117; --card: #161b22; --exp: #a371f744; --meas: #4493f8; } }
  body { font: 14px/1.45 system-ui, sans-serif; color: var(--fg); background: var(--bg); margin: 24px; }
  h1 { font-size: 20px; margin: 0 0 4px; } .sub { color: var(--muted); margin: 0 0 20px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(min(540px, 100%), 1fr)); gap: 12px; }
  .card { background: var(--card); border-radius: 8px; padding: 10px 10px 4px; }
  .card header { display: flex; gap: 8px; align-items: center; justify-content: space-between; }
  .card h2 { font-size: 15px; margin: 0; }
  .verdict { color: #fff; border-radius: 10px; padding: 1px 8px; font-size: 12px; font-weight: 600; }
  .meta { color: var(--muted); font-size: 12px; margin: 4px 0; }
  svg { display: block; width: 100%; height: auto; }
  .expected { fill: var(--exp); } .measured { fill: none; stroke: var(--meas); stroke-width: 1.5; }
  .threshold { stroke: var(--muted); stroke-dasharray: 4 3; } .stop { stroke: #cf222e; stroke-width: 1.5; }
</style></head><body>
<h1>Haptics verification</h1>
<p class="sub">${escape(report.device.model)} · ${escape(report.device.os)} · ${report.sampleRateHz} Hz · threshold ${report.thresholdDb} dB (dashed) · purple: expected response from the pattern · blue: measured vibration, aligned by latency</p>
<div class="grid">${cards}</div>
</body></html>`;
}
