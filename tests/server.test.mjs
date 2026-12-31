import test from 'node:test'
import assert from 'node:assert/strict'
import {createServer} from 'node:http'
import {DatabaseSync} from 'node:sqlite'
import {createApp} from '../server.mjs'

// server.test.mjs exercises account ownership, family-record updates and
// server-only credentials through an in-memory database. A local mock transport
// makes the same tests safe to repeat without provider accounts or network calls.

// classroom creates a disposable HTTP endpoint and registers teardown with its test owner.
async function classroom(t,env={},transport=async()=>{throw new Error('Unexpected provider request')}) {
  const db=new DatabaseSync(':memory:')
  const server=createServer(createApp(db,env,transport))
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve))
  const base=`http://127.0.0.1:${server.address().port}`
  t.after(async()=>{
    await new Promise((resolve,reject)=>server.close(error=>error?reject(error):resolve()))
    db.close()
  })
  return base
}

// json posts same-origin JSON and turns a response into its body and cookie.
async function send(base,path,body,cookie,extra={}) {
  const response=await fetch(base+path,{method:'POST',headers:{'Content-Type':'application/json',...(cookie?{Cookie:cookie}:{}),...extra},body:JSON.stringify(body)})
  return {response,data:await response.json(),cookie:response.headers.get('set-cookie')?.split(';',1)[0]}
}

// family signs up only after guardian acknowledgment and stores records by its session owner.
// A second account and a completed deletion verify that history follows ownership through its lifecycle.
test('guardian registration, isolated records and a preserved wrong answer',async t=>{
  // Exercise the real cookie and route boundaries using two separate family identities.
  const base=await classroom(t)
  const problem={kind:0,b:8,h:4}
  const first=await send(base,'/api/auth',{mode:'register',name:'家庭甲',password:'eight-chars!',grade:5,guardian:true})
  assert.equal(first.response.status,200)
  assert.equal(first.data.user.grade,5)
  assert.ok(first.cookie)
  const wrong=await send(base,'/api/record',{problem,action:'answer',value:40},first.cookie)
  assert.equal(wrong.response.status,200)
  assert.equal(wrong.data.entries[0].wrong,40)
  assert.equal(wrong.data.entries[0].right,0)
  const corrected=await send(base,'/api/record',{problem,action:'answer',value:32},first.cookie)
  assert.equal(corrected.data.entries.length,1)
  assert.equal(corrected.data.entries[0].wrong,40)
  assert.equal(corrected.data.entries[0].right,1)
  const second=await send(base,'/api/auth',{mode:'register',name:'家庭乙',password:'eight-chars!',grade:2,guardian:true})
  const isolated=await fetch(base+'/api/session',{headers:{Cookie:second.cookie}}).then(response=>response.json())
  assert.equal(isolated.user.name,'家庭乙')
  assert.deepEqual(isolated.entries,[])
  const removed=await fetch(base+'/api/account',{method:'DELETE',headers:{'Content-Type':'application/json',Cookie:first.cookie},body:'{}'})
  assert.equal(removed.status,200)
  assert.equal((await removed.json()).user,null)
  assert.equal((await fetch(base+'/api/session',{headers:{Cookie:first.cookie}}).then(response=>response.json())).user,null)
})

// authorization refuses guest writes, unacknowledged child accounts and cross-origin browser submissions.
// Public session discovery remains available while private mutations retain explicit checks.
test('account and browser-origin checks run before private study data is returned',async t=>{
  // Public session discovery stays safe while records require a valid opaque session cookie.
  const base=await classroom(t)
  assert.equal((await fetch(base+'/api/session').then(r=>r.json())).user,null)
  assert.equal((await send(base,'/api/record',{problem:{kind:0,b:8,h:4},action:'save'})).response.status,401)
  const unconfirmed=await send(base,'/api/auth',{mode:'register',name:'家庭丙',password:'eight-chars!',grade:3,guardian:false})
  assert.equal(unconfirmed.response.status,400)
  const cross=await fetch(base+'/api/logout',{method:'POST',headers:{'Content-Type':'application/json',Origin:'https://untrusted.example'},body:'{}'})
  assert.equal(cross.status,403)
})

