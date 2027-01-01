'use strict';
// Sends one chat request. The free service limits each model on its own, so a
// busy or missing model hands over to the next one.
async function ask({url,models,messages,tools},request=fetch) {
  const {protocol,hostname}=new URL(url);
  const local=['localhost','127.0.0.1','[::1]'].includes(hostname);
  if(protocol!=='https:'&&!(protocol==='http:'&&local))throw Error('address');
  let last='network';
  for(const model of models) {
    try {
      const result=await request(url.replace(/\/+$/,'')+'/chat/completions',{
        method:'POST',redirect:'error',signal:AbortSignal.timeout(local?120000:25000),
        headers:{'content-type':'application/json'},
        body:JSON.stringify({model,messages,tools,temperature:0.2,max_tokens:2000})
      });
      if(!result.ok){last=result.status===429?'busy':'HTTP '+result.status;continue;}
      const message=(await result.json()).choices?.[0]?.message;
      const text=typeof message?.content==='string'?message.content.trim():'';
      const calls=(Array.isArray(message?.tool_calls)?message.tool_calls:[]).slice(0,8).flatMap(c=>{
        try{return [{name:String(c.function.name),args:JSON.parse(c.function.arguments||'{}')}];}catch{return [];}
      });
      if(text||calls.length)return {text:text.slice(0,8000),calls};
      last='empty';
    }catch(e){last=e?.name==='TimeoutError'?'timeout':'network';}
  }
  throw Error(last);
}
const CLAUDE='https://api.anthropic.com/v1/messages',CHATGPT='https://api.openai.com/v1/responses';
const parse=text=>{try{return JSON.parse(text||'{}');}catch{return null;}};
// One request to an account of the user. It never moves on to another model,
// as each one costs the user something.
async function account({kind,url,key,model,messages,tools},request=fetch) {
  const [system,...chat]=messages;
  while(chat[0]?.role==='assistant')chat.shift();
  const functions=tools.map(t=>t.function);
  const headers={'content-type':'application/json',authorization:'Bearer '+key};
  let body={model,messages,tools};
  let target=String(url).replace(/\/+$/,'')+'/chat/completions';
  if(kind==='claude') {
    target=CLAUDE;delete headers.authorization;
    Object.assign(headers,{'x-api-key':key,'anthropic-version':'2023-06-01'});
    body={model,max_tokens:4000,system:system.content,messages:chat,tools:functions.map(f=>({name:f.name,description:f.description,input_schema:f.parameters}))};
  }else if(kind==='chatgpt') {
    target=CHATGPT;
    body={
      model,instructions:system.content,input:chat.map(m=>({type:'message',...m})),store:false,stream:true,
      tools:[{type:'namespace',name:'quant',description:'Actions on this PC',tools:functions.map(f=>({type:'function',...f}))}]
    };
  }
  let result,raw;
  try {
    result=await request(target,{method:'POST',redirect:'error',signal:AbortSignal.timeout(90000),headers,body:JSON.stringify(body)});
    raw=await result.text();
  }catch(e){throw Error(e?.name==='TimeoutError'?'timeout':'network');}
  const code=parse(raw)?.error?.code;
  if(!result.ok)throw Error(reason(result.status,code));
  let text='',calls=[];
  const call=(name,args)=>{if(args&&calls.length<8)calls.push({name:String(name),args});};
  if(kind==='chatgpt') {
    let completed=false;
    for(const part of raw.split(/\r?\n\r?\n/)) {
      const event=parse(part.split(/\r?\n/).filter(l=>l.startsWith('data:')).map(l=>l.slice(5)).join('\n'));
      const item=event?.type==='response.output_item.done'?event.item:null;
      if(item?.type==='message')text+=(item.content||[]).map(c=>c.type==='output_text'?c.text:'').join('');
      if(item?.type==='function_call')call(item.name,parse(item.arguments));
      if(event?.type==='response.failed'||event?.type==='error')throw Error(reason(500,event.response?.error?.code||event.code));
      if(event?.type==='response.completed')completed=true;
    }
    if(!completed)throw Error('network');
  }else if(kind==='claude') {
    for(const part of parse(raw)?.content||[]) {
      if(part.type==='text')text+=part.text;
      if(part.type==='tool_use')call(part.name,part.input);
    }
  }else {
    const message=parse(raw)?.choices?.[0]?.message;
    if(typeof message?.content==='string')text=message.content;
    for(const c of Array.isArray(message?.tool_calls)?message.tool_calls:[])call(c.function?.name,parse(c.function?.arguments));
  }
  text=text.trim();
  if(!text&&!calls.length)throw Error('empty');
  return {text:text.slice(0,8000),calls};
}
function reason(status,code) {
  if(code==='subscription_sharing_user_not_eligible')return 'plan';
  if(status===401||code==='subscription_sharing_invalid_user')return 'signin';
  if(status===402||code==='insufficient_quota')return 'credit';
  if(status===429||code==='subscription_sharing_usage_limit_exceeded')return 'limit';
  return 'HTTP '+status;
}
// The answer for QUANT. Its JSON reader refuses half an emoji, which a cut leaves behind.
const print=data=>JSON.stringify(data,(_,v)=>typeof v==='string'?v.toWellFormed():v);
module.exports=ask;
module.exports.print=print;
module.exports.account=account;
if(!module.parent) {
  const input=JSON.parse(require('node:fs').readFileSync(0,'utf8'));
  (input.kind?account:ask)(input).then(data=>process.stdout.write(print(data))).catch(e=>{
    process.stdout.write(JSON.stringify({error:/^(HTTP \d+|busy|address|empty|timeout|plan|signin|credit|limit)$/.test(e.message)?e.message:'network'}));
  });
}
