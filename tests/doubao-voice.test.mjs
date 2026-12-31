import assert from 'node:assert/strict'
import { once } from 'node:events'
import { DatabaseSync } from 'node:sqlite'
import test from 'node:test'
import { WebSocket, WebSocketServer } from 'ws'
import { createClassroomServer } from '../server.mjs'

// doubao-voice.test.mjs exercises the native session and relay against a local
// provider using real WebSockets. The provider fixtures check the JSON event
// format independently of the relay serializer, so tests can run without a paid
// account, microphone, or outbound network request.

// classroom starts the real upgrade handler with an in-memory family database.
// The test runner closes the listener and database after each case; the mock
// provider's connector is optional for cases rejected before provider access.
async function classroom(t, env = {}, connect) {
  const db = new DatabaseSync(':memory:')
  const server = createClassroomServer(db, env, {connect})
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => { server.close(); db.close() })
  return `http://127.0.0.1:${server.address().port}`
}

// register creates a separate grade-four family and returns its native session token.
async function register(base) {
  const response = await fetch(`${base}/api/auth`, {
    method:'POST', headers:{'Content-Type':'application/json','X-Classroom-Client':'native'},
    body:JSON.stringify({mode:'register', name:'语音家庭', password:'password-test', guardian:true, grade:4})
  })
  assert.equal(response.status, 200)
  return response.json()
}

// connectTablet upgrades the named native route using the requested credential headers.
function connectTablet(base, headers) {
  return new WebSocket(base.replace('http:', 'ws:') + '/api/doubao/realtime', {headers})
}

// waitForType consumes provider status frames until one matching tablet event arrives.
function waitForType(socket, expected) {
  return new Promise(resolve => {
    const receive = (data, binary) => {
      if (binary) return
      let event
      try { event = JSON.parse(data) } catch { return }
      if (event.type === expected) {
        socket.off('message', receive)
        resolve(event)
      }
    }
    socket.on('message', receive)
  })
}

// Check the exact session payload selected for a fourth-grade board exercise.
// It keeps search and music disabled and pairs PCM sample rates with the Android device bridge.
test('SeedRealtime session uses the current JSON model and classroom audio formats', async () => {
  const {sessionContext} = await import('../doubao-voice.mjs')
  const request = sessionContext({kind:0,b:8,h:4}, 4, 'lesson-session')
  assert.equal(request.type, 'session.create')
  assert.equal(request.session.id, 'lesson-session')
  assert.equal(request.session.model, '1.3.0.0')
  assert.match(request.session.instructions, /小学4年级.*8.*4/)
  assert.deepEqual(request.session.audio.input.format, {type:'pcm',rate:16000})
  assert.deepEqual(request.session.audio.output.format, {type:'pcm_s16le',rate:24000})
  assert.equal(request.extension.dialog.extra.enable_music, false)
  assert.equal(request.extension.dialog.extra.enable_volc_websearch, false)
})

