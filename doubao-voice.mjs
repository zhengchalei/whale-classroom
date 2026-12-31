import { randomUUID } from 'node:crypto'
import { WebSocket, WebSocketServer } from 'ws'
import { describe, validProblem } from './src/lesson.js'

// doubao-voice.mjs relays one native tablet conversation to the current
// SeedRealtime JSON WebSocket API. The classroom server authenticates the
// family's upgrade, supplies the provider API key, and constructs teacher
// instructions from a validated board exercise. Audio frames pass through
// memory; transcripts and recordings do not enter SQLite or the notebook.
//
// Each session starts muted and unmutes only after the child's explicit microphone
// action. A tablet stop commits the input; the provider can also detect the end
// of speech and start the reply first. Both paths mute the provider while the
// child hears the answer. Closing either socket starts bounded session cleanup
// and releases the family slot even when the provider omits its acknowledgment.

// These limits govern JSON frames, audio buffering, turn size and one call's lifetime.
const maxProviderFrame = 256 * 1024
const maxQueuedBytes = 256 * 1024
const pcmChunkBytes = 640 // 20 ms, 16 kHz, s16le mono

// sessionContext creates the documented SeedRealtime session and extension payload.
// The caller supplies a validated board problem and the authenticated family's
// stored grade. Audio formats match VoiceAudio.kt's microphone and speaker
// streams, while the instructions direct the model to act as a child-safe math
// tutor. Search, music and tool calling stay disabled for the lesson-only turn.
export function sessionContext(problem, grade, id) {
  const {prompt, details, explain} = describe(problem)
  return {
    type:'session.create',
    event_id:randomUUID(),
    session:{
      id,
      model:'1.3.0.0',
      instructions:`你是小鲸老师，带小学${grade}年级学生学数学。当前白板题：${prompt} ${details}。参考解法：${explain}。用普通话一次讲一个步骤，鼓励孩子思考。只聊小学数学，不索取个人信息，不唱歌。`,
      audio:{
        input:{format:{type:'pcm',rate:16000}},
        output:{format:{type:'pcm_s16le',rate:24000},voice:'zh_female_vv_jupiter_bigtts'}
      },
      tools:[]
    },
    extension:{
      asr:{extra:{}},
      tts:{extra:{}},
      dialog:{extra:{strict_audit:true,enable_volc_websearch:false,enable_music:false}}
    }
  }
}

// attachDoubaoVoice adds the paid voice upgrade to an HTTP classroom server.
// authenticate resolves only the native Bearer session, including on periodic
// call checks. credentials stays in the server process; connect can be injected
// to test the relay without provider credentials. Installation-wide and per-user
// minute windows, a simultaneous-call cap and a call deadline bound usage.
export function attachDoubaoVoice(server, {authenticate, credentials, connect = (url, options) => new WebSocket(url, options)}) {
  const sockets = new WebSocketServer({noServer:true, maxPayload:4096, perMessageDeflate:false})
  const active = new Set()
  const attempts = []
  server.on('upgrade', (req, socket, head) => {
    const reject = status => socket.end(`HTTP/1.1 ${status}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`)
    if (req.url !== '/api/doubao/realtime') return reject('404 Not Found')
    // Native requests use a bearer token; browser-origin upgrades and cookie-only sessions are rejected before provider access.
    const user = !req.headers.origin && authenticate(req)
    if (!user) return reject('401 Unauthorized')
    const apiKey = credentials()
    if (!apiKey) return reject('503 Service Unavailable')
    const now = Date.now()
    // Keep one installation-wide minute window so reconnects cannot multiply the provider start allowance.
    while (attempts.length && attempts[0].at <= now - 60_000) attempts.shift()
    if (active.has(user.id) || active.size >= 8 || attempts.length >= 30 ||
        attempts.filter(attempt => attempt.id === user.id).length >= 5) return reject('429 Too Many Requests')
    sockets.handleUpgrade(req, socket, head, tablet => {
      active.add(user.id)
      attempts.push({id:user.id, at:now})
      relay(tablet, user, apiKey, connect, () => !!authenticate(req), () => active.delete(user.id))
    })
  })
}

