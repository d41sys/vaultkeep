// Clickjacking guard for the inline menu, as pure decisions over computed styles and geometry, so it can be tested
// under `node --test`. Loaded as a classic content script (globalThis.VaultKeepUIGuard) and as CommonJS in tests.
//
// The page owns the DOM around our UI host, so before a click on our UI may fill anything, the clicked control must
// have been really visible: shown in the top layer, every element from the control up to the document root fully
// opaque and untransformed, the control on screen and big enough, the click inside it, and long enough after the
// control appeared that a double-click on a decoy cannot run through it.

(function (root) {
  'use strict';

  /** Minimum time a control must have been on screen before a click on it counts. */
  const MIN_VISIBLE_MS = 300;
  /** Smallest width and height, in CSS pixels, a clickable control may have. */
  const MIN_SIZE = 12;

  const isObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
  const isFiniteNumber = (v) => typeof v === 'number' && Number.isFinite(v);
  const isNone = (v) => v === undefined || v === '' || v === 'none';

  /** True only for a finite numeric opacity strictly equal to 1 (rejecting booleans, arrays, objects, blanks). */
  function isFullOpacity(value) {
    if (typeof value === 'number') return Number.isFinite(value) && value === 1;
    if (typeof value !== 'string') return false;
    const trimmed = value.trim();
    if (!/^(?:\d+(?:\.\d+)?|\.\d+)$/.test(trimmed)) return false;
    const parsed = Number(trimmed);
    return Number.isFinite(parsed) && parsed === 1;
  }

  /**
   * Why `style` (a computed style of the control or one of its ancestors) could hide or disguise it, or null.
   * Any filter, clip, mask, blend mode or transform is refused: each can make the element invisible or move it.
   */
  function styleProblem(style) {
    if (!isObject(style)) return 'invalid-style';
    if (style.display === 'none') return 'display';
    if (style.visibility !== 'visible') return 'visibility';
    if (!isFullOpacity(style.opacity)) return 'opacity';
    if (!isNone(style.filter)) return 'filter';
    if (!isNone(style.clipPath)) return 'clip-path';
    if (style.clip !== undefined && style.clip !== '' && style.clip !== 'auto') return 'clip';
    if (!isNone(style.transform) || !isNone(style.translate) || !isNone(style.scale) || !isNone(style.rotate)) return 'transform';
    if (!isNone(style.maskImage) || !isNone(style.webkitMaskImage) || !isNone(style.mask)) return 'mask';
    if (style.mixBlendMode !== undefined && style.mixBlendMode !== '' && style.mixBlendMode !== 'normal') return 'blend-mode';
    if (style.contentVisibility === 'hidden') return 'content-visibility';
    return null;
  }

  /** Why `rect` is not fully inside the `viewport` ({ width, height }) at a usable size, or null. */
  function rectProblem(rect, viewport) {
    if (!isObject(viewport) || !isFiniteNumber(viewport.width) || !isFiniteNumber(viewport.height)
        || viewport.width <= 0 || viewport.height <= 0) {
      return 'invalid-viewport';
    }
    if (!isObject(rect)) return 'invalid-rect';
    if (!isFiniteNumber(rect.left) || !isFiniteNumber(rect.top)
        || !isFiniteNumber(rect.right) || !isFiniteNumber(rect.bottom)
        || !isFiniteNumber(rect.width) || !isFiniteNumber(rect.height)) {
      return 'invalid-rect';
    }
    if (rect.right <= rect.left || rect.bottom <= rect.top || rect.width <= 0 || rect.height <= 0) {
      return 'invalid-rect';
    }
    if (rect.width < MIN_SIZE || rect.height < MIN_SIZE
        || (rect.right - rect.left) < MIN_SIZE || (rect.bottom - rect.top) < MIN_SIZE) {
      return 'too-small';
    }
    if (rect.left < 0 || rect.top < 0 || rect.right > viewport.width || rect.bottom > viewport.height) return 'off-screen';
    return null;
  }

  function contains(rect, x, y) {
    if (!isObject(rect)) return false;
    if (!isFiniteNumber(x) || !isFiniteNumber(y)) return false;
    if (!isFiniteNumber(rect.left) || !isFiniteNumber(rect.right)
        || !isFiniteNumber(rect.top) || !isFiniteNumber(rect.bottom)) {
      return false;
    }
    if (rect.right <= rect.left || rect.bottom <= rect.top) return false;
    return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;
  }

  /**
   * Whether the UI is still really visible; checked before opening the menu and again right before filling.
   * `state`: {
   *   connected, inTopLayer, topLayerChanged — host still attached, shown as a popover, and no other element
   *     entered the top layer (where it could cover us) since the control appeared;
   *   styles — computed styles from the control up to the document root, through the shadow host;
   *   rects — client rects of the control and the boxes containing it (the menu);
   *   viewport — { width, height }.
   * }
   * Returns null if visible, else a short reason.
   */
  function visibilityProblem(state) {
    if (!isObject(state)) return 'invalid-state';
    if (state.connected !== true) return 'detached';
    if (state.inTopLayer !== true) return 'not-top-layer';
    if (state.topLayerChanged !== false) return 'top-layer-changed';
    if (!Array.isArray(state.styles) || state.styles.length === 0) return 'no-styles';
    if (!isObject(state.styles[0])) return 'invalid-style';
    if (state.styles[0].pointerEvents === 'none') return 'pointer-events';
    for (const style of state.styles) {
      const problem = styleProblem(style);
      if (problem) return problem;
    }
    if (!Array.isArray(state.rects) || state.rects.length === 0) return 'no-rects';
    for (const rect of state.rects) {
      const problem = rectProblem(rect, state.viewport);
      if (problem) return problem;
    }
    return null;
  }

  /**
   * Whether a trusted click on our control may act. `click`: { x, y, time } (client coordinates; time in ms on the
   * same clock as `shownAt`, the moment the control became visible). Adds the click checks to `visibilityProblem`.
   */
  function clickProblem(state, click, shownAt) {
    const problem = visibilityProblem(state);
    if (problem) return problem;
    if (!isObject(click)) return 'invalid-click';
    if (!isFiniteNumber(click.time) || !isFiniteNumber(shownAt)) return 'invalid-time';
    const elapsed = click.time - shownAt;
    if (!Number.isFinite(elapsed)) return 'invalid-time';
    if (elapsed < MIN_VISIBLE_MS) return 'too-soon';
    if (!isFiniteNumber(click.x) || !isFiniteNumber(click.y)) return 'invalid-click';
    for (const rect of state.rects) {
      if (!contains(rect, click.x, click.y)) return 'outside-control';
    }
    return null;
  }

  const api = { MIN_VISIBLE_MS, MIN_SIZE, styleProblem, rectProblem, visibilityProblem, clickProblem };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.VaultKeepUIGuard = api;
})(globalThis);
