import React, {useRef, useState} from 'react'
import { Bookmark, Check, ChevronDown, Eraser, Hand, Maximize2, Minimize2, Pencil, Redo2, RefreshCw, Ruler, Shapes, Trash2, Undo2, Volume2, X, ArrowRight, ChevronLeft, ChevronRight } from 'lucide-react'
import {describe} from './lesson'

// Board.jsx displays a touch-sized exercise with a separate layer for scratch
// work. The drawing layer uses coordinates relative to its own viewport and
// rescales with it, while the diagram uses a fixed mathematical view box.
// Pointer mode leaves the illustration available for tapping its measurements.
// Pen, ruler and eraser modes claim touch gestures only inside the work area.
//
// Each gesture keeps a complete before-state for undo. Switching exercises
// remounts the board so edits from one problem cannot appear over another.
// Demonstrations transform the original pieces in place, which lets learners
// step backward without rebuilding a second version of the figure.

// tools names the available pointer modes and their corresponding accessible controls in display order.
const tools = [[Hand,'点选'],[Pencil,'画笔'],[Eraser,'橡皮擦'],[Ruler,'辅助线']]
// colors keeps strong contrast against the white paper and pale blue geometry fills.
const colors = ['#286cff','#e84952','#158b73','#253956']

// Tool renders a labelled square control that accepts an optional selected state.
export function Tool({label,children,active,...props}) {
  return <button type="button" title={label} aria-label={label} className={'tool'+(active?' active':'')} {...props}>{children}</button>
}

// Fraction draws equal sectors and labels the shaded pieces during the demonstration.
function Fraction({b,h,step}) {
  return <svg className="shape" viewBox="0 0 640 310" aria-label={`圆平均分为 ${b} 份，蓝色部分有 ${h} 份`}>
    {Array.from({length:b},(_,i)=>{
      // Convert slice boundaries into radians starting at twelve o'clock.
      const a = i*2*Math.PI/b - Math.PI/2, end = a + 2*Math.PI/b
      return <g key={i}><path d={`M320 155 L${320+126*Math.cos(a)} ${155+126*Math.sin(a)} A126 126 0 0 1 ${320+126*Math.cos(end)} ${155+126*Math.sin(end)}Z`}
        fill={i<h?'#92cbff':'#fff'} stroke="#2778fa" strokeWidth="3"/>
        {step && (step===1 || i<h) ? <text x={320+91*Math.cos((a+end)/2)} y={163+91*Math.sin((a+end)/2)} textAnchor="middle">{i+1}</text> : null}</g>
    })}
  </svg>
}

// Geometry positions labels, hit targets and movable pieces from shared dimensions.
// A single scale fits the full demonstration, including the second triangle,
// in the view box. A parallelogram's left triangle translates by one base
// length. Rotating a duplicate triangle by a half turn about its right edge
// instead completes a parallelogram. The height line stays perpendicular in
// either case and remains available for an explanation through its hit target.
function Geometry({problem,step,point}) {
  const {kind,b,h} = problem
  if (kind===3) return <Fraction b={b} h={h} step={step}/>
  const rectangle = kind===2, triangle = kind===1
  // The width allowance leaves space on both sides for measurement labels.
  const scale = Math.min(178/h, 440/(b+(rectangle?0:.75*h)))
  const height = h*scale, width=b*scale, shear=rectangle?0:height*.75
  const left=(640-width-shear)/2, top=(300-height)/2
  const base = `M0 ${height}H${width}`, rising=`M0 ${height}L${shear} 0`
  const moved = step===2
  const side = describe(problem).side
  return <svg className="shape" viewBox="0 0 640 310" aria-label={describe(problem).details}>
    <defs>
      <linearGradient id="area" x2=".15" y2="1"><stop stopColor="#d7edff"/><stop offset="1" stopColor="#b7dcff"/></linearGradient>
      <pattern id="squares" patternUnits="userSpaceOnUse" width={scale} height={scale}><path d={`M0 ${scale}V0H${scale}`} fill="none" stroke="#438af1" strokeWidth="2.5"/></pattern>
    </defs>
    <g transform={`translate(${left},${top})`}>
      <g stroke="#2c79f8" strokeWidth="3.7" strokeLinejoin="round" fill="url(#area)">
        <path d={`M${step && !triangle?shear:0} ${height}L${shear} 0${triangle?'':`h${width}`}L${width} ${height}Z`}
          fill={rectangle && step?'url(#squares)':'url(#area)'}/>
        {step>0 && kind===0 && <path className="moving-piece" style={{transform:`translateX(${moved?width:0}px)`}} fill="#ffe4b6" stroke="#ff952e" d={`${rising}V${height}Z`}/>}
        {step>0 && triangle && <path className="moving-piece" style={{transformOrigin:`${(shear+width)/2}px ${height/2}px`,transform:`rotate(${moved?180:0}deg)`}} opacity=".74" fill="#ffe4b6" stroke="#ff952e" d={`${rising}L${width} ${height}Z`}/>}
      </g>
      {!rectangle && <g className="measure height" onClick={()=>point(`橙色虚线与底边成直角，它是这条底边对应的高，长 ${h} 厘米。`)}>
        <path d={`M${shear} 0V${height}`} stroke="#ff8c32" strokeDasharray="8 7" strokeWidth="3.4" fill="none"/>
        <path d={`M${shear} ${height-18}h18v18`} stroke="#fc8d30" strokeWidth="3" fill="#fff4df"/>
        <path d={`M${shear} 0V${height}`} stroke="transparent" strokeWidth="40"/>
        <text x={shear+16} y={height*.5+7} fill="#ed7419">{h} cm</text>
      </g>}
      {!moved && <g className="measure" onClick={()=>point(rectangle?`长方形的宽是 ${h} 厘米。`:`斜边长 ${side} 厘米。它和底边不垂直，不能把它当作高哦。`)}>
        <path d={rising} stroke="transparent" strokeWidth="42"/>
        <text x={shear*.5-24} y={height*.5+6} textAnchor="end">{rectangle?h:side} cm</text>
      </g>}
      <g className="measure" onClick={()=>point(`这条边是${rectangle?'长方形的长':'底边'}，长 ${b} 厘米。`)}>
        <path d={base} stroke="transparent" strokeWidth="42"/>
        <text x={width/2+(moved&&!triangle?shear:0)} y={height+40} textAnchor="middle">{b} cm</text>
      </g>
      {!step && <g className="vertices">
        <text x="-26" y={height+17}>A</text><text x={width+10} y={height+21}>B</text>
        <text x={shear-10} y="-15">{triangle?'C':'D'}</text>
        {!triangle && <text x={shear+width-8} y="-15">C</text>}
      </g>}
      {rectangle && moved && <text x={width/2} y={height/2+6} textAnchor="middle">{b} × {h}</text>}
    </g>
  </svg>
}

