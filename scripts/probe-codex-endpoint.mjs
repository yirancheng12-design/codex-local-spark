// Node.js Responses Endpoint Probe for Codex Local Spark
// Verifies: 1) /codex/v1/models local isolation  2) non-stream completion
//           3) SSE streaming + reasoning + monotonic sequence_number  4) function_call emission
// Usage: node probe-codex-endpoint.mjs [--base=https://192.168.1.100] [--key=sk-rtx-...] [--out=report.json]
const A = {}; process.argv.slice(2).forEach(s => { const m = s.match(/^--([^=]+)=(.*)$/); if (m) A[m[1]] = m[2]; });
const BASE = (A.base || process.env.QWEN_SPARK_BASE || 'https://192.168.1.100').replace(/\/+$/, '');
const KEY = A.key || process.env.QWEN_SPARK_API_KEY || process.env.QWEN_SPARK_KEY || '';
process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
const R = { base: BASE, at: new Date().toISOString(), checks: {}, detail: {} };
function hdr(extra) { return Object.assign({ 'Content-Type': 'application/json', Authorization: 'Bearer ' + KEY }, extra || {}); }
async function j(url, opt) { const r = await fetch(BASE + url, opt); const t = await r.text(); let o = null; try { o = JSON.parse(t); } catch (e) { } return { status: r.status, json: o, text: t }; }
(async () => {
  // 1) Models list
  const m = await j('/codex/v1/models', { headers: hdr() });
  const ids = (m.json && m.json.data || []).map(x => x.id);
  R.checks.models200 = m.status === 200; R.checks.onlyLocalModel = ids.length === 1 && ids[0] === 'qwen';
  R.detail.models = { status: m.status, ids, raw: m.text.slice(0, 300) };
  // 2) Non-stream Responses
  const c = await j('/codex/v1/responses', { method: 'POST', headers: hdr(), body: JSON.stringify({ model: 'qwen', store: false, input: [{ type: 'message', role: 'user', content: [{ type: 'input_text', text: 'Reply with exactly: READY' }] }] }) });
  const txt = ((c.json && c.json.output || []).filter(o => o.type === 'message').flatMap(o => (o.content || []).map(x => x.text || '')).join(''));
  R.checks.plainCompleted = c.status === 200 && c.json && c.json.status === 'completed';
  R.checks.plainAnswerOk = /READY/i.test(txt);
  R.detail.plain = { status: c.status, statusField: c.json && c.json.status, answer: txt.slice(0, 80), outputTypes: (c.json?.output || []).map(o => o.type), usage: c.json && c.json.usage };
  // 3) Streaming SSE
  const s = await fetch(BASE + '/codex/v1/responses', { method: 'POST', headers: hdr({ Accept: 'text/event-stream' }), body: JSON.stringify({ model: 'qwen', store: false, stream: true, input: [{ type: 'message', role: 'user', content: [{ type: 'input_text', text: 'Explain in three short steps how TCP three-way handshake works, then conclude.' }] }] }) });
  const ev = {}; let textLen = 0, reasonLen = 0, completed = false, seqOk = true, lastSeq = -1;
  let buf = '';
  const dec = new TextDecoder();
  for await (const chunk of s.body) {
    buf += dec.decode(chunk, { stream: true });
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
      if (!line.startsWith('data:')) continue;
      let d; try { d = JSON.parse(line.slice(5).trim()); } catch (e) { continue; }
      ev[d.type] = (ev[d.type] || 0) + 1;
      if (typeof d.sequence_number === 'number') { if (d.sequence_number <= lastSeq) seqOk = false; lastSeq = d.sequence_number; }
      if (d.type === 'response.output_text.delta') textLen += (d.delta || '').length;
      if (d.type === 'response.reasoning_summary_text.delta') reasonLen += (d.delta || '').length;
      if (d.type === 'response.completed') completed = true;
    }
  }
  R.checks.streamCompleted = s.status === 200 && completed;
  R.checks.streamHasText = textLen > 10;
  R.checks.streamHasReasoning = reasonLen > 0;
  R.checks.sequenceMonotonic = seqOk;
  R.detail.stream = { status: s.status, events: ev, textLen, reasonLen };
  // 4) Tool calling
  const toolBody = { model: 'qwen', store: false, stream: true, tool_choice: 'auto',
    input: [{ type: 'message', role: 'user', content: [{ type: 'input_text', text: 'What is the weather in Shanghai today? You MUST call get_weather first.' }] }],
    tools: [{ type: 'function', name: 'get_weather', description: 'Query city weather', parameters: { type: 'object', properties: { city: { type: 'string' } }, required: ['city'] }, strict: false }] };
  const t = await fetch(BASE + '/codex/v1/responses', { method: 'POST', headers: hdr({ Accept: 'text/event-stream' }), body: JSON.stringify(toolBody) });
  const tev = {}; const calls = []; let ttxt = ''; buf = '';
  for await (const chunk of t.body) {
    buf += dec.decode(chunk, { stream: true });
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
      if (!line.startsWith('data:')) continue;
      let d; try { d = JSON.parse(line.slice(5).trim()); } catch (e) { continue; }
      tev[d.type] = (tev[d.type] || 0) + 1;
      if (d.type === 'response.output_item.added' && d.item && d.item.type === 'function_call') calls.push({ name: d.item.name, args: d.item.arguments || '' });
      if (d.type === 'response.function_call_arguments.delta') { const last = calls[calls.length - 1]; if (last) last.args += (d.delta || ''); }
      if (d.type === 'response.output_text.delta') ttxt += (d.delta || '');
    }
  }
  const goodCall = calls.filter(c => c.name === 'get_weather' && /city/.test(c.args || ''));
  R.checks.toolCallEmitted = goodCall.length > 0;
  R.detail.tool = { status: t.status, events: tev, calls: calls.slice(0, 3), text: ttxt.slice(0, 120) };
  const pass = Object.entries(R.checks).every(([, v]) => v);
  R.verdict = pass ? 'CODEX_ENDPOINT_OK' : 'CODEX_ENDPOINT_FAILED';
  console.log(JSON.stringify(R, null, 1));
  if (A.out) { const { writeFileSync, mkdirSync } = await import('node:fs'); mkdirSync(A.out.replace(/[\\/][^\\/]*$/, ''), { recursive: true }); writeFileSync(A.out, JSON.stringify(R, null, 1)); console.log('Report written to ' + A.out); }
  process.exit(pass ? 0 : 1);
})().catch(e => { console.log('FATAL ' + (e && e.message)); process.exit(2); });