// Exercise the real network path from authenticated tablet to mock provider.
// Manual and automatic replies must share the same session and preserve PCM.
// The automatic reply drops late input, then cancellation permits another turn.
test('tablet streams manual and automatic SeedRealtime turns and closes upstream', {timeout:10_000}, async t => {
  const mock = new WebSocketServer({host:'127.0.0.1', port:0})
  await once(mock, 'listening')
  t.after(() => { for (const socket of mock.clients) socket.terminate(); mock.close() })
  const events = []
  const mic = Buffer.alloc(640, 7)
  const speaker = Buffer.from([9,0,13,0])
  let upstreamRequest
  let context
  let audioFrames = 0
  const providerEnded = new Promise(resolve => {
    mock.on('connection', socket => {
      socket.on('message', data => {
        const event = JSON.parse(data.toString())
        events.push(event.type)
        if (event.type === 'session.create') {
          context = event
          socket.send(JSON.stringify({type:'session.created',session:{id:event.session.id}}))
        }
        if (event.type === 'input_audio_buffer.append') {
          assert.deepEqual(Buffer.from(event.audio,'base64'), mic)
          if (++audioFrames === 2) {
            // Model a natural end of speech while the tablet's microphone is still active and has not sent end.
            socket.send(JSON.stringify({type:'response.created'}))
            socket.send(JSON.stringify({type:'response.output_audio.delta',delta:speaker.toString('base64')}))
            socket.send(JSON.stringify({type:'response.canceled'}))
          }
        }
        if (event.type === 'input_audio_buffer.commit') {
          socket.send(JSON.stringify({type:'response.created'}))
          socket.send(JSON.stringify({type:'response.output_audio.delta',delta:speaker.toString('base64')}))
          socket.send(JSON.stringify({type:'response.done'}))
        }
        if (event.type === 'session.close') {
          socket.send(JSON.stringify({type:'session.closed'}))
          resolve()
        }
      })
    })
  })
  const base = await classroom(t, {DOUBAO_VOICE_API_KEY:'test-server-only-api-key'}, (url, options) => {
    upstreamRequest = {url, ...options.headers}
    return new WebSocket(`ws://127.0.0.1:${mock.address().port}`, options)
  })
  const {token, services} = await register(base)
  assert.equal(services.doubaoVoice, true)
  assert.equal(JSON.stringify(services).includes('test-server-only-api-key'), false)
  const tablet = connectTablet(base, {Authorization:`Bearer ${token}`})
  t.after(() => tablet.terminate())
  const seen = []
  tablet.on('message', (data, binary) => {
    if (binary) seen.push(data)
  })
  await once(tablet, 'open')
  const ready = waitForType(tablet, 'ready')
  tablet.send(JSON.stringify({type:'open', problem:{kind:0, b:8, h:4}}))
  assert.deepEqual(await ready, {type:'ready'})
  assert.equal(upstreamRequest.url, 'wss://openspeech.bytedance.com/api/v3/realtime')
  assert.equal(upstreamRequest['X-Api-Key'], 'test-server-only-api-key')
  assert.equal(context.session.model, '1.3.0.0')
  assert.equal(context.extension.dialog.extra.enable_music, false)
  assert.match(context.session.instructions, /小学4年级.*8.*4/)
  assert.deepEqual(context.session.audio.output.format, {type:'pcm_s16le',rate:24000})
  const first = waitForType(tablet, 'turn-ended')
  tablet.send('{"type":"begin"}')
  tablet.send(mic)
  tablet.send('{"type":"end"}')
  assert.deepEqual(await first, {type:'turn-ended'})

  const automatic = waitForType(tablet, 'response-started')
  const canceled = waitForType(tablet, 'response-canceled')
  tablet.send('{"type":"begin"}')
  tablet.send(mic)
  await automatic
  tablet.send(Buffer.alloc(640, 42))
  await canceled
  tablet.send('{"type":"end"}')

  const empty = waitForType(tablet, 'turn-ended')
  tablet.send('{"type":"begin"}')
  tablet.send('{"type":"end"}')
  await empty
  const last = waitForType(tablet, 'turn-ended')
  tablet.send('{"type":"begin"}')
  tablet.send(mic)
  tablet.send('{"type":"end"}')
  await last
  assert.deepEqual(seen, [speaker, speaker, speaker])
  tablet.close()
  await providerEnded
  assert.deepEqual(events, [
    'session.create','input_audio_mute.commit','input_audio_unmute.commit','input_audio_buffer.append',
    'input_audio_buffer.commit','input_audio_mute.commit',
    'input_audio_unmute.commit','input_audio_buffer.append','input_audio_mute.commit',
    'input_audio_unmute.commit','input_audio_mute.commit',
    'input_audio_unmute.commit','input_audio_buffer.append',
    'input_audio_buffer.commit','input_audio_mute.commit','session.close'
  ])
})

// Verify that an unauthenticated or browser-origin upgrade cannot open a paid
// connection. A legitimate account also needs the server's SeedRealtime key.
test('voice upgrade requires native authorization and backend credentials', {timeout:10_000}, async t => {
  const base = await classroom(t, {ADMIN_TOKEN:'administrator-passphrase-long-enough'})
  const {token, services} = await register(base)
  assert.equal(services.doubaoVoice, false)
  for (const [headers, expected] of [
    [{Cookie:`whale=${token}`}, 401],
    [{Authorization:`Bearer ${token}`, Origin:'https://example.test'}, 401],
    [{Authorization:`Bearer ${token}`}, 503],
  ]) {
    const socket = connectTablet(base, headers)
    const closed = new Promise(resolve => socket.once('close', resolve))
    const [error] = await new Promise(resolve => socket.once('error', (...args) => resolve(args)))
    assert.match(error.message, new RegExp(String(expected)))
    await closed
  }
  const access = await fetch(`${base}/api/admin`, {
    method:'POST', headers:{'Content-Type':'application/json'},
    body:JSON.stringify({token:'administrator-passphrase-long-enough',doubao:{apiKey:'replacement-api-key'}})
  })
  assert.equal(access.status, 200)
  const status = await access.json()
  assert.equal(status.doubaoVoice, true)
  assert.equal(JSON.stringify(status).includes('replacement-api-key'), false)
})