// Paper collects pointer paths and exposes a compact scratch toolbar. A
// pointer capture keeps the active gesture associated with its initiating
// finger even when it leaves the paper. Only the first pointer writes a
// stroke. Storing snapshots of completed strokes also gives erasing and
// clearing the same undo behavior as drawing. The uncommitted preview stays
// separate until pointer release so cancellation can discard it safely.
function Paper({problem,step,point,children}) {
  const [mode,setMode] = useState(0)
  const [color,setColor] = useState(colors[0])
  const [palette,setPalette] = useState(false)
  const [past,setPast] = useState([[]]), [future,setFuture] = useState([])
  const [preview,setPreview] = useState(null)
  const drag = useRef(null)
  const lines = past.at(-1)

  // commit publishes a finished gesture and invalidates the old redo branch.
  // Only recent snapshots remain reachable, bounding the history retained while
  // a child draws on the same exercise for an extended time.
  function commit(next) {
    // Keep the most recent fifty undo operations.
    setPast([...past.slice(-50),next]); setFuture([])
  }

  // move updates an active stroke or erases paths under the finger. Pointer
  // coordinates are stored in a normalized square so every stroke follows the
  // drawing surface after a change in device orientation.
  function move(event) {
    const current = drag.current
    if (!current || current.id !== event.pointerId) return
    const box = event.currentTarget.getBoundingClientRect()
    // Normalize both axes to the ink layer's thousand-unit view box.
    const x=(event.clientX-box.left)*1000/box.width, y=(event.clientY-box.top)*1000/box.height
    if (mode===2) {
      // Sample points on each segment so the eraser also works between the two endpoints of a ruler stroke.
      current.next = current.next.filter(line => !line.points.some(([a,b],i,pts) => {
        const [u,v]=pts[i-1] || pts[i], dx=a-u, dy=b-v
        const t=Math.max(0,Math.min(1,((x-u)*dx+(y-v)*dy)/(dx*dx+dy*dy||1)))
        // Use a sixteen-pixel radius regardless of tablet resolution.
        return Math.hypot((u+t*dx-x)*box.width,(v+t*dy-y)*box.height)<16000
      }))
    } else {
      if (mode===3 && current.points.length>1) current.points.pop()
      current.points.push([x,y])
      current.next = [...lines,{color,points:current.points,dashed:mode===3}]
    }
    setPreview(current.next)
  }
  return <div className="paper">
    {children}
    <div className="figure">
      {problem.kind===4 ? <div className="story">{problem.prompt}</div> : <Geometry {...{problem,step,point}}/>}
      <svg viewBox="0 0 1000 1000" preserveAspectRatio="none" className={'ink'+(mode?' draw':'')}
        onPointerDown={e=>{
          if (drag.current) return
          setPalette(false); e.currentTarget.setPointerCapture(e.pointerId)
          drag.current={id:e.pointerId,points:[],next:lines}; move(e)
        }} onPointerMove={move} onPointerCancel={()=>{drag.current=null;setPreview(null)}}
        onPointerUp={e=>{
          if (drag.current?.id!==e.pointerId) return
          move(e);commit(drag.current.next);drag.current=null;setPreview(null)
        }}>
        {(preview||lines).map(({points,color,dashed},i)=><polyline key={i} points={points.join(' ')} stroke={color} strokeDasharray={dashed?'8 6':undefined}
          strokeWidth="3.5" strokeLinecap="round" strokeLinejoin="round" vectorEffect="non-scaling-stroke" fill="none"/>)}
      </svg>
    </div>
    <div className="toolbar">
      {palette && <div className="palette">{colors.map((c,i)=><button aria-label={['蓝色','红色','绿色','黑色'][i]} key={c} style={{background:c}} onClick={()=>{setColor(c);setPalette(false)}}>{color===c&&<Check/>}</button>)}</div>}
      {tools.map(([Icon,name],index)=><Tool key={name} label={name} active={mode===index} aria-pressed={mode===index} onClick={()=>{setMode(index);setPalette(index===1&&!palette)}}>
        <Icon style={index===1?{color}:undefined}/>{index===1&&<i className="pen-color" style={{background:color}}/>}
      </Tool>)}
      <span className="separator"/>
      <Tool label="撤销" disabled={past.length<2} onClick={()=>{setFuture([lines,...future]);setPast(past.slice(0,-1))}}><Undo2/></Tool>
      <Tool label="重做" disabled={!future.length} onClick={()=>{setPast([...past,future[0]]);setFuture(future.slice(1))}}><Redo2/></Tool>
      <Tool label="清空画笔" disabled={!lines.length} onClick={()=>commit([])}><Trash2/></Tool>
    </div>
  </div>
}

