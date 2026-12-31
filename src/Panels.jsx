import React, {useEffect, useRef, useState} from 'react'
import {ArrowRight, BookOpen, Bookmark, Camera, Check, ChevronRight, ImagePlus, KeyRound, LogOut, RotateCw, Send, Trash2, X} from 'lucide-react'
import {describe,topics} from './lesson'
import {api} from './voice'
import {Tool} from './Board'

// Panels.jsx provides the classroom's secondary screens. Native dialogs keep
// keyboard focus inside the current task and a common close action returns
// learners to their exercise. The parent handles recording and authentication
// so this module never has to cache a password or provider credential in
// browser storage.
//
// Photo selection creates an in-memory preview for family review. Only the
// downscaled image is submitted after confirmation. The notebook renders the
// same exercise objects as the board and navigates through parent callbacks,
// preserving the distinction between revisiting a mistake and generating a
// related question. Administrator controls live at a separate URL.

// grades supplies the short Chinese numerals used in compact topic and profile controls.
export const grades = ['一','二','三','四','五','六']

// Modal opens a focus-trapped dialog and forwards Escape and backdrop clicks.
// The close callback belongs to the parent so it can cancel pending requests
// before removing the dialog from the document.
export function Modal({title,close,children}) {
  const ref=useRef(null)
  useEffect(()=>{
    if(!ref.current.open)ref.current.showModal()
    return ()=>{if(ref.current?.open)ref.current.close()}
  },[])
  return <dialog ref={ref} aria-label={title} onCancel={close} onClick={e=>{if(e.target===ref.current) close()}}>
    <div className="modal"><header><h2>{title}</h2><Tool label="关闭" onClick={close}><X/></Tool></header>{children}</div>
  </dialog>
}

// Account offers separate login and guardian registration flows. Successful
// requests replace the complete classroom session. Guest entries stay on the
// tablet to avoid importing another family's local practice history.
export function Account({user,grade,apply,close,clearGuest}) {
  const [register,toggle]=useState(false), [error,report]=useState(''),[busy,setBusy]=useState(false)
  return <Modal title={user?'家庭账号':register?'注册家庭账号':'欢迎来到小鲸课堂'} close={close}>
    {user?<><h3>{user.name} · {grades[user.grade-1]}年级</h3><p>本账号的错题本和学习本会保存在服务器上，登录后可跨设备查看。</p>
      <div className="account-actions"><button className="secondary wide" onClick={()=>api('logout',{}).then(apply).catch(e=>report(e.message))}><LogOut/>退出登录</button>
        <button className="danger wide" onClick={async()=>{
          if(!window.confirm('确定删除家庭账号？此账号下的学习记录将一并删除。'))return
          try{apply(await fetch('/api/account',{method:'DELETE',headers:{'Content-Type':'application/json'},body:'{}'}).then(async response=>{
            const data=await response.json();if(!response.ok)throw new Error(data.error||'暂时无法删除账号。');return data
          }))}catch(error){report(error.message)}
        }}>删除账号和学习记录</button></div></>:
    <form className="stack" onSubmit={async e=>{
      e.preventDefault();setBusy(true);report('')
      const data=new FormData(e.currentTarget)
      try {apply(await api('auth',{mode:register?'register':'login',name:data.get('name'),password:data.get('password'),grade:Number(data.get('grade')),guardian:data.has('guardian')}))}
      catch(err) {report(err.message)} finally {setBusy(false)}
    }}>
      <p>{register?'请家长设置用户名和密码，不需要填写孩子的真实姓名。':'登录后可在不同设备上查看错题和学习记录。'}</p>
      <label>用户名<input name="name" autoComplete="username" required minLength="2" maxLength="24" placeholder="输入用户名"/></label>
      <label>密码<input type="password" name="password" autoComplete={register?'new-password':'current-password'} required minLength="8" maxLength="128" placeholder="至少 8 位"/></label>
      {register&&<><label>孩子的年级<select name="grade" defaultValue={grade}>{grades.map((g,i)=><option value={i+1} key={g}>{g}年级</option>)}</select></label>
        <label className="consent"><input required name="guardian" type="checkbox"/>我是监护人，同意保存学习记录。主动使用 AI 时，相关题目、语音或照片会发送给模型服务商处理。</label></>}
      <button disabled={busy} className="primary">{busy?'请稍候…':register?'注册并登录':'登录'}</button>
      <button type="button" className="link" onClick={()=>{report('');toggle(!register)}}>{register?'已有账号？去登录':'没有账号？注册家庭账号'}</button>
      {!register&&<button type="button" className="danger wide" onClick={()=>{
        if(window.confirm('确定清除保存在这台设备上的错题和学习记录？')){clearGuest();close()}
      }}><Trash2/>清除此设备的访客记录</button>}
    </form>}
    {error&&<p className="error" role="alert">{error}</p>}
  </Modal>
}

