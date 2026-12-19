const test = require('brittle')
const b4a = require('b4a')
const { load, hex } = require('./helpers/vectors.js')
const { encode, decode, createServer } = require('../lib/ipc.js')

const { vectors } = load('ipc.json')

// brittle ends the whole run when a test body throws. Until the IMPL task lands, the code throws
// 'not implemented', so each body runs under catchThrows, which fails only its own test. Async
// bodies are awaited so that a rejected promise also fails only its own test.
function catchThrows(fn) {
  return async (t) => {
    try {
      await fn(t)
    } catch (err) {
      t.fail(err.message)
    }
  }
}

// A vector name is the message name and an example number, such as 'connect 1' or 'handoff.send 2'.
function messageName(vector) {
  return vector.name.replace(/ \d+$/, '')
}

function vectorNamed(name) {
  const found = vectors.find((v) => v.name === name)
  if (!found) throw new Error(`no vector named ${name} in spec/vectors/ipc.json`)
  return found
}

// The vector JSON writes a fixed32 (the application key) as 64 hex digits. The engine body carries
// the 32 raw bytes, so the test converts each appKey before comparing.
function fromJson(value) {
  if (Array.isArray(value)) return value.map(fromJson)
  if (value === null || typeof value !== 'object') return value
  const out = {}
  for (const [key, field] of Object.entries(value)) {
    out[key] = key === 'appKey' ? hex(field) : fromJson(field)
  }
  return out
}

// Same shape as HbError in lib/keys.js, which does not export it: a code and a reason.
class HbError extends Error {
  constructor(code, reason) {
    super(`${code}: ${reason}`)
    this.name = 'HbError'
    this.code = code
    this.reason = reason
  }
}

// The body of the one reply to request id among the frames sent so far.
function replyTo(sent, id) {
  const replies = sent.map((frame) => decode(frame)).filter((msg) => msg.name === 'reply' && msg.id === id)
  if (replies.length !== 1) throw new Error(`expected one reply to id ${id}, got ${replies.length}`)
  return replies[0].body
}

test('encode gives the vector frame for every entry in ipc.json', catchThrows((t) => {
  for (const v of vectors) {
    const frame = encode({ name: messageName(v), id: v.id, body: fromJson(v.value) })
    t.is(b4a.toString(frame, 'hex'), v.hex, `${v.name} encodes to its frame`)
  }
}))

test('decode gives the vector message for every entry in ipc.json', catchThrows((t) => {
  for (const v of vectors) {
    const msg = decode(hex(v.hex))
    t.is(msg.name, messageName(v), `${v.name} has its message name`)
    t.is(msg.id, v.id, `${v.name} keeps its id`)
    t.alike(msg.body, fromJson(v.value), `${v.name} body decodes to the vector value`)
  }
}))

test('a connect request calls handlers.connect and replies ok with the same id', catchThrows(async (t) => {
  const request = vectorNamed('connect 1')
  const sent = []
  let received
  const server = createServer({
    send: (frame) => sent.push(frame),
    handlers: {
      connect: async (body) => {
        received = body
        return {
          route: 'direct',
          services: [
            { name: 'web', kind: 2, portHint: 8080, origins: ['http://web.example:8080'] },
            { name: 'ssh', kind: 3, portHint: 22, origins: [] },
          ],
          ports: [{ service: 'web', port: 8080 }, { service: 'ssh', port: 22 }],
        }
      },
    },
  })
  await server.receive(hex(request.hex))
  t.alike(received, fromJson(request.value), 'handlers.connect gets the connect body')
  t.alike(replyTo(sent, request.id), {
    ok: true,
    code: '',
    detail: '',
    route: 'direct',
    services: [
      { name: 'web', kind: 2, portHint: 8080, origins: ['http://web.example:8080'] },
      { name: 'ssh', kind: 3, portHint: 22, origins: [] },
    ],
    ports: [{ service: 'web', port: 8080 }, { service: 'ssh', port: 22 }],
  }, 'the reply is ok, has the same id, and carries route, services (with port hints and origins) and ports')
}))

