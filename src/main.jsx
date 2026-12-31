import React, {useEffect, useState} from 'react'
import {createRoot} from 'react-dom/client'
import {ArrowRight, BookOpen, Bookmark, Check, ChevronDown, ChevronRight, Clock3, Headphones, HelpCircle, LogIn, Mic, MicOff, MoreHorizontal, NotebookPen, ShieldCheck, Sparkles} from 'lucide-react'
import {Board,Tool} from './Board'
import {Account,Admin,Ask,grades,Notebook,Picker} from './Panels'
import {check,describe,generate,initial,topics,validProblem} from './lesson'
import {api,useVoice} from './voice'
import './style.css'

// main.jsx joins a tablet's lesson, voice service and family notebook into one
// session. Guest progress remains local until a family signs in; server records
// are returned only for the currently authenticated account. Exercise history
// stores immutable question parameters, while the active drawing state belongs
// to the board component. Selecting another screen does not start its own
// duplicate provider connection.
//
// A learner can work without external model credentials: local hints, formula
// checks and geometry animations stay usable for guests. Registration explicitly
// asks the guardian to acknowledge remote processing before the server stores
// account history. A question photograph or written LLM query needs a signed-in
// family. Live audio and model calls are separate consent actions and reflect
// the active server configuration before they can leave the device.

