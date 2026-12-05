import https from 'node:https';
import {readFileSync, existsSync} from 'node:fs';
import {execFileSync} from 'node:child_process';

const origin = (process.env.CODEX_RTX_LAN_ORIGIN || 'https://192.168.1.100').replace(/\/+$/, '');
const key = process.env.QWEN_SPARK_API_KEY ||
  execFileSync('powershell.exe',['-NoProfile','-ExecutionPolicy','RemoteSigned','-File','work/rtx-codex-provider/gateway-key.ps1'],{encoding:'utf8'}).trim();
const caPath = 'outputs/rtx-host-root-ca.crt';
const ca = existsSync(caPath) ? readFileSync(caPath) : undefined;
const base = {model:'qwen',input:'Reply exactly TEST. Do not use any tools.',temperature:0,max_output_tokens:8};
const definition = {type:'function',name:'followup_task',description:'Harmless test definition',strict:false,parameters:{type:'object',properties:{},additionalProperties:false}};

async function probe(label,payload){
  const res = await new Promise((resolve,reject)=>{
    const body = JSON.stringify(payload);
    const req = https.request(origin + '/codex/v1/responses',{
      ca,
      rejectUnauthorized: Boolean(ca),
      method:'POST',
      headers:{Authorization:'Bearer '+key,'Content-Type':'application/json','Content-Length':Buffer.byteLength(body)}
    },resolve);
    req.on('error',reject);
    req.end(body);
  });
  let buffer='';
  for await (const part of res) buffer+=part;
  let error='';
  if(res.statusCode!==200) try { error=JSON.parse(buffer).error?.message || ''; } catch{}
  console.log(label,res.statusCode,error);
}
await probe('NAMESPACE', {...base,tools:[{type:'namespace',name:'collaboration',description:'Harmless testing namespace',tools:[definition]}]});
await probe('FLAT', {...base,tools:[{...definition,name:'collaboration__followup_task'}]});