test('a handler that throws HB-LOOKUP-TIMEOUT replies ok false with that code', catchThrows(async (t) => {
  const request = vectorNamed('connect 1')
  const sent = []
  const server = createServer({
    send: (frame) => sent.push(frame),
    handlers: {
      connect: async () => {
        throw new HbError('HB-LOOKUP-TIMEOUT', 'no answer within 60 s')
      },
    },
  })
  await server.receive(hex(request.hex))
  const reply = replyTo(sent, request.id)
  t.is(reply.ok, false, 'ok is false')
  t.is(reply.code, 'HB-LOOKUP-TIMEOUT', 'the code is the one the handler threw')
  t.is(typeof reply.detail, 'string', 'detail is text')
}))

test('a truncated frame sends an HB-IPC-DESYNC error event and does not throw', catchThrows(async (t) => {
  const frame = hex(vectorNamed('connect 1').hex)
  const truncated = frame.subarray(0, frame.length - 3)
  const sent = []
  const server = createServer({ send: (f) => sent.push(f), handlers: {} })
  let thrown = null
  try {
    await server.receive(truncated)
  } catch (err) {
    thrown = err
  }
  t.is(thrown, null, 'receive does not throw')
  const errors = sent.map((f) => decode(f)).filter((msg) => msg.name === 'error')
  t.is(errors.length, 1, 'one error event is sent')
  t.is(errors[0].id, 0, 'the error is an event with id 0')
  t.is(errors[0].body.code, 'HB-IPC-DESYNC', 'the code is HB-IPC-DESYNC')
}))

test('an unknown type number sends an HB-IPC-DESYNC error event', catchThrows(async (t) => {
  const sent = []
  const server = createServer({ send: (f) => sent.push(f), handlers: {} })
  await server.receive(b4a.from([50, 1]))
  const errors = sent.map((f) => decode(f)).filter((msg) => msg.name === 'error')
  t.is(errors.length, 1, 'one error event is sent')
  t.is(errors[0].body.code, 'HB-IPC-DESYNC', 'the code is HB-IPC-DESYNC')
}))

test('a service kind the engine does not know is encoded as 0 (unknown)', catchThrows((t) => {
  const frame = encode({
    name: 'services',
    id: 0,
    body: { host: 'living-room', list: [{ name: 'web', kind: 9, portHint: 8080, origins: [] }], ports: [] }
  })
  t.alike(
    decode(frame).body.list,
    [{ name: 'web', kind: 0, portHint: 8080, origins: [] }],
    'kind 9 is sent as 0, and the rest of the entry is sent as given'
  )
}))

test('a port hint outside 0 to 65535 is encoded as 0, and in range it is sent as given', catchThrows((t) => {
  for (const [hint, want] of [[70000, 0], [65535, 65535], [0, 0]]) {
    const frame = encode({
      name: 'services',
      id: 0,
      body: { host: 'living-room', list: [{ name: 'web', kind: 2, portHint: hint, origins: [] }], ports: [] }
    })
    t.is(decode(frame).body.list[0].portHint, want, `port hint ${hint} is sent as ${want}`)
  }
}))

test('the origins of a service entry come back as a list of strings, in the order given', catchThrows((t) => {
  const origins = ['https://photos.example', 'https://photos-alt.example']
  const frame = encode({
    name: 'services',
    id: 0,
    body: { host: 'living-room', list: [{ name: 'web', kind: 1, portHint: 443, origins }], ports: [] }
  })
  t.alike(decode(frame).body.list[0].origins, origins, 'both origins decode, in order')
}))

