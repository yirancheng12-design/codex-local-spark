import {spawn} from 'node:child_process';
import * as readline from 'node:readline';
import {existsSync} from 'node:fs';
import path from 'node:path';

const root = process.cwd();
const pem = path.join(root, 'outputs', 'rtx-host-root-ca.crt');
const origin = (process.env.CODEX_RTX_LAN_ORIGIN || 'https://192.168.1.100').replace(/\/+$/, '');
const lanHost = (() => { try { return new URL(origin).hostname; } catch { return '192.168.1.100'; } })();
const provider = {
  name: 'RTX_HOST',
  base_url: `${origin}/codex/v1`,
  wire_api: 'responses',
  model_catalog_url: `${origin}/codex/catalog`,
  auth: {
    command: path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
    args: ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'RemoteSigned', '-File',
      path.join(root, 'work', 'rtx-codex-provider', 'gateway-key.ps1')],
    timeout_ms: 10000,
    refresh_interval_ms: 300000
  }
};
const persist = process.argv.includes('--register');
const useInstalled = process.argv.includes('--installed');
const args = ['app-server', '--stdio'];
const toml = (value) => typeof value !== 'object' || Array.isArray(value)
  ? JSON.stringify(value)
  : '{' + Object.entries(value).map(([k,v]) => k + '=' + toml(v)).join(', ') + '}';
if (!persist && !useInstalled) args.push('-c', 'model_providers.rtx_qwen=' + toml(provider));
const env = {...process.env, ...(existsSync(pem) ? {CODEX_CA_CERTIFICATE: pem} : {})};
const noProxy = env.NO_PROXY || env.no_proxy;
if (!noProxy?.split(',').map(e => e.trim()).includes(lanHost))
  env.NO_PROXY = [noProxy, lanHost].filter(Boolean).join(',');
const processHandle = spawn(process.env.RTX_CODEX_BINARY || 'codex.exe', args, {env, stdio: ['pipe','pipe','pipe'], windowsHide:true});
const lines = readline.createInterface({ input: processHandle.stdout });
const pending = new Map();
let seq = 0;
lines.on('line', (line) => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  if (!pending.has(message.id)) return;
  const finish = pending.get(message.id);
  pending.delete(message.id);
  finish(message);
});
function rpc(method, params) {
  return new Promise((resolve,reject) => {
    const id = ++seq;
    const timer = setTimeout(() => { pending.delete(id); reject(new Error(method + ' timed out')); }, 30000);
    pending.set(id, ({result,error}) => {
      clearTimeout(timer);
      if (error) reject(new Error(method + ' ' + error.code + ': ' + error.message));
      else resolve(result);
    });
    processHandle.stdin.write(JSON.stringify({method,id,...(params === undefined ? {} : {params})}) + '\n');
  });
}
if (process.env.RTX_DEBUG) processHandle.stderr.pipe(process.stderr); else processHandle.stderr.resume();
try {
  await rpc('initialize', {clientInfo:{name:'rtx_provider_verifier',version:'1.0.0'},capabilities:{experimentalApi:true}});
  processHandle.stdin.write(JSON.stringify({method:'initialized'}) + '\n');
  if (persist) {
    const result = await rpc('config/batchWrite',{edits:[{keyPath:'model_providers.rtx_qwen',value:provider,mergeStrategy:'upsert'}]});
    console.log('PROVIDER_REGISTERED',result.status);
  } else {
    const providers = await rpc('modelProvider/list',{});
    const data = providers.providers || providers.data || []; console.log('PROVIDER_SWITCH',providers.defaultProviderId,providers.canChangeDefault);
    console.log('PROVIDERS',JSON.stringify(data.map(item=>({id:item.id || item.providerId, name:item.name || item.displayName}))));
    const local = await rpc('model/list',{modelProvider:'rtx_qwen',limit:10});
    const row = local.data.find(item=>item.model==='qwen');
    if (!row) throw new Error('Local entry is absent: ' + local.data.map(x=>x.model).slice(0,10));
    console.log('PICKER_RTX',row.displayName);
    const builtin = await rpc('model/list',{modelProvider:'openai',limit:10});
    if (!builtin.data.some(item => item.model.startsWith('gpt-'))) throw new Error('OpenAI models absent');
    console.log('PICKER_OPENAI',builtin.data.filter(x=>x.model.startsWith('gpt-')).map(x=>x.model).slice(0,4).join(', '));
  }
} finally {
  processHandle.stdin.end();
  lines.close();
}
