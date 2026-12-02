import fs from 'node:fs';

export function readCapture(path) {
  return parseCapture(fs.readFileSync(path, 'utf8'));
}

export function parseCapture(text) {
  const capture = { header: {}, accelerometer: [], gyro: [], events: [] };
  for (const line of text.split('\n')) {
    const kind = line[0];
    const body = line.slice(2);
    if (kind === 'A') capture.accelerometer.push(body.split(' ').map(Number));
    else if (kind === 'G') capture.gyro.push(body.split(' ').map(Number));
    else if (kind === 'E') capture.events.push(JSON.parse(body));
    else if (kind === 'H') capture.header = JSON.parse(body);
  }
  return capture;
}