// relay coordinates one authenticated tablet and one provider socket. The first
// tablet frame binds the session to a valid exercise before the paid provider
// connection opens. Readiness follows session.created. The tablet's open capture
// and provider's open input are tracked separately: an automatic reply closes
// provider input immediately, while the tablet's final frames and end message
// may still be in transit. Provider audio arrives as base64 JSON and is decoded
// to raw PCM for Android, with a bounded queue to prevent playback lag growing.
function relay(tablet, user, apiKey, connect, authorized, release) {
  const sessionId = randomUUID()
  let upstream
  let phase = 'awaiting-problem'
  // captureOpen records the tablet's begin/end boundary; forwardAudio can close
  // sooner when the provider replies. response keeps the provider's reply open
  // until done or canceled, including while the tablet finishes stopping capture.
  let captureOpen = false // Tablet capture boundary.
  let forwardAudio = false // Provider input gate.
  let response = 'idle' // Provider reply phase.
  let hasAudio = false // Input reached provider.
  let stopDeadline
  let windowStart = Date.now()
  let inputBytes = 0
  const startup = setTimeout(() => fail('豆包语音连接超时，请重试。'), 18_000)
  const maxCall = setTimeout(() => fail('本次语音已满 5 分钟，可重新开始。'), 300_000)
  const sessionCheck = setInterval(() => { if (!authorized()) fail('登录已失效，请重新登录。') }, 10_000)

  // sendTablet forwards one safe JSON status while the native socket is open.
  function sendTablet(body) {
    if (tablet.readyState === WebSocket.OPEN) tablet.send(JSON.stringify(body))
  }

  // sendProvider serializes a documented event in the provider socket's WebSocket
  // order. The caller supplies event-specific fields and handles the failure if
  // the upstream transport has already stopped accepting frames.
  function sendProvider(type, fields = {}) {
    if (upstream?.readyState !== WebSocket.OPEN) throw new Error('provider closed')
    upstream.send(JSON.stringify({type, event_id:randomUUID(), ...fields}))
  }

  // releaseBoth stops every phase timer, closes the upstream transport and releases this family slot once.
  function releaseBoth() {
    if (phase === 'closed') return
    phase = 'closed'
    clearTimeout(startup)
    clearTimeout(maxCall)
    clearTimeout(stopDeadline)
    clearInterval(sessionCheck)
    if (upstream && upstream.readyState < WebSocket.CLOSING) upstream.terminate()
    release()
  }

  // stop sends the provider's session.close while its session can still acknowledge.
  // A disconnect during startup has no usable session, so it terminates directly.
  // The closing deadline releases the tablet slot even if session.closed never arrives.
  function stop() {
    if (['closing-session','closed'].includes(phase)) return
    // Replace startup and authorization timers with the cleanup deadline before asking the provider to close.
    clearTimeout(startup)
    clearTimeout(maxCall)
    clearInterval(sessionCheck)
    if (upstream?.readyState === WebSocket.OPEN && phase === 'ready') {
      phase = 'closing-session'
      try {
        sendProvider('session.close')
        stopDeadline = setTimeout(releaseBoth, 2000)
      } catch { releaseBoth() }
    } else releaseBoth()
  }

  // fail returns one bounded diagnostic and closes both sides through normal cleanup.
  function fail(message) {
    sendTablet({type:'error', message})
    if (tablet.readyState === WebSocket.OPEN) tablet.close(1011)
    stop()
  }

  // handleProvider advances the SeedRealtime session and reply state from JSON
  // text frames. It forwards PCM only for a reply that has started, and sends a
  // terminal status after its preceding PCM messages on the same tablet socket.
  // A reply can start during capture when SeedRealtime detects the end of speech;
  // in that case the relay mutes upstream and lets the tablet acknowledge the stop.
  function handleProvider(data, binary) {
    try {
      if (binary || data.length > maxProviderFrame) throw new Error('format')
      const event = JSON.parse(data.toString())
      if (typeof event?.type !== 'string') throw new Error('event')
      if (phase === 'closing-session') {
        if (event.type === 'session.closed') releaseBoth()
        return
      }
      if (event.type === 'error' || event.type === 'session.closed') {
        fail('豆包语音会话失败，请检查 API Key 和实时语音服务状态。')
      } else if (event.type === 'session.created' && phase === 'starting') {
        clearTimeout(startup)
        phase = 'ready'
        sendProvider('input_audio_mute.commit')
        sendTablet({type:'ready'})
      } else if (event.type === 'response.created' && phase === 'ready' && (forwardAudio || response === 'pending')) {
        // Cut off provider input before notifying the tablet, which can still have microphone frames in transit.
        if (forwardAudio) {
          forwardAudio = false
          sendProvider('input_audio_mute.commit')
        }
        response = 'streaming'
        sendTablet({type:'response-started'})
      } else if (event.type === 'response.output_audio.delta' && phase === 'ready' && response === 'streaming') {
        const encoded = event.delta
        if (typeof encoded !== 'string' || encoded.length > maxProviderFrame * 2) throw new Error('audio')
        const audio = Buffer.from(encoded, 'base64')
        if (!audio.length || audio.length % 2 || tablet.bufferedAmount > maxQueuedBytes) return fail('语音播放连接跟不上，请重试。')
        if (tablet.readyState === WebSocket.OPEN) tablet.send(audio, {binary:true})
      } else if (event.type === 'response.canceled' && phase === 'ready' && response !== 'idle') {
        response = 'idle'
        sendTablet({type:'response-canceled'})
      } else if (event.type === 'response.done' && phase === 'ready' && response === 'streaming') {
        response = 'idle'
        sendTablet({type:'turn-ended'})
      }
    } catch {
      fail('豆包语音返回了无法读取的数据。')
    }
  }

  tablet.on('error', stop)
  tablet.on('close', stop)
  tablet.on('message', (data, binary) => {
    if (phase === 'closed' || phase === 'closing-session') return
    if (binary) {
      if (phase !== 'ready' || !captureOpen || !data.length || data.length > pcmChunkBytes || data.length % 2) {
        return fail('收到无效的麦克风数据。')
      }
      const now = Date.now()
      // Permit scheduling jitter above the expected 32 kB/s while bounding unusually fast microphone uploads.
      if (now - windowStart >= 1000) { windowStart = now; inputBytes = 0 }
      inputBytes += data.length
      if (inputBytes > 64_000) return fail('麦克风连接跟不上，请重试。')
      // Frames already in transit may arrive after an automatic reply, until the tablet's end message closes capture.
      if (!forwardAudio) return
      if (upstream.bufferedAmount > maxQueuedBytes) return fail('麦克风连接跟不上，请重试。')
      try {
        sendProvider('input_audio_buffer.append', {audio:data.toString('base64')})
        hasAudio = true
      } catch { fail('麦克风连接已断开，请重试。') }
      return
    }
    let message
    try { message = JSON.parse(data.toString()) } catch { return fail('语音请求格式不正确。') }
    if (phase === 'awaiting-problem' && message?.type === 'open' && [0,1,2,3].includes(message.problem?.kind) && validProblem(message.problem)) {
      phase = 'starting'
      try {
        upstream = connect('wss://openspeech.bytedance.com/api/v3/realtime', {
          handshakeTimeout:12_000,
          maxPayload:maxProviderFrame,
          perMessageDeflate:false,
          followRedirects:false,
          headers:{'X-Api-Key':apiKey}
        })
        upstream.on('open', () => upstream.send(JSON.stringify(sessionContext(message.problem, user.grade, sessionId))))
        upstream.on('message', handleProvider)
        upstream.on('error', () => {
          if (!phase.startsWith('closing-') && phase !== 'closed') fail('无法连接豆包实时语音，请检查 API Key 和服务开通状态。')
        })
        upstream.on('close', () => {
          if (!phase.startsWith('closing-') && phase !== 'closed') fail('豆包语音连接已断开，请重试。')
          releaseBoth()
        })
      } catch { fail('无法启动豆包实时语音，请检查服务端配置。') }
    } else if (phase === 'ready' && message?.type === 'begin' && !captureOpen && response === 'idle') {
      try {
        sendProvider('input_audio_unmute.commit')
        captureOpen = true
        forwardAudio = true
        hasAudio = false
      } catch { fail('无法开始麦克风输入，请重试。') }
    } else if (phase === 'ready' && message?.type === 'end' && captureOpen) {
      captureOpen = false
      // An automatic reply has already closed provider input; this end message only acknowledges the tablet's stop.
      if (!forwardAudio) return
      forwardAudio = false
      try {
        // An immediate tap can end before the first frame; skip the empty commit and restore the tablet controls.
        if (hasAudio) {
          sendProvider('input_audio_buffer.commit')
          response = 'pending'
        }
        sendProvider('input_audio_mute.commit')
        if (!hasAudio) sendTablet({type:'turn-ended'})
      } catch { fail('无法提交麦克风输入，请重试。') }
    } else fail('语音操作顺序不正确，请重新开始。')
  })
}
