// Prints the program of Chrome for Testing where Playwright or Puppeteer put it, the newest one, or nothing.

import { existsSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';

const program = 'Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing';
const found = [`${homedir()}/Library/Caches/ms-playwright`, `${homedir()}/.cache/puppeteer/chrome`]
  .filter(existsSync)
  .flatMap((folder) => readdirSync(folder)
    .sort((a, b) => b.localeCompare(a, undefined, { numeric: true }))
    .flatMap((version) => ['chrome-mac-arm64', 'chrome-mac-x64'].map((build) => `${folder}/${version}/${build}/${program}`)))
  .find(existsSync);
if (found) console.log(found);
