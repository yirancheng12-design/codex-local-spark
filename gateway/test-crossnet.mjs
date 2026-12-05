import https from 'node:https';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const ca = readFileSync(path.join(here, 'loopback-ca.crt'));
const port = Number(process.env.TEST_PORT || process.env.CODEX_LOCAL_GATEWAY_PORT || 17443);
const key = process.env.LOCAL_GATEWAY_KEY || process.env.CODEX_LOCAL_GATEWAY_KEY;

function call(label, pathname, method, payload) {
  return new Promise(resolve => {
    const started = Date.now();
    const body = payload ? JSON.stringify(payload) : undefined;
    const headers = { originator: 'crossnet-test' };
    if (key) headers['x-local-gateway-key'] = key;
    if (body) { headers['content-type'] = 'application/json'; headers['content-length'] = Buffer.byteLength(body); }
    const req = https.request({ host: '127.0.0.1', port, path: pathname, method, ca, headers }, res => {
      let text = '';
      res.setEncoding('utf8');
      res.on('data', chunk => { text += chunk; });
      res.on('end', () => {
        console.log(label, res.statusCode, (Date.now() - started) + 'ms',
          label.startsWith('QWEN') ? 'READY_FOUND=' + /READY/.test(text) : '',
          text.slice(0, 220).replace(/\s+/g, ' '));
        resolve();
      });
    });
    req.on('error', cause => {
      console.log(label, 'THREW', (Date.now() - started) + 'ms', cause.code || cause.name, cause.message);
      resolve();
    });
    req.setTimeout(120000, () => req.destroy(new Error('client timeout')));
    req.end(body);
  });
}

const body = { model: 'qwen', input: [{ type: 'message', role: 'user',
  content: [{ type: 'input_text', text: 'Reply with exactly the word READY and nothing else.' }] }], stream: false };

if (process.argv[2] === 'health') { await call('HEALTH', '/health', 'GET'); }
else {
  if (process.argv[2] === 'wait') await new Promise(r => setTimeout(r, Number(process.env.WAIT_MS || 8000)));
  await call('QWEN_' + (process.argv[2] || 'now').toUpperCase(), '/rtx-qwen/local/v1/responses', 'POST', body);
}
