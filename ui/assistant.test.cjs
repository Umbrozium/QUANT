const test=require('node:test'),assert=require('node:assert/strict');
const ask=require('./assistant.cjs');
const input={url:'https://example.test/v1/',models:['a','b'],messages:[],tools:[]};
const reply=(message,status=200)=>({ok:status<400,status,json:async()=>({choices:[{message}]})});
test('A busy model hands over to the next one',async()=>{
  const seen=[];
  const out=await ask(input,async(url,o)=>{
    const {model}=JSON.parse(o.body);seen.push(url,model);
    return model==='a'?reply(null,429):reply({content:' Hi ',tool_calls:[{function:{name:'open_app',arguments:'{"name":"x"}'}},{function:{name:'bad',arguments:'{'}}]});
  });
  assert.deepEqual(seen,['https://example.test/v1/chat/completions','a','https://example.test/v1/chat/completions','b']);
  assert.deepEqual(out,{text:'Hi',calls:[{name:'open_app',args:{name:'x'}}]});
});
test('Reports the reason when no model answers',async()=>{
  await assert.rejects(ask(input,async()=>reply(null,429)),/busy/);
  await assert.rejects(ask(input,async()=>reply({content:''})),/empty/);
  await assert.rejects(ask(input,async()=>{throw Error('secret detail');}),/^Error: network$/);
});
test('Unencrypted requests stay on this PC',async()=>{
  for(const url of ['http://example.test/v1','http://localhost.example.test','file:///c:/x'])
    await assert.rejects(ask({...input,url},()=>assert.fail()),/address/);
  await ask({...input,url:'http://127.0.0.1:11434/v1'},async()=>reply({content:'ok'}));
});
const {account}=ask;
const tools=[{type:'function',function:{name:'open_app',description:'Start',parameters:{type:'object'}}}];
const messages=[{role:'system',content:'S'},{role:'assistant',content:'old'},{role:'user',content:'Hi'}];
const raw=(text,status=200)=>({ok:status<400,status,text:async()=>typeof text==='string'?text:JSON.stringify(text)});
const event=data=>`event: ${data.type}\ndata: ${JSON.stringify(data)}\n\n`;
test('Claude gets its own request format',async()=>{
  const out=await account({kind:'claude',key:'k',model:'m',messages,tools},async(url,o)=>{
    const body=JSON.parse(o.body);
    assert.equal(url,'https://api.anthropic.com/v1/messages');
    assert.equal(o.headers['x-api-key'],'k');assert.equal(o.headers.authorization,undefined);
    assert.equal(body.system,'S');assert.deepEqual(body.messages,[{role:'user',content:'Hi'}]);
    assert.deepEqual(body.tools,[{name:'open_app',description:'Start',input_schema:{type:'object'}}]);
    return raw({content:[{type:'text',text:'Ok'},{type:'tool_use',name:'open_app',input:{name:'x'}}]});
  });
  assert.deepEqual(out,{text:'Ok',calls:[{name:'open_app',args:{name:'x'}}]});
});
test('A ChatGPT plan answer counts only when it is complete',async()=>{
  const input={kind:'chatgpt',key:'k',model:'m',messages,tools};
  const items=event({type:'response.output_item.done',item:{type:'message',content:[{type:'output_text',text:'Hello'}]}})
    +event({type:'response.output_item.done',item:{type:'function_call',name:'open_app',arguments:'{"name":"x"}'}});
  const out=await account(input,async(url,o)=>{
    const body=JSON.parse(o.body);
    assert.equal(url,'https://api.openai.com/v1/responses');
    assert.equal(body.store,false);assert.equal(body.stream,true);assert.equal(body.instructions,'S');
    assert.equal(body.temperature,undefined);
    return raw(items+event({type:'response.completed',response:{}}));
  });
  assert.deepEqual(out,{text:'Hello',calls:[{name:'open_app',args:{name:'x'}}]});
  await assert.rejects(account(input,async()=>raw(items)),/network/);
  const limit={type:'response.failed',response:{error:{code:'subscription_sharing_usage_limit_exceeded'}}};
  await assert.rejects(account(input,async()=>raw(event(limit))),/limit/);
});
test('Account errors say what to do and never contain the key',async()=>{
  const input={kind:'chat',url:'https://api.x.ai/v1',key:'secret',model:'m',messages,tools};
  for(const [status,code,want] of [[401,'','signin'],[402,'','credit'],[429,'insufficient_quota','credit'],[429,'','limit'],[500,'','HTTP 500']])
    await assert.rejects(account(input,async()=>raw({error:{code}},status)),{message:want});
  await assert.rejects(account(input,async()=>{throw Error('secret');}),{message:'network'});
});
test('A cut through an emoji leaves an answer that QUANT can read',async()=>{
  const out=await ask(input,async()=>reply({content:'a'.repeat(7999)+'\u{1f600} end',tool_calls:[{function:{name:'open_app',arguments:'{"name":"\\ud83d"}'}}]}));
  const text=ask.print(out);
  assert.doesNotMatch(text,/\\ud[89a-f]/);
  assert.equal(JSON.parse(text).text,'a'.repeat(7999)+'\ufffd');
});
