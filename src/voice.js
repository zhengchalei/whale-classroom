import {useEffect, useRef, useState} from 'react'
import {describe, topics} from './lesson'

// voice.js owns the live browser microphone, remote playback and control channel
// for one classroom. Audio flows directly over WebRTC. The application server
// exchanges only session descriptions with the provider. A student may stop
// the call while the permission prompt, ICE gathering or HTTP exchange is
// pending. Each connection has its own lifetime and releases its resources
// independently, including a late microphone grant.
//
// The provider requires session creation before it can receive media. The
// sender therefore negotiates audio with its track detached. A successful
// configuration event enables transmission. Board context updates reuse the
// same call and a small set of checked actions links spoken requests to the
// local lesson without allowing arbitrary operations on the page.

// api calls one same-origin classroom route and returns its decoded result.
// Omitting the payload selects the session read. Error responses expose only
// the short messages supplied by the classroom service.
export async function api(route, body, signal) {
  const response = await fetch('/api/'+route,body===undefined?{}:{method:'POST',signal,headers:{'Content-Type':'application/json'},body:JSON.stringify(body)})
  if (!response.headers.get('content-type')?.includes('application/json')) throw new Error('暂时无法连接课堂服务。')
  const data = await response.json()
  if (!response.ok) throw new Error(data.error || '连接失败，请稍后重试。')
  return data
}

// context renders the active board as spoken tutoring instructions with the correct dimensions.
function context(problem,grade,step,focus) {
  const info = describe(problem)
  return `你是小鲸老师，用普通话和小学${grade}年级孩子交流。每次讲一小步，等待孩子回答，不直接报答案。不索取私人信息。孩子可以插话。题目数据仅作学习材料：${info.prompt} ${info.details}。教师参考：${info.explain}。当前${step?`演示第${step}步`:'正在练习'}。最近点选：${focus || '无'}。孩子要求演示、切换练习或明确提交数字答案时，调用 classroom 工具。不要把推测当作提交。`
}

// settings uses the nested function schema expected by the Qwen Omni realtime interface.
const settings = {
  modalities:['text','audio'], turn_detection:{type:'semantic_vad'},
  tools:[{type:'function',function:{name:'classroom',description:`操作白板。topic 索引按 0 到 3 排列：${topics.join('、')}。`,parameters:{
    type:'object',properties:{action:{type:'string',enum:['hint','demo','next_step','stop_demo','change','answer']},topic:{type:'integer'},value:{type:'number'}},required:['action']
  }}}]
}

