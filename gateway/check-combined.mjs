import {spawn,execFileSync} from 'node:child_process';
import * as readline from 'node:readline';
import path from 'node:path';

const root = process.cwd();
const service = path.join(root, 'work', 'codex-unified-gateway');
const pem = path.join(service, 'codex-ca-bundle.pem');
const lanHost = (() => {
  try { return new URL(process.env.CODEX_RTX_LAN_ORIGIN || 'https://192.168.1.100').hostname; }
  catch { return '192.168.1.100'; }
})();
const port = Number(process.env.CODEX_LOCAL_GATEWAY_PORT) || 17443;
const provider = {
  name: 'OpenAI + RTX_HOST',
  base_url: `https://127.0.0.1:${port}/backend-api/codex`,
  model_catalog_url: `https://127.0.0.1:${port}/backend-api/codex/models`,
  wire_api: 'responses',
  requires_openai_auth: true,
  supports_websockets: false,
  env_http_headers: {'X-Local-Gateway-Key': 'CODEX_LOCAL_GATEWAY_KEY'}
};
const persist = process.argv.includes('--register');
const useInstalled = process.argv.includes('--installed');
const activate = process.argv.includes('--activate');
const args = ['app-server', '--stdio'];
const toml = (value) => typeof value !== 'object' || Array.isArray(value)
  ? JSON.stringify(value)
  : '{' + Object.entries(value).map(([k,v]) => k + '=' + toml(v)).join(', ') + '}';
if (!persist && !useInstalled) args.push('-c', 'model_providers.codex_combined=' + toml(provider));
const localKey = execFileSync(path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
  ['-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','RemoteSigned','-File',
    path.join(service,'local-key.ps1')], {encoding:'utf8', windowsHide:true, timeout:10000}).trim();
const env = {...process.env, CODEX_CA_CERTIFICATE:pem, CODEX_LOCAL_GATEWAY_KEY:localKey};
const noProxy = env.NO_PROXY || env.no_proxy;
if (!noProxy?.split(',').map(e => e.trim()).includes(lanHost))
  env.NO_PROXY = [noProxy, lanHost].filter(Boolean).join(',');
const processHandle = spawn(process.env.RTX_CODEX_BINARY || 'codex.exe', args, {env, stdio: ['pipe','pipe','pipe'], windowsHide:true});
const lines = readline.createInterface({ input: processHandle.stdout });
const pending = new Map();
const notifications = [];
const turnListener = (message) => {
  if ((message.method === 'item/completed' && message.params.item.type === 'agentMessage')
      || message.method === 'turn/completed') notifications.push(message);
};
let seq = 0;
lines.on('line', (line) => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  turnListener(message);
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
  if (activate) {
    await rpc('modelProvider/default/set',{providerId:'codex_combined'});
    console.log('DEFAULT_PROVIDER_SET codex_combined');
  } else if (persist) {
    const result = await rpc('config/batchWrite',{edits:[{keyPath:'model_providers.codex_combined',value:provider,mergeStrategy:'replace'}]});
    console.log('PROVIDER_REGISTERED',result.status);
  } else {
    const providers = await rpc('modelProvider/list',{});
    const data = providers.providers || providers.data || []; console.log('PROVIDER_SWITCH',providers.defaultProviderId,providers.canChangeDefault);
    console.log('PROVIDERS',JSON.stringify(data.map(item=>({id:item.id || item.providerId, name:item.name || item.displayName}))));
    const local = await rpc('model/list', {limit:100, ...(process.argv.includes('--default-list') ? {} : {modelProvider:'codex_combined'})});
    const row = local.data.find(item=>item.model==='qwen');
    if (!row) throw new Error('Local entry is absent: ' + local.data.map(x=>x.model).slice(0,10));
    if (!local.data.some(x=>x.model.startsWith('gpt-'))) throw new Error('Unified picker has no GPT models'); console.log('PICKER_COMBINED',local.data.map(x=>x.displayName).join(', '));
    const builtin = await rpc('model/list',{modelProvider:'openai',limit:10});
    if (!builtin.data.some(item => item.model.startsWith('gpt-'))) throw new Error('OpenAI models absent');
    console.log('PICKER_OPENAI',builtin.data.filter(x=>x.model.startsWith('gpt-')).map(x=>x.model).slice(0,4).join(', '));
    if (process.argv.includes('--switch-test')) {
      const cloudModel = process.env.RTX_TEST_CLOUD_MODEL || builtin.data.find(x=>x.model.startsWith('gpt-'))?.model || 'gpt-5.1';
      const session = await rpc('thread/start', {
        cwd: root, model: cloudModel, modelProvider: 'codex_combined', ephemeral: true,
        approvalPolicy: 'never', sandbox: 'read-only', config:{'model_providers.codex_combined.request_max_retries':0,'model_providers.codex_combined.stream_max_retries':0}
      });
      const threadId = session.thread.id;
      for (const [model, expected, effort] of [
        [cloudModel,'CLOUD_ONE','low'],
        ['qwen','LOCAL_TWO','none'],
        [cloudModel,'CLOUD_THREE','low']
      ]) {
        const begin = await rpc('turn/start', {
          threadId, model, effort,
          input: [{type:'text',text:'This is a router connectivity test. No tools. Reply exactly '+expected+'.',text_elements:[]}]
        });
        const startedAt = Date.now();
        let completed = null;
        while (Date.now() - startedAt < 240000) {
          completed = notifications.find(m => m.method === 'turn/completed' && m.params.turn.id === begin.turn.id);
          if (completed) break;
          await new Promise(done => setTimeout(done, 350));
        }
        if (!completed || completed.params.turn.status !== 'completed')
          throw new Error(model + ' turn did not complete: ' + (completed?.params?.turn?.error?.message || completed?.params?.turn?.status || 'timeout'));
        const answer = notifications.filter(m => m.method === 'item/completed' && m.params.turnId === begin.turn.id)
          .at(-1)?.params.item.text.trim();
        if (answer !== expected) throw new Error(model + ' did not return expected verification text');
        console.log('SAME_CHAT_SWITCH_OK',model,answer);
      }
    }
  }
} finally {
  processHandle.stdin.end();
  lines.close();
}