// Board binds one exercise to the topic selector, demonstration and numeric
// answer controls. A correct answer locks the field until a fresh exercise is
// loaded, while an incorrect answer can be edited and submitted again.
export function Board({problem,grade,step,showStep,point,pick,next,focus,expand,save,saved,speak,submit,verdict,answer,setAnswer}) {
  const info = describe(problem)
  const right = verdict?.right
  const prompt = problem.kind===4 ? '读一读，试着解决这道题。' : info.prompt
  return <section className="board card">
    <div className="board-head">
      <button className="topic" onClick={pick}><span><Shapes size={22}/></span>{grade}年级数学<ChevronDown size={16}/></button>
      <span className="divider"/><strong>{info.title}</strong>
      <div className="board-actions">
        <button className="change" onClick={next}><RefreshCw size={18}/>换一题</button>
        <Tool label={saved?'已收藏到学习本':'收藏到学习本'} onClick={save}><Bookmark style={saved?{color:'#347bfa',fill:'#347bfa'}:{}}/></Tool>
        <Tool label={focus?'退出专注模式':'专注模式'} onClick={expand}>{focus?<Minimize2/>:<Maximize2/>}</Tool>
      </div>
    </div>
    <Paper {...{problem,step,point}}>
      <div className="question"><span className="tag">{step?'演示':'练习'}</span><h1>{prompt}</h1><Tool label="朗读题目" onClick={()=>speak(problem.kind===4?info.prompt:prompt+info.details)}><Volume2/></Tool></div>
    </Paper>
    {step ? <div className="answer demo-controls"><Tool label="上一步" disabled={step===1} onClick={()=>showStep(1)}><ChevronLeft/></Tool><strong>第 {step} / 2 步</strong>
      <button className="primary" onClick={()=>showStep(step===2?0:2)}>{step===1?'下一步':'自己试试'}<ChevronRight/></button>
      <Tool label="结束演示" onClick={()=>showStep(0)}><X/></Tool></div> :
    <form className={'answer'+(verdict?right?' good':' wrong':'')} onSubmit={e=>{e.preventDefault(); if (right) next();else submit(answer)}}>
      <label htmlFor="answer">我的答案</label>
      <input id="answer" inputMode="decimal" autoComplete="off" maxLength={17} placeholder="请输入答案" value={answer} readOnly={right} onChange={e=>setAnswer(e.target.value)}/>
      <span className="unit">{info.unit}</span>
      {verdict && <span className="result">{right?'答对啦！':'再想想'}</span>}
      <button className="primary" type="submit">{right?'下一题':'提交答案'}<ArrowRight size={21}/></button>
    </form>}
  </section>
}