// native bearer sessions let the Flutter app authenticate without WebView cookies.
// Token storage belongs to Android Keystore; the backend stores only its digest.
test('native sign-in returns a revocable opaque bearer session',async t=>{
  // The opt-in client header keeps browser responses cookie-only.
  const base=await classroom(t)
  const registered=await send(base,'/api/auth',{mode:'register',name:'平板家庭',password:'eight-chars!',grade:4,guardian:true},undefined,{'X-Classroom-Client':'native'})
  assert.equal(registered.response.status,200)
  assert.match(registered.data.token,/^[a-f0-9]{64}$/)
  assert.equal(registered.cookie,undefined)
  const session=await fetch(base+'/api/session',{headers:{Authorization:`Bearer ${registered.data.token}`}}).then(r=>r.json())
  assert.equal(session.user.name,'平板家庭')
  const loggedOut=await send(base,'/api/logout',{},undefined,{Authorization:`Bearer ${registered.data.token}`})
  assert.equal(loggedOut.response.status,200)
  assert.equal((await fetch(base+'/api/session',{headers:{Authorization:`Bearer ${registered.data.token}`}}).then(r=>r.json())).user,null)
})

// provider keeps keys off snapshots and validates its returned question before a board can grade it.
// A fake upstream response checks DeepSeek defaults, image forwarding, encrypted overrides and rejection of ambiguous answers.
test('LLM keys remain server-side and model output passes numeric-question validation',async t=>{
  // Capture only the mock request credential and vary its response without contacting a real provider.
  const observed=[]
  let output='```json\n{"title":"同分母分数","prompt":"小明有 7 块饼干，吃掉 2 块，还剩几块？","unit":"块","answer":5,"hint":"从七块开始数。","explain":"7 - 2 = 5。"}\n```'
  const base=await classroom(t,{ADMIN_TOKEN:'a-very-long-test-admin-secret-2026',LLM_API_KEY:'server-only-secret'},async(url,init)=>{
    observed.push({url,authorization:init.headers.Authorization,body:JSON.parse(init.body)})
    return new Response(JSON.stringify({choices:[{message:{content:output}}]}),{status:200})
  })
  const login=await send(base,'/api/auth',{mode:'register',name:'监护账户',password:'eight-chars!',grade:4,guardian:true})
  const snapshot=await fetch(base+'/api/session',{headers:{Cookie:login.cookie}}).then(r=>r.json())
  assert.equal(JSON.stringify(snapshot).includes('server-only-secret'),false)
  assert.equal(snapshot.services.llm,true)
  const configured=await send(base,'/api/admin',{token:'a-very-long-test-admin-secret-2026',name:'llm',value:'replacement-secret'})
  assert.equal(configured.response.status,200)
  assert.equal(JSON.stringify(configured.data).includes('replacement-secret'),false)
  const result=await send(base,'/api/tutor',{mode:'similar',problem:{kind:0,b:8,h:4},grade:4},login.cookie)
  assert.equal(result.response.status,200)
  assert.equal(result.data.problem.answer,5)
  assert.equal(observed[0].authorization,'Bearer replacement-secret')
  assert.equal(observed[0].url,'https://api.deepseek.com/chat/completions')
  assert.equal(observed[0].body.model,'deepseek-flash')
  const image='data:image/jpeg;base64,/9j/AA=='
  const photo=await send(base,'/api/tutor',{mode:'photo',problem:{kind:0,b:8,h:4},grade:4,image},login.cookie)
  assert.equal(photo.response.status,200)
  assert.equal(observed[1].body.model,'deepseek-flash')
  assert.deepEqual(observed[1].body.messages[1].content[1],{type:'image_url',image_url:{url:image}})
  output='{"title":"坏题","prompt":"没答案","unit":"","answer":"未知","hint":"猜猜","explain":"不确定"}'
  const rejected=await send(base,'/api/tutor',{mode:'similar',problem:{kind:0,b:8,h:4},grade:4},login.cookie)
  assert.equal(rejected.response.status,422)
})
