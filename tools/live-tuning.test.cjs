'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const html = readFileSync(path.join(__dirname, 'live-tuning.html'), 'utf8');
const script = html.match(/<script id="timing-engine">([\s\S]+?)<\/script>/);
assert.ok(script, 'Expected the self-contained timing engine');
const sandbox = { window: {} };
vm.runInNewContext(script[1], sandbox);
const { analyze, at, duration, events } = sandbox.window.Timing;
const base = Object.freeze({ capture: 30, model: 2, window: 4, interval: 1 });

test('only the second flash survives at 2 FPS, both survive at 4 FPS', () => {
  assert.equal(duration, 12);
  assert.deepEqual(Array.from(events, e => [e.start, e.end]),
    [[2.14, 2.44], [6.35, 6.75]]);
  assert.deepEqual({ ...analyze(base) }, { hits: 1, fps: 8, delayMs: 650 });
  assert.deepEqual({ ...analyze({ ...base, model: 4 }) },
    { hits: 2, fps: 16, delayMs: 755 });
});

test('overlap counts repeated submissions but each flash scores once', () => {
  const cfg = { ...base, model: 4, interval: 0.25 };
  // At 2.25 and 6.50 s, the first eligible samples are 110 and 150 ms late.
  assert.deepEqual({ ...analyze(cfg) }, { hits: 2, fps: 64, delayMs: 130 });
  assert.equal(at(cfg, 4).samples.length, 16);
  assert.equal(at(cfg, 4.249).end, 4);
  assert.equal(at(cfg, 4.25).end, 4.25);
});

test('a fast sampler cannot recover footage from gaps between clips', () => {
  const cfg = { ...base, model: 12, window: 1, interval: 4 };
  assert.deepEqual({ ...analyze(cfg) }, { hits: 0, fps: 3, delayMs: null });
  assert.deepEqual([...at(cfg, 2.3).samples], [0]);
  assert.equal(at(cfg, 4).start, 3);
});

test('capture limits sampling and timestamps identify real source frames', () => {
  const cfg = { ...base, capture: 5, model: 12 };
  assert.deepEqual(analyze(cfg), analyze({ ...cfg, model: 5 }));
  assert.equal(analyze(cfg).fps, 20);
  const samples = at(cfg, 5).samples;
  assert.equal(new Set(samples).size, 20);
  assert.equal(samples[0], 1.2);
  assert.equal(samples.at(-1), 5);
  // At 30 FPS, a 4 Hz tick at 2.25 s selects frame 67, never frame 68.
  assert.deepEqual([...at({ ...base, model: 4 }, 3).samples.slice(-4)],
    [67 / 30, 2.5, 82 / 30, 3]);
});

test('no pre-roll or future frames in playback, no wrap for longer sources', () => {
  const first = at(base, 0);
  assert.equal(first.start, 0);
  assert.deepEqual([...first.samples], [0]);
  const later = at(base, 10001.05);
  assert.equal(later.captureTime, 300031 / 30);
  assert.equal(later.end, 10001);
  assert.equal(later.start, 9997);
  assert.ok(later.samples.every(t => later.start < t && t <= later.end));
});

test('comparison profiles and previous sample arrays stay independent', () => {
  const original = at(base, 6);
  const snapshot = [...original.samples];
  const next = at(Object.freeze({ ...base, window: 1 }), 6);
  assert.deepEqual([...original.samples], snapshot);
  assert.notEqual(original.samples, next.samples);
  assert.deepEqual([...next.samples], [5.5, 6]);
});

test('guide cues only appear after a clip carries the relevant evidence', () => {
  const scene = html.match(/<script id="scene-engine">([\s\S]+?)<\/script>/);
  assert.ok(scene);
  // Path2D is only needed to construct the cursor shape. No rendering is needed here.
  const context = {window: sandbox.window, Timing: sandbox.window.Timing, Path2D: class {}};
  vm.runInNewContext(scene[1], context);
  const { cues } = context.window.Scene;
  assert.deepEqual(Array.from(cues(base), c => c.name), ['Run tests']);
  const faster = { ...base, model: 4 };
  assert.deepEqual(Array.from(cues(faster), c => c.at), [3, 7]);
  for (const cfg of [base, faster, {...base, capture: 5, model: 12, interval: 0.75},
      {...base, window: 1, interval: 4}]) {
    const visible = cues(cfg);
    assert.equal(visible.length, analyze(cfg).hits);
    for (const cue of visible) {
      const event = events[cue.row];
      assert.ok(event.start <= cue.frame && cue.frame < event.end);
      assert.ok(at(cfg, cue.at).samples.includes(cue.frame));
    }
  }
});