// initialSnapshot defines a guest with one local practice device and no provider keys.
const initialSnapshot={user:null,entries:[],services:{voice:false,voiceKey:false,workspace:false,llm:false}}
// normalizeEntries adds a browser-only owner key before saving new guest exercises.
function normalizeEntries(entries){return entries.map(e=>({...e,wrong:e.wrong ?? null,saved:e.saved ?? 0,right:e.right ?? 0}))}
// Classroom is the interactive lesson shell and the shared state owner for all task panels.
function Classroom() {
  const [snapshot,setSnapshot]=useState(initialSnapshot)
  const [guest,setGuest]=useState(()=>{
    try{return JSON.parse(localStorage.getItem('whale-guest')||'[]')}catch{return []}
  })
  const [problem,setProblem]=useState(initial)
  const [grade,setGrade]=useState(5)
  const [route,setRoute]=useState('class')
  const [modal,setModal]=useState('')
  const [step,setStep]=useState(0),[answer,setAnswer]=useState(''),[verdict,setVerdict]=useState(null)
  const [focus,setFocus]=useState(''),[messages,setMessages]=useState([])
  const [busy,setBusy]=useState(false),[askError,setAskError]=useState('')
  const [showSaved,setShowSaved]=useState(false)
  const entries=snapshot.user?snapshot.entries:normalizeEntries(guest)
  const saved=entries.some(e=>idOf(e.problem)===idOf(problem)&&e.saved)
  const [voiceConsent,setVoiceConsent]=useState(()=>localStorage.getItem('whale-voice-consent')==='yes')
  const enabled=voiceConsent && snapshot.user && snapshot.services.voice

  // idOf matches the server's stable question digest for local visual state and revisit actions.
  function idOf(value) {
    return JSON.stringify(value)
  }

  // refresh replaces stale display state with the server-authoritative account and provider flags.
  useEffect(()=>{api('session').then(data=>{
    setSnapshot({...data,entries:normalizeEntries(data.entries)})
    if(data.user)setGrade(data.user.grade)
  }).catch(()=>setSnapshot(initialSnapshot))},[])
  useEffect(()=>{try{localStorage.setItem('whale-guest',JSON.stringify(guest))}catch{}},[guest])
  useEffect(()=>{
    // New guest records follow the currently selected grade while existing accounts keep their registered grade.
    if(snapshot.user)setGrade(snapshot.user.grade)
  },[snapshot.user])

  // notify appends visible tutor text and uses the same event as the spoken transcript for consent transparency.
  function notify(text,kind='teacher') {
    setMessages(list=>[...list.slice(-3),{text,kind,id:Date.now()+Math.random()}])
  }

  // saveRecord persists account history on the server and unregistered guest history in browser-local storage.
  function saveRecord(target,action,value) {
    if(snapshot.user) {
      api('record',{problem:target,action,value}).then(data=>setSnapshot(s=>({...s,...data,entries:normalizeEntries(data.entries)})))
        .catch(error=>notify(error.message,'error'))
    } else {
      const id=idOf(target)
      setGuest(current=>{
        const previous=current.find(e=>e.id===id)
        const right=action==='answer' && value===describe(target).answer
        const item={id,problem:target,wrong:action==='answer'&&!right?value:previous?.wrong??null,
          right:right?1:previous?.right||0,saved:Math.max(Number(action==='save'),previous?.saved||0),updated:Date.now()}
        return action==='remove'?current.filter(e=>e.id!==id):[item,...current.filter(e=>e.id!==id)]
      })
    }
  }

  // fresh starts a generated exercise for a catalog topic and clears transient feedback and demonstration state.
  function fresh(kind=problem.kind, announce=true) {
    const next=generate(kind,problem)
    setProblem(next);setStep(0);setAnswer('');setVerdict(null)
    if(announce) notify('換好新題目啦，我們一起試試看。')
  }

  // revisit selects one saved question by its original stable identity.
  function revisit(target) {
    if(validProblem(target))setProblem(target)
    setRoute('class');setModal('');setStep(0);setVerdict(null);setAnswer('')
  }

  // similar uses model variation only for imported photo questions; fixed lessons keep their known grading formula.
  async function similar(target) {
    if(target.kind!==4){revisit(generate(target.kind,target));notify('来一道同类的新题吧！');return}
    setBusy(true)
    try{const result=await api('tutor',{mode:'similar',problem:target,grade});revisit(result.problem);notify('我为你准备了一道同类新题。')}
    catch(error){notify(error.message,'error')}
    finally{setBusy(false)}
  }

  // answer records only parsed finite values and preserves the existing question on an incorrect attempt.
  function submit(value) {
    const number=Number(value)
    if(!String(value).trim()||!Number.isFinite(number)){setVerdict({right:false,text:'请先输入一个数字答案。'});return}
    const result=check(problem,number)
    setVerdict(result);saveRecord(problem,'answer',number)
    if(result.right)notify(result.text)
    else notify(result.text,'hint')
  }

  // act executes a narrow spoken command and returns its result to the voice model.
  // Function outputs give the provider context for its next verbal turn, while
  // the visible activity remains authoritative for any numeric grading.
  function act(command) {
    if(!command||typeof command!=='object')return '没听清操作。请用简短普通话继续提问。'
    switch(command.action) {
      case 'hint':notify(describe(problem).hint,'hint');return describe(problem).hint
      case 'demo':setStep(1);return '已开始演示。请边讲边等待孩子观察。'
      case 'next_step':setStep(current=>Math.min(2,current+1));return '已推进一步，请先问孩子观察到了什么。'
      case 'stop_demo':setStep(0);return '已结束演示，回到独立练习。'
      case 'change':
        if(Number.isInteger(command.topic)&&command.topic>=0&&command.topic<=3)fresh(command.topic,false)
        else fresh(problem.kind,false)
        return '已经换题。先读出题目，让孩子独立尝试。'
      case 'answer':
        if(Number.isFinite(command.value)){
          const result=check(problem,command.value)
          setVerdict(result);saveRecord(problem,'answer',command.value);notify(result.text,result.right?'teacher':'hint')
          return result.text
        }
        return '答案不是有效数字，先请孩子用数字回答。'
      default:return '这个操作不支持，请只解释或提示当前的题目。'
    }
  }

  const voice=useVoice({problem,grade,step,focus,act,message:text=>notify(text)})

  // ask sends a chosen image or written question only after active account, consent and configured-model checks.
  async function ask({image,question}) {
    if(!snapshot.user){setModal('account');setAskError('请先由家长登录或注册，然后再上传学习材料。');return}
    if(!snapshot.services.llm){setAskError('管理者还未配置讲题模型；你仍可使用固定题目的课堂提示。');return}
    setBusy(true);setAskError('')
    try{
      const result=await api('tutor',image?{mode:'photo',image,problem,grade}:{mode:'ask',question,problem,grade})
      if(result.problem){revisit(result.problem);saveRecord(result.problem,'save');notify('我先整理成一道题了，我们一起读一读吧。')}
      if(result.text)notify(result.text)
      setModal('')
    }catch(error){setAskError(error.message)}finally{setBusy(false)}
  }

  // startVoice enforces one guardian-facing consent step before opening a real microphone connection.
  async function startVoice() {
    if(!snapshot.user){setModal('account');notify('请家长先登录家庭账号，再开始语音课堂。','hint');return}
    if(!voiceConsent){setModal('voice-consent');return}
    if(snapshot.services.voice)await voice.start()
    else notify('语音服务尚未配置，可以先用白板演示和文字练习。','hint')
  }

  const count=entries.filter(e=>e.wrong!==null).length
  const lesson=describe(problem)
  if(location.pathname==='/admin')return <Admin/>
  return <div className="app">
    <aside className="sidebar">
      <a className="brand" href="#" onClick={e=>{e.preventDefault();setRoute('class')}}><img src="/whale.svg" alt=""/><span>小鲸课堂<small>一起发现数学的乐趣</small></span></a>
      <div className="family"><div className="profile-avatar">{snapshot.user?snapshot.user.name.slice(0,1):'家'}</div><div><strong>{snapshot.user?snapshot.user.name+' 的课堂':'家庭学习空间'}</strong><small>{snapshot.user?`${grades[grade-1]}年级 · 数学`:'欢迎回来，一起学一点'}</small></div><button aria-label="家庭账号" onClick={()=>setModal('account')}>{snapshot.user?'⌄':'⇥'}</button></div>
      <button className={'nav '+(route==='class'?'selected':'')} onClick={()=>setRoute('class')}><BookOpen/>互动课堂</button>
      <button className={'nav '+(route==='mistakes'?'selected':'')} onClick={()=>setRoute('mistakes')}><NotebookPen/>错题本{count>0&&<i>{count}</i>}</button>
      <button className={'nav '+(route==='book'?'selected':'')} onClick={()=>setRoute('book')}><Bookmark/>学习本</button>
      <div className="sidebar-bottom"><div className="safe-note"><ShieldCheck/><span><b>安心学习</b><small>由家长管理家庭账号</small></span></div><button className="help-button" onClick={()=>setModal('help')}><HelpCircle/> 使用小贴士</button></div>
    </aside>

    <main className="main">
      <header className="topbar"><div className="crumb"><span>我的课堂</span><ChevronRight/><strong>{route==='class'?'今天的学习':route==='mistakes'?'错题本':'学习本'}</strong></div>
        <div className="top-actions"><div className="streak"><span>✦</span>学习的每一步都值得鼓励</div><button className="account-button" onClick={()=>setModal('account')}>{snapshot.user?<><span>{snapshot.user.name.slice(0,1)}</span>{snapshot.user.name}</>:<><LogIn/>家长登录</>}</button><Tool label="更多" onClick={()=>setModal('menu')}><MoreHorizontal/></Tool></div></header>
      <div className="content">
        {route==='class'?<>
          <section className="welcome"><div className="welcome-copy"><div className="eyebrow"><span/>今天也一起加油</div><h1>嗨，小小探索家！</h1><p>准备好了吗？我们来一起发现数学的乐趣 ✨</p><button onClick={()=>setModal('picker')}>{grade}年级数学<ChevronDown/></button></div><img className="teacher" src="/teacher.svg" alt="戴着耳机的小鲸老师"/></section>
          <section className="session-row"><div><span className="session-icon"><Clock3/></span><div><b>{lesson.title}</b><small>{snapshot.user?'家庭进度已保存':'完成练习后，可以加入本机学习记录'}</small></div></div><span className="progress">今日学习 · 课堂自由练习</span><div className="time">{entries.length} <small>条学习记录</small></div></section>
          <Board key={idOf(problem)} problem={problem} grade={grade} step={step} showStep={setStep} point={text=>{setFocus(text);notify(text)}} pick={()=>setModal('picker')} next={()=>fresh()} focus={modal==='focus'} expand={()=>setModal(modal==='focus'?'':'focus')} save={()=>{saveRecord(problem,'save');setShowSaved(true);setTimeout(()=>setShowSaved(false),1800)}} saved={saved} speak={text=>{if('speechSynthesis'in window){speechSynthesis.cancel();speechSynthesis.speak(new SpeechSynthesisUtterance(text))}else notify(text)}} submit={submit} verdict={verdict} answer={answer} setAnswer={setAnswer}/>
          <div className="bottom-panels"><section className="card quick"><header><h3><Sparkles/>学习小提示</h3><span>一步一步来</span></header><p>{lesson.hint}</p><button className="link" onClick={()=>setStep(step?0:1)}>{step?'收起演示':'看看图形演示'}<ArrowRight/></button></section>
            <section className="card quick recent"><header><h3><NotebookPen/>我的学习记录</h3><button className="link" onClick={()=>setRoute('book')}>全部<ArrowRight/></button></header>
              {entries.slice(0,2).map(entry=><button key={entry.id} className="recent-row" onClick={()=>revisit(entry.problem)}><span>{entry.wrong!==null?'再练':'学习'}</span><b>{describe(entry.problem).title}</b><ChevronRight/></button>)}
              {!entries.length&&<p>完成一道题后，会显示在这里。答错的题目会自动加入错题本。</p>}
            </section>
          </div>
        </>:<Notebook entries={entries} user={snapshot.user} mistakes={route==='mistakes'} open={revisit} similar={similar} remove={target=>saveRecord(target,'remove')} back={()=>setRoute('class')}/>}
      </div>
      {route==='class'&&<footer className="voice-dock">
        <div className="dock-left"><div className={'voice-avatar '+(voice.status?'speaking':'')}><img src="/whale.svg" alt=""/></div><span><b>{voice.status==='讲解中'?'小鲸老师正在讲解':voice.status==='正在听'?'小鲸老师正在听你说话':'小鲸老师'}</b><small>{voice.status?voice.status:snapshot.services.voice?'随时可以开始语音课堂':'选择一个方式，开始今天的学习'}</small></span></div>
        <div className="dock-middle">{messages.slice(-1).map(m=><span className={m.kind} key={m.id}>{m.text}</span>)}</div>
        <div className="dock-actions"><button className="photo-button" onClick={()=>{setAskError('');setModal('photo')}}><img src="/whale.svg" alt=""/>拍题讲解</button>
          <button className="ask-button" onClick={()=>{setAskError('');setModal('ask')}}><span><span>Q</span></span><span>问小鲸</span></button>
          {voice.status?<button className="voice-button active" onClick={()=>voice.stop()}><MicOff/>结束语音</button>:
            <button className="voice-button" disabled={!snapshot.services.voice} onClick={startVoice}><Mic/> {snapshot.services.voice?'开始语音':'语音未开通'}</button>}
        </div>
      </footer>}
      {showSaved&&<div role="status" className="toast"><Check/>已记入学习本</div>}
    </main>

    {modal==='account'&&<Account user={snapshot.user} grade={grade} close={()=>{setModal('');setAskError('')}} clearGuest={()=>setGuest([])} apply={data=>{
      setSnapshot({...data,entries:normalizeEntries(data.entries)});setGrade(data.user?.grade||grade);setModal('');setAskError('')
    }}/>}
    {modal==='picker'&&<Picker grade={grade} kind={problem.kind} close={()=>setModal('')} choose={(kind,newGrade)=>{
      setGrade(snapshot.user?snapshot.user.grade:newGrade);fresh(kind,false);setModal('')
    }}/>}
    {(modal==='ask'||modal==='photo')&&<Ask photo={modal==='photo'} close={()=>setModal('')} send={ask} busy={busy} error={askError} enabled={snapshot.services.llm}/>}
    {modal==='voice-consent'&&<section className="consent-backdrop" role="presentation"><div className="consent-card" role="dialog" aria-modal="true" aria-labelledby="voice-title"><span className="consent-icon"><Headphones/></span><h2 id="voice-title">和小鲸老师语音对话</h2><p>开始后，麦克风会持续收音，语音将发送给语音服务商以生成即时回复。家长同意后，孩子可以随时插话或按结束按钮。语音不会保存在课堂账号中。</p>
      <label><input type="checkbox" id="agree"/>我是监护人，已阅读并同意将孩子语音发送给服务商处理。</label><div className="book-actions"><button className="secondary" onClick={()=>setModal('')}>暂不使用</button><button className="primary" onClick={()=>{
        if(!document.getElementById('agree').checked){notify('请先由监护人勾选确认。','hint');return}
        setVoiceConsent(true);localStorage.setItem('whale-voice-consent','yes');setModal('');voice.start()
      }}>开始语音</button></div></div></section>}
    {modal==='help'&&<Picker grade={grade} kind={problem.kind} close={()=>setModal('')} choose={(kind,newGrade)=>{setGrade(snapshot.user?snapshot.user.grade:newGrade);fresh(kind,false);setModal('')}}/>}
    {modal==='menu'&&<Picker grade={grade} kind={problem.kind} close={()=>setModal('')} choose={(kind,newGrade)=>{setGrade(snapshot.user?snapshot.user.grade:newGrade);fresh(kind,false);setModal('')}}/>}
    {modal==='focus'&&<div className="focus-cover"><Tool label="退出专注模式" onClick={()=>setModal('')}><X/></Tool><div><h2>{lesson.title}</h2><Board key={'focus-'+idOf(problem)} problem={problem} grade={grade} step={step} showStep={setStep} point={text=>{setFocus(text);notify(text)}} pick={()=>setModal('picker')} next={()=>fresh()} focus expand={()=>setModal('')} save={()=>saveRecord(problem,'save')} saved={saved} speak={text=>speechSynthesis.speak(new SpeechSynthesisUtterance(text))} submit={submit} verdict={verdict} answer={answer} setAnswer={setAnswer}/></div></div>}
  </div>
}

createRoot(document.getElementById('root')).render(<React.StrictMode><Classroom/></React.StrictMode>)
