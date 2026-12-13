import { test } from 'node:test';
import assert from 'node:assert/strict';
import guard from '../lib/ui-guard.js';

// Computed style of an ordinary visible element, as Chrome reports it.
const visible = {
  display: 'block', visibility: 'visible', opacity: '1', filter: 'none', backdropFilter: 'none',
  webkitBackdropFilter: 'none', zoom: '1', clipPath: 'none', clip: 'auto',
  transform: 'none', translate: 'none', scale: 'none', rotate: 'none', maskImage: 'none', webkitMaskImage: 'none',
  mixBlendMode: 'normal', contentVisibility: 'visible', pointerEvents: 'auto',
};
const item = { left: 100, top: 200, right: 340, bottom: 230, width: 240, height: 30 };
const menu = { left: 96, top: 196, right: 344, bottom: 300, width: 248, height: 104 };
const state = (overrides = {}) => ({
  connected: true, inTopLayer: true, topLayerChanged: false,
  styles: [visible, visible, visible, visible], rects: [item, menu], viewport: { width: 1280, height: 800 },
  ...overrides,
});
const click = { x: 150, y: 215, time: 1000 };
const shownAt = 1000 - guard.MIN_VISIBLE_MS;

test('accepts a click on a visible, settled control', () => {
  assert.equal(guard.clickProblem(state(), click, shownAt), null);
  assert.equal(guard.visibilityProblem(state()), null);
});

test('refuses when the host left the page or the top layer, or something entered the top layer after it', () => {
  assert.equal(guard.clickProblem(state({ connected: false }), click, shownAt), 'detached');
  assert.equal(guard.clickProblem(state({ inTopLayer: false }), click, shownAt), 'not-top-layer');
  assert.equal(guard.clickProblem(state({ topLayerChanged: true }), click, shownAt), 'top-layer-changed');
});

test('refuses any style on the control or an ancestor that can hide or disguise it', () => {
  const cases = {
    opacity: { opacity: '0' },
    'opacity ': { opacity: '0.99' },
    visibility: { visibility: 'hidden' },
    display: { display: 'none' },
    filter: { filter: 'opacity(0)' },
    'backdrop-filter': { backdropFilter: 'blur(4px)' },
    'backdrop-filter ': { webkitBackdropFilter: 'blur(4px)' },
    zoom: { zoom: '0.5' },
    'zoom ': { zoom: '2' },
    'zoom  ': { zoom: '50%' },
    'clip-path': { clipPath: 'inset(50%)' },
    clip: { clip: 'rect(0px, 0px, 0px, 0px)' },
    transform: { transform: 'matrix(0.01, 0, 0, 0.01, 0, 0)' },
    'transform ': { scale: '0.01' },
    mask: { maskImage: 'linear-gradient(transparent, transparent)' },
    'blend-mode': { mixBlendMode: 'multiply' },
    'content-visibility': { contentVisibility: 'hidden' },
  };
  for (const [reason, override] of Object.entries(cases)) {
    for (const depth of [0, 2, 3]) { // the control, the shadow host, the document root
      const styles = [visible, visible, visible, visible];
      styles[depth] = { ...visible, ...override };
      assert.equal(guard.clickProblem(state({ styles }), click, shownAt), reason.trim(), `${reason} at depth ${depth}`);
    }
  }
  const noPointer = [{ ...visible, pointerEvents: 'none' }, visible];
  assert.equal(guard.visibilityProblem(state({ styles: noPointer })), 'pointer-events');
  assert.equal(guard.visibilityProblem(state({ styles: [] })), 'no-styles');
});

test('refuses controls that are tiny or not fully on screen', () => {
  const tiny = { ...item, right: item.left + 5, width: 5 };
  assert.equal(guard.clickProblem(state({ rects: [tiny, menu] }), click, shownAt), 'too-small');
  const below = { ...menu, top: 760, bottom: 864 };
  assert.equal(guard.clickProblem(state({ rects: [item, below] }), click, shownAt), 'off-screen');
  const left = { ...item, left: -10, right: 230 };
  assert.equal(guard.visibilityProblem(state({ rects: [left] })), 'off-screen');
});

test('refuses clicks outside the control or too soon after it appeared', () => {
  assert.equal(guard.clickProblem(state(), { ...click, y: 250 }, shownAt), 'outside-control');
  assert.equal(guard.clickProblem(state(), { ...click, x: 0, y: 0 }, shownAt), 'outside-control');
  assert.equal(guard.clickProblem(state(), click, shownAt + 1), 'too-soon');
  // A double-click on a decoy: the second click lands ~100 ms after the menu appeared.
  assert.equal(guard.clickProblem(state(), { ...click, time: 1100 }, 1000), 'too-soon');
});

test('allows neutral zoom values and refuses occluded controls in both click and visibility checks', () => {
  for (const zoom of ['1', 'normal', '', undefined]) {
    const styles = [{ ...visible, zoom }, visible, visible, visible];
    assert.equal(guard.visibilityProblem(state({ styles })), null);
    assert.equal(guard.clickProblem(state({ styles }), click, shownAt), null);
  }
  assert.equal(guard.visibilityProblem(state({ topHitMatchesHost: true })), null);
  assert.equal(guard.clickProblem(state({ topHitMatchesHost: true }), click, shownAt), null);
  // A re-promoted modal <dialog> painted above our host must fail both acceptClick and post-IPC stillVisible.
  assert.equal(guard.clickProblem(state({ topHitMatchesHost: false }), click, shownAt), 'occluded');
  assert.equal(guard.visibilityProblem(state({ topHitMatchesHost: false })), 'occluded');
});
