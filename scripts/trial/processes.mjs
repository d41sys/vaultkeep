// The programs a script starts, so that none of them outlives it, and none gets in the way of another run.

import { spawn } from 'node:child_process';
import { constants, openSync } from 'node:fs';
import { setTimeout as pause } from 'node:timers/promises';

const running = new Set();
let stopping = false;
let lock;

/** Whether `stopAll` was called: whatever fails from then on, fails because of that. */
export const isStopping = () => stopping;

/**
 * Locks a folder for this script and everything it starts from then on. Returns whether that worked: not while another
 * run has it. The system unlocks it when the last of them is gone, however they ended.
 */
export function lockFolder(path) {
  const exclusively = 0x20; // O_EXLOCK of macOS, which Node has no name for
  try {
    lock = openSync(path, constants.O_RDONLY | constants.O_NONBLOCK | exclusively);
    return true;
  } catch (error) {
    if (error.code === 'EAGAIN') return false;
    throw error;
  }
}

/**
 * Like `spawn`, but the child has a process group of its own, with everything it starts in it.
 * Its `closed` is a promise for the end of all of them, also if it could not be started: the exit code, or what ended it.
 */
export function start(program, args, options) {
  if (stopping) throw new Error('stopping');
  const stdio = lock === undefined ? options.stdio : [...options.stdio, lock];
  const child = spawn(program, args, { ...options, stdio, detached: true });
  child.closed = new Promise((resolve) => {
    child.once('exit', (code, signalName) => resolve(code ?? signalName));
    child.once('error', (error) => resolve(error.message));
  }).then(async (reason) => {
    await goneWithin(child, 5000);
    running.delete(child);
    return reason;
  });
  running.add(child);
  return child;
}

/** Sends a signal to a child and what it started; 0 only asks. Returns whether any of them is there. */
function signal(child, name) {
  if (!child.pid) return false;
  try { return process.kill(-child.pid, name); } catch (error) { return error.code !== 'ESRCH'; }
}

/** Waits until a child and what it started are gone, and kills what is still there after that time. */
async function goneWithin(child, milliseconds) {
  const late = Date.now() + milliseconds;
  while (signal(child, Date.now() < late ? 0 : 'SIGKILL')) await pause(20);
}

/** Ends everything that is still running and waits until it is gone. Nothing can be started after that. */
export async function stopAll() {
  stopping = true;
  await Promise.all([...running].map(async (child) => {
    signal(child, 'SIGTERM');
    await goneWithin(child, 5000);
    await child.closed;
  }));
}