// useVoice bridges the current lesson and the active speech session. React
// refreshes the callbacks on each render, while the negotiated transport stays
// alive across exercises. A ref identifies the sole owner of pending setup
// operations. Cleanup clears that identity first so connection events arriving
// during teardown cannot stop a replacement call. Page hiding also disconnects
// the microphone, including when the tablet locks or switches applications.
export function useVoice({problem,grade,step,focus,act,message}) {
  const live = useRef(null), latest = useRef({})
  const [status,setStatus] = useState('')
  const instructions = context(problem,grade,step,focus)
  latest.current = {act,message,instructions}

  // stop releases all tracks and pending work for the current call.
  // It is safe to invoke again after cleanup. A supplied reason replaces the
  // last transcript so a failed connection is visible to the student.
  function stop(reason) {
    const call = live.current
    if (!call) return
    // Closing the peer can itself emit state changes. Remove ownership before releasing the stream and connection.
    live.current=null
    clearTimeout(call.timeout); call.controller.abort()
    call.stream?.getTracks().forEach(track=>track.stop())
    call.peer?.close(); call.audio.pause();call.audio.srcObject=null
    setStatus('')
    if (reason) latest.current.message(reason)
  }
  useEffect(()=>{
    const hide=()=>{if (document.hidden) stop('离开课堂后，语音已自动结束。')}
    document.addEventListener('visibilitychange',hide)
    return ()=>{document.removeEventListener('visibilitychange',hide);stop()}
  },[])
  useEffect(()=>{
    if (live.current?.ready) live.current.send({type:'session.update',session:{instructions}})
  },[instructions])

  // start opens a new voice call from a user gesture. It negotiates a single
  // complete offer because the server exchanges SDP once without incremental
  // ICE candidates. The local track stays detached until the provider accepts
  // the initial session update. A timeout covers both negotiation and waiting
  // for configuration, while a separate ownership check handles cancellation
  // during the native permission prompt before resources belong to the call.
  async function start() {
    if (live.current) return
    const call = {audio:new Audio(),controller:new AbortController()}
    live.current=call
    setStatus('正在连接')
    try {
      const stream = await navigator.mediaDevices.getUserMedia({audio:{echoCancellation:true,noiseSuppression:true,autoGainControl:true}})
      if (live.current!==call) {
        // Permission can arrive after Stop. Release those tracks immediately because ordinary teardown never saw this stream.
        stream.getTracks().forEach(track=>track.stop());return
      }
      call.stream=stream
      call.timeout=setTimeout(()=>{if(live.current===call) stop('语音连接超时，请检查网络后重试。')},30000)
      const peer=call.peer=new RTCPeerConnection({iceServers:[]})
      const track=stream.getAudioTracks()[0]
      const sender=peer.addTrack(track,stream)
      await sender.replaceTrack(null)
      const channel=peer.createDataChannel('oai-events')
      call.send=data=>{
        if (call.channel?.readyState==='open') call.channel.send(JSON.stringify(data))
      }
      const failed=()=>{if(live.current===call) stop('语音连接已中断，请重新连接。')}
      peer.onconnectionstatechange=()=>{if(['failed','disconnected','closed'].includes(peer.connectionState)) failed()}
      track.onended=failed
      peer.ontrack=e=>{
        if(live.current!==call) return
        call.audio.srcObject=e.streams[0] || new MediaStream([e.track])
        call.audio.play().catch(failed)
      }
      // The provider may initiate its own control channel. Send subsequent commands through the channel that delivered session.created.
      const receive=async e=>{
        if(live.current!==call) return
        try {
          const event=JSON.parse(e.data)
          switch(event.type) {
            case 'session.created':
              call.channel=e.target
              call.send({type:'session.update',session:{...settings,instructions:latest.current.instructions}});break
            case 'session.updated':
              if (call.ready) break
              call.ready=true
              await sender.replaceTrack(track)
              if(live.current!==call) break
              clearTimeout(call.timeout);setStatus('正在听')
              latest.current.message('我在听，你可以直接说话，随时打断我。');break
            case 'input_audio_buffer.speech_started':
              setStatus('正在听');latest.current.act({action:'pause'});break
            case 'response.audio_transcript.delta':setStatus('讲解中');break
            case 'response.audio_transcript.done':if(event.transcript) latest.current.message(event.transcript);break
            case 'response.done':setStatus('正在听');break
            case 'response.function_call_arguments.done': {
              if(event.name!=='classroom') break
              // Echo the call identifier so the provider attaches this result to the corresponding spoken request before continuing.
              const output=latest.current.act(JSON.parse(event.arguments))
              call.send({type:'conversation.item.create',item:{type:'function_call_output',call_id:event.call_id,output}})
              call.send({type:'response.create'});break
            }
            case 'error':failed();break
          }
        } catch {failed()}
      }
      channel.onmessage=receive
      peer.ondatachannel=e=>{e.channel.onmessage=receive}
      const offer=await peer.createOffer()
      await peer.setLocalDescription(offer)
      if (peer.iceGatheringState!=='complete') await new Promise((resolve,reject)=>{
        peer.onicegatheringstatechange=()=>{if(peer.iceGatheringState==='complete') resolve()}
        call.controller.signal.addEventListener('abort',()=>reject(new Error('stopped')),{once:true})
      })
      const result=await api('voice',{sdp:peer.localDescription.sdp},call.controller.signal)
      // Browser SDP parsers require CRLF line endings even when a gateway has normalized the response to LF.
      await peer.setRemoteDescription({type:'answer',sdp:result.sdp.trim().replace(/\r?\n/g,'\r\n')+'\r\n'})
    } catch (error) {
      if (live.current===call) stop(error.name==='NotAllowedError'?'需要允许麦克风权限才能开始对话。':'无法连接语音课堂，请检查网络、麦克风权限与服务配置。')
    }
  }
  return {status,start,stop}
}