// Picker changes the teaching grade and opens a fresh exercise from the catalog.
export function Picker({grade,kind,choose,close}) {
  const [selected,set]=useState(grade)
  return <Modal title="今天想学什么？" close={close}>
    <div className="grades">{grades.map((g,i)=><button className={selected===i+1?'chosen':''} key={g} onClick={()=>set(i+1)}>{g}年级</button>)}</div>
    <p>数学练习 · 选择知识点</p>
    <div className="stack tight">{topics.map((topic,i)=><button className={'row '+(i===kind?'chosen':'')} key={topic} onClick={()=>choose(i,selected)}>{topic}<ChevronRight/></button>)}</div>
  </Modal>
}

// shrink converts an explicitly selected photograph into an upload preview.
// Encoding fresh canvas pixels removes original file metadata. The caller
// retains the result only while the confirmation dialog remains open.
async function shrink(file) {
  const image=new Image()
  image.src=URL.createObjectURL(file)
  try {
    await image.decode()
    const canvas=document.createElement('canvas')
    // Limit the longest side to preserve legibility without uploading the full camera image.
    const scale=Math.min(1,1500/Math.max(image.width,image.height))
    canvas.width=Math.round(image.width*scale);canvas.height=Math.round(image.height*scale)
    canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height)
    return canvas.toDataURL('image/jpeg',.83)
  } finally {
    // Release the original photo URL on decode errors as well as after a successful canvas conversion.
    URL.revokeObjectURL(image.src)
  }
}

// Ask prepares a single photo or short written question for the tutor.
// Unconfigured installations allow previews, but only the parent can authorize
// an upload after checking login and provider availability.
export function Ask({photo,close,send,busy,error,enabled}) {
  const [image,set]=useState(''),[problem,warn]=useState('')
  return <Modal title={photo?'拍照讲题':'问问小鲸老师'} close={close}>
    <form className="stack" onSubmit={e=>{e.preventDefault();send({image,question:new FormData(e.currentTarget).get('question')})}}>
      {photo?<><p>只拍一道有数值答案的数学题。请遮住姓名、学校和人脸，确认后再上传。</p>
        {image&&<img className="preview" src={image} alt="待识别的题目"/>}
        <div className="photo-buttons">{['拍照','从相册选择'].map((label,i)=><label key={label} className="secondary">{i?<ImagePlus/>:<Camera/>}{label}
          <input type="file" accept="image/*" capture={i?undefined:'environment'} disabled={busy} onChange={async e=>{
            const file=e.target.files[0]
            if(!file) return
            warn('');set('')
            try{set(await shrink(file))}catch{warn('图片无法读取，请换一张清晰的照片。')}
          }}/></label>)}</div></>:<textarea required name="question" maxLength="500" placeholder="告诉我，你在哪里卡住了？"/>}
      {!enabled&&<small>讲题模型尚未开通，当前可以使用课堂提示和图形演示。</small>}
      {(problem||error)&&<span className="error">{problem||error}</span>}
      <button className="primary" disabled={!enabled||busy||(photo&&!image)}><Send/>{busy?'老师正在看题…':photo?'识别题目':'发送问题'}</button>
    </form>
  </Modal>
}

