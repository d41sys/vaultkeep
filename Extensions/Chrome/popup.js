// Toolbar popup entry point: binds browser APIs to the testable popup controller.

import { createPopupController } from './lib/popup-controller.js';

const controller = createPopupController({
  doc: document,
  win: window,
  sendMessage: (message) => chrome.runtime.sendMessage(message),
  queryActiveTab: () => chrome.tabs.query({ active: true, currentWindow: true }),
  writeClipboard: (text) => navigator.clipboard.writeText(text),
  setTimeout: (fn, ms) => window.setTimeout(fn, ms),
  clearTimeout: (id) => window.clearTimeout(id),
  setInterval: (fn, ms) => window.setInterval(fn, ms),
  clearInterval: (id) => window.clearInterval(id),
  now: () => Date.now(),
});

const cleanup = () => controller.destroy();
window.addEventListener('pagehide', cleanup);
window.addEventListener('unload', cleanup);

controller.load();
