// Strict web URL and sender frame origin validation for the service worker.
// Pure zero-DOM ES module shared between background.js and Node tests.

const CONTROL_CHAR = /[\u0000-\u001F\u007F]/;

/**
 * Parses a strict http/https URL, rejecting control characters, embedded credentials
 * (including empty userinfo like `https://:@example.com/`), non-web schemes, and opaque origins.
 * Returns a URL instance or null.
 */
export function parseWebURL(raw) {
  if (typeof raw !== 'string' || raw.length === 0 || raw !== raw.trim() || CONTROL_CHAR.test(raw)) return null;
  const schemeMatch = /^https?:\/\//i.exec(raw);
  if (!schemeMatch) return null;
  const afterScheme = raw.slice(schemeMatch[0].length);
  const authorityEnd = afterScheme.search(/[/?#]/);
  const authority = authorityEnd === -1 ? afterScheme : afterScheme.slice(0, authorityEnd);
  if (!authority || authority.includes('@') || authority.includes('\\')) return null;

  let url;
  try {
    url = new URL(raw);
  } catch {
    return null;
  }
  if (url.protocol !== 'https:' && url.protocol !== 'http:') return null;
  if (!url.hostname || url.username !== '' || url.password !== '') return null;
  if (!url.origin || url.origin === 'null') return null;
  return url;
}

export function isWebURL(raw) {
  return parseWebURL(raw) !== null;
}

export function sameOrigin(a, b) {
  const urlA = parseWebURL(a);
  const urlB = parseWebURL(b);
  return urlA !== null && urlB !== null && urlA.origin === urlB.origin;
}

/**
 * Validates a content-script MessageSender and returns its canonical web URL,
 * rejecting non-web pages, opaque/sandboxed origins, invalid frameIds, and cross-origin subframes.
 */
export function resolveFrameURL(sender) {
  if (!sender?.tab) return { ok: false, error: 'unsupported-page' };
  const frame = parseWebURL(sender.url);
  if (!frame) return { ok: false, error: 'unsupported-page' };
  if (sender.origin !== undefined) {
    if (typeof sender.origin !== 'string' || sender.origin === 'null' || sender.origin !== frame.origin) {
      return { ok: false, error: 'cross-origin-frame' };
    }
  }
  if (typeof sender.frameId !== 'number' || !Number.isInteger(sender.frameId) || sender.frameId < 0) {
    return { ok: false, error: 'cross-origin-frame' };
  }
  if (sender.frameId !== 0) {
    const top = parseWebURL(sender.tab.url);
    if (!top || top.origin !== frame.origin) {
      return { ok: false, error: 'cross-origin-frame' };
    }
  }
  return { ok: true, url: frame.href };
}
