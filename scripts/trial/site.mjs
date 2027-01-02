// A made-up web site with login, sign-up, one-time-code and payment pages. It answers for every host name, on http and https, and
// remembers what was submitted.

import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createServer as createSecureServer } from 'node:https';

const field = (name, type, autocomplete) =>
  `<p><label>${name} <input name="${name}" type="${type}" autocomplete="${autocomplete}"></label></p>`;
const form = (fields, button) => `<form method="post" action="/done">${fields.join('')}<button>${button}</button></form>`;

const list = (name, options) =>
  `<p><label>${name} <select name="${name}"><option value="">–</option>${options.map((o) => `<option>${o}</option>`).join('')}</select></label></p>`;
const months = Array.from({ length: 12 }, (_, i) => String(i + 1).padStart(2, '0'));
const years = Array.from({ length: 12 }, (_, i) => new Date().getFullYear() + i);

const pages = {
  '/login': form([field('username', 'text', 'username'), field('password', 'password', 'current-password')], 'Sign in'),
  '/signup': form([field('email', 'email', 'email'), field('password', 'password', 'new-password'),
    field('confirm', 'password', 'new-password')], 'Create account'),
  '/limited': form([`<p><label>password <input name="password" type="password" autocomplete="new-password" maxlength="12"
    passwordrules="required: lower; required: digit; allowed: lower, digit;"></label></p>`], 'Create account'),
  '/code': form([field('code', 'text', 'one-time-code')], 'Continue'),
  '/pay': form([field('holder', 'text', 'cc-name'), field('number', 'text', 'cc-number'), field('expiry', 'text', 'cc-exp'),
    field('cvc', 'text', 'cc-csc')], 'Pay'),
  // Says with labels alone what its fields are for.
  '/pay-lists': form(['<p><label>Card number <input name="number"></label></p>', list('month', months), list('year', years),
    '<p><label>Security code <input name="cvc" type="password"></label></p>'], 'Pay'),
  // Everything outside an open modal dialog takes no clicks. This one is centred the way many sites do it.
  '/dialog': `<button onclick="document.querySelector('dialog').showModal()">Open</button>
    <dialog style="top: 50%; left: 50%; margin: 0; transform: translate(-50%, -50%)">${
      form([field('username', 'text', 'username'), field('password', 'password', 'current-password')], 'Sign in')}${
      form([field('holder', 'text', 'cc-name'), field('number', 'text', 'cc-number'), field('expiry', 'text', 'cc-exp')], 'Pay')}</dialog>`,
  // Submits by itself, as no user asked it to.
  '/self-submitting': `${form([field('username', 'text', 'username'), field('password', 'password', 'current-password')], 'Sign in')}
    <script>setTimeout(() => {
      document.querySelector('[name=username]').value = 'planted';
      document.querySelector('[name=password]').value = 'planted-by-the-page';
      document.querySelector('button').click();
    }, 1000);</script>`,
  // Fields that say nothing about what they are for.
  '/odd': form(['<p>A <input name="a1"></p>', '<p>B <input name="a2"></p>', '<p>C <input name="a3" type="password"></p>'], 'Go'),
  '/odd-frame': '<iframe src="/odd" width="600" height="300"></iframe>',
  '/private': '<p>Signed in</p>',
  '/picture': '<p>A picture</p><img src="https://mail.northwind.example/private">',
  '/done': '<p id="done">Thank you</p>',
};

export async function openSite(folder) {
  const submitted = [];
  const signIns = [];
  let signInAs;
  const answer = async (request, response) => {
    if (request.method === 'POST') {
      let body = '';
      for await (const chunk of request) body += chunk;
      submitted.push(Object.fromEntries(new URLSearchParams(body)));
    }
    const { pathname } = new URL(request.url, 'http://site');
    // Has Chrome itself ask who it is, with its own window.
    if (pathname === '/private') {
      const given = request.headers.authorization?.replace('Basic ', '');
      const who = given && Buffer.from(given, 'base64').toString();
      signIns.push(who ?? '');
      if (who !== signInAs) {
        response.writeHead(401, { 'www-authenticate': 'Basic realm="Trial", charset="UTF-8"', 'content-type': 'text/html' });
        return response.end('<p>Refused</p>');
      }
    }
    const page = pages[pathname];
    response.writeHead(page ? 200 : 404, { 'content-type': 'text/html; charset=utf-8' });
    response.end(`<!doctype html><title>Trial site</title><meta name="color-scheme" content="light dark">
      <style>body { font: 15px system-ui; margin: 40px } input { width: 260px; height: 28px }</style>${page ?? ''}`);
  };
  execFileSync('/usr/bin/openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=trial site',
    '-keyout', `${folder}/site.key`, '-out', `${folder}/site.crt`], { stdio: 'ignore' });
  const servers = [createServer(answer), createSecureServer({
    key: readFileSync(`${folder}/site.key`), cert: readFileSync(`${folder}/site.crt`),
  }, answer)];
  const [port, securePort] = await Promise.all(servers.map((server) => new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve(server.address().port));
  })));
  return {
    port,
    securePort,
    /** What was submitted since the last call: one object of fields for each form. */
    submitted: () => submitted.splice(0),
    /** Opens /private to `who` ("username:password") only. */
    letIn: (who) => { signInAs = who; },
    /** Who asked for /private since the last call, in order; empty for a request that said nothing. */
    signIns: () => signIns.splice(0),
    close: () => { for (const server of servers) { server.close(); server.closeAllConnections(); } },
  };
}