test('at most 16 origins of a service are sent: the first 16, in order', catchThrows((t) => {
  const origins = Array.from({ length: 20 }, (_, i) => `https://o${i + 1}.example`)
  const frame = encode({
    name: 'services',
    id: 0,
    body: { host: 'living-room', list: [{ name: 'web', kind: 1, portHint: 443, origins }], ports: [] }
  })
  t.alike(decode(frame).body.list[0].origins, origins.slice(0, 16), 'the first 16 origins decode, in order')
}))

test('an origin of 300 bytes is sent; one of 301 bytes is dropped whole, and the origins around it are kept', catchThrows((t) => {
  const at300 = `https://${'a'.repeat(292)}`
  const at301 = `https://${'b'.repeat(293)}`
  t.is(b4a.byteLength(at300), 300, 'the first origin is 300 bytes')
  t.is(b4a.byteLength(at301), 301, 'the second origin is 301 bytes')
  const frame = encode({
    name: 'services',
    id: 0,
    body: {
      host: 'living-room',
      list: [{ name: 'web', kind: 1, portHint: 443, origins: [at300, at301, 'https://after.example'] }],
      ports: []
    }
  })
  t.alike(
    decode(frame).body.list[0].origins,
    [at300, 'https://after.example'],
    'the 300-byte origin is kept, the 301-byte one is left out, and the origin after it is kept'
  )
}))

test('the origin cap counts UTF-8 bytes, not characters: 151 two-byte characters (302 bytes) are dropped', catchThrows((t) => {
  const twoByte = 'é'.repeat(151)
  t.is(b4a.byteLength(twoByte), 302, 'the origin is 302 bytes')
  const frame = encode({
    name: 'services',
    id: 0,
    body: {
      host: 'living-room',
      list: [{ name: 'web', kind: 1, portHint: 443, origins: ['https://before.example', twoByte, 'https://after.example'] }],
      ports: []
    }
  })
  t.alike(
    decode(frame).body.list[0].origins,
    ['https://before.example', 'https://after.example'],
    'the 302-byte origin is dropped and the origins around it are kept'
  )
}))

test('a service with no origins decodes to an empty list', catchThrows((t) => {
  const frame = encode({
    name: 'services',
    id: 0,
    body: { host: 'living-room', list: [{ name: 'ssh', kind: 3, portHint: 22, origins: [] }], ports: [] }
  })
  t.alike(decode(frame).body.list[0].origins, [], 'the origins are []')
}))

test('emit sends an event with id 0 that decodes back to the event', catchThrows(async (t) => {
  const event = vectorNamed('route 1')
  const sent = []
  const server = createServer({ send: (frame) => sent.push(frame), handlers: {} })
  await server.emit('route', fromJson(event.value))
  t.is(sent.length, 1, 'one frame is sent')
  const msg = decode(sent[0])
  t.is(msg.name, 'route', 'the name is route')
  t.is(msg.id, 0, 'events have id 0')
  t.alike(msg.body, fromJson(event.value), 'the body decodes back to the event')
}))

test('the lan event and connect\'s lan block carry discoveryPort after port, 0 meaning unknown', catchThrows((t) => {
  t.is(vectorNamed('lan 1').value.discoveryPort, 27420, 'lan 1 carries the host discovery port')
  t.is(vectorNamed('lan 2').value.discoveryPort, 0, 'lan 2 has none, so 0 means unknown')
  t.is(vectorNamed('connect 1').value.lan.discoveryPort, 27420, 'connect 1 carries the discovery port in its lan block')
  t.is(vectorNamed('connect 2').value.lan.discoveryPort, 0, 'connect 2 has none')
}))

test('a lan event decodes with its discovery port, and a frame cut before its last byte does not decode', catchThrows((t) => {
  const frame = hex(vectorNamed('lan 1').hex)
  t.is(decode(frame).body.discoveryPort, 27420, 'the discovery port comes back as given')
  let thrown = null
  try {
    decode(frame.subarray(0, frame.length - 1))
  } catch (err) {
    thrown = err
  }
  t.ok(thrown, 'a frame without the last byte of the discovery port is not a whole frame')
}))
