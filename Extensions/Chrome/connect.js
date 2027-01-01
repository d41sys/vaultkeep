// The connect window: shows the code to compare with the app while the app decides, then how it ended. Closing it
// takes the request back.

const MESSAGES = {
  'locked': 'VaultKeep is locked. Unlock it, then try again.',
  'denied': 'Not connected: the request was refused in VaultKeep, or not answered in time.',
  'busy': 'Answer the request open in VaultKeep first, then try again. Deny a connect request unless a window shows you its code.',
  'folder-unreachable': 'macOS refused Chrome’s helper access to VaultKeep’s folder.',
  'app-not-running': 'Open VaultKeep on this Mac, then try again.',
  'host-not-installed': 'Chrome is not set up for VaultKeep. In VaultKeep, open Settings, Browser, and click Connect Chrome.',
};

const $ = (id) => document.getElementById(id);

function show(message, { code, retry = false } = {}) {
  $('message').textContent = message;
  $('code').hidden = !code;
  if (code) {
    $('code').textContent = `${code.slice(0, 3)} ${code.slice(3)}`;
    // Read as digits, not as two numbers.
    $('code').setAttribute('aria-label', [...code].join(' '));
  }
  $('retry').hidden = !retry;
}

function connect() {
  show('Asking VaultKeep…');
  const port = chrome.runtime.connect({ name: 'connect' });
  let ended = false;
  const end = (message, retry) => {
    ended = true;
    show(message, { retry });
    port.disconnect();
  };
  port.onMessage.addListener(({ code, connected, error }) => {
    if (code) return show('Check that VaultKeep shows the same code, then approve it there.', { code });
    if (connected) {
      end('Connected to VaultKeep.', false);
      // A finished window left open would be what the next click on Connect brings back.
      setTimeout(() => window.close(), 1500);
      return;
    }
    end(MESSAGES[error] ?? 'VaultKeep could not connect this browser. Try again.', true);
  });
  port.onDisconnect.addListener(() => { if (!ended) end('The connection was interrupted.', true); });
}

$('retry').addEventListener('click', connect);
$('close').addEventListener('click', () => window.close());
connect();