// Notebook filters the current family's exercises and offers direct or related
// practice. Corrected items retain their wrong submission, letting learners
// review the original mistake while tracking a later successful attempt.
export function Notebook({entries,user,mistakes,open,similar,remove,back}) {
  const [filter,set]=useState('全部'),[pending,confirm]=useState(null)
  const rows=entries.filter(e=>!mistakes || e.wrong!==null)
  const names=[...new Set(rows.map(e=>describe(e.problem).title))]
  const shown=names.includes(filter)?rows.filter(e=>describe(e.problem).title===filter):rows
  return <section className="card book">
    <header><div><h1>{mistakes?'错题本':'学习本'} <small>{rows.length} 题</small></h1><p>{user?'已登录 · '+user.name:'访客记录仅保存在这台设备上'}</p></div>
      {shown.length>0&&<button className="primary" onClick={()=>similar(shown[Math.floor(Math.random()*shown.length)].problem)}><RotateCw/>随机练一题</button>}</header>
    {rows.length===0?<div className="empty"><BookOpen size={54}/><h2>{mistakes?'还没有错题':'还没有学习记录'}</h2>
      <p>{mistakes?'答错的题目会自动收在这里，方便你随时再练。':'做过的题目和收藏的练习会出现在这里。'}</p><button className="primary" onClick={back}>回到课堂<ArrowRight/></button></div>:<>
      <div className="filters">{['全部',...names].map(n=><button key={n} className={(names.includes(filter)?filter:'全部')===n?'chosen':''} onClick={()=>set(n)}>{n}</button>)}</div>
      {shown.map(entry=>{
        const info=describe(entry.problem)
        return <article key={entry.id}><div><h3>{!!entry.saved&&<Bookmark/>}{info.title}<small>{entry.right?'已答对':entry.wrong===null?'已收藏':'待复习'}</small></h3><p>{info.details}</p>
          {entry.wrong!==null&&<small>上次错答：{entry.wrong} {info.unit}</small>}
          <details><summary>查看解题方法</summary><p>{info.explain}</p></details></div>
          <div className="book-actions"><button className="secondary" onClick={()=>open(entry.problem)}>再做一次</button><button className="secondary" onClick={()=>similar(entry.problem)}>练同类题</button><Tool label="删除记录" onClick={()=>confirm(entry.problem)}><Trash2/></Tool></div></article>
      })}</>}
    {pending&&<Modal title="删除学习记录？" close={()=>confirm(null)}><p>这道题会同时从学习本和错题本中移除。</p><button className="primary wide" onClick={()=>{remove(pending);confirm(null)}}>确认删除</button></Modal>}
  </section>
}

// Admin operates the two service key slots from a separate password-gated
// screen. Empty input cannot silently replace an active key; disabling a slot
// requires a separate confirmation and sends an explicit empty override.
export function Admin() {
  const [token,setToken]=useState(''),[state,set]=useState(null),[notice,tell]=useState('')
  // change authenticates a status read or writes one service key. The server
  // returns configuration flags only, so the administrator must reenter a key
  // whenever a previously disabled slot is needed again.
  async function change(name,value) {
    try {set(await api('admin',{token,name,value}));tell(name?'配置已更新，下次请求生效。':'')}
    catch(err){tell(err.message)}
  }
  return <main className="admin card stack"><h2><KeyRound/> 小鲸课堂 · 密钥管理</h2>
    {!state?<form className="stack" onSubmit={e=>{e.preventDefault();change()}}><label>服务端管理口令<input type="password" required value={token} onChange={e=>setToken(e.target.value)}/></label><button className="primary">进入管理</button></form>:<>
      {['voice','llm'].map((name,i)=><form key={name} className="stack" onSubmit={e=>{e.preventDefault();change(name,e.currentTarget.keyText.value.trim());e.currentTarget.reset()}}>
        <h3>{i?'讲题模型 · DeepSeek':'全双工语音 · WebRTC'} <small>{state[i?'llm':'voiceKey']?'已设置':'未设置'}</small></h3>
        {!i&&!state.workspace&&<small>还需在服务器设置 VOICE_WORKSPACE_ID。</small>}
        <input name="keyText" type="password" autoComplete="off" required pattern="\S+" maxLength="512" placeholder="输入新 API Key"/>
        <div className="book-actions"><button className="primary"><Check/>保存密钥</button><button type="button" className="secondary" onClick={()=>{if(window.confirm('确定停用这个服务？')) change(name,'')}}>停用</button></div>
      </form>)}<button className="link" onClick={()=>{set(null);setToken('');tell('')}}>退出管理</button></>}
    <span role="status">{notice}</span><a href="/">返回课堂</a></main>
}
