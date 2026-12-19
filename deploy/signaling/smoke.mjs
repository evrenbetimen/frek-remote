#!/usr/bin/env node
/**
 * Frek Remote signaling smoke test.
 *
 * Proves that a deployed server is reachable *from where you run this*, over
 * the same wss:// edge a real client uses. It does not touch loopback.
 *
 *   1. GET /healthz over HTTPS           -> the edge and the process answer
 *   2. two WebSocket upgrades over wss   -> the upgrade path works through TLS
 *   3. Ed25519 challenge/response        -> device authentication works
 *   4. relay allocation between them     -> the server pairs two devices
 *   5. both legs of the advertised relay -> REMOTI_RELAY_URL is the public URL
 *   6. one opaque binary frame each way  -> the relay forwards bytes verbatim
 *
 * Usage (Node 22+, no dependencies):
 *   node deploy/signaling/smoke.mjs wss://signal.example.com/ws
 *   node deploy/signaling/smoke.mjs signal.example.com --timeout 20
 *   node deploy/signaling/smoke.mjs ws://127.0.0.1:8080/ws --insecure
 *
 * Exit code 0 only when every step passes.
 */
import { createHash, generateKeyPairSync, randomBytes, sign } from 'node:crypto';

const AUTH_CONTEXT = Buffer.from('remoti/signal-auth/v1', 'utf8');
const DEVICE_ID_DIGITS = 9;

const args = process.argv.slice(2);
if (args.includes('--help') || args.includes('-h') || args.length === 0) {
  console.log('usage: smoke.mjs <wss-url> [--timeout <seconds>] [--insecure]');
  process.exit(args.length === 0 ? 2 : 0);
}

let target = null;
let timeoutMs = 10_000;
let allowInsecure = false;
for (let i = 0; i < args.length; i++) {
  const arg = args[i];
  if (arg === '--timeout') {
    timeoutMs = Number(args[++i]) * 1000;
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) fail('--timeout needs a positive number of seconds');
  } else if (arg === '--insecure') {
    allowInsecure = true;
  } else if (arg.startsWith('-')) {
    fail(`unknown flag ${arg}`);
  } else {
    target = arg;
  }
}
if (!target) fail('missing server URL, e.g. wss://signal.example.com/ws');

let url;
try {
  let raw = target.trim();
  if (!/^[a-z]+:\/\//i.test(raw)) raw = `wss://${raw}`;
  url = new URL(raw);
} catch {
  fail(`${target} is not a URL`);
}
if (url.protocol === 'https:') url.protocol = 'wss:';
if (url.protocol === 'http:') url.protocol = 'ws:';
if (url.protocol !== 'wss:' && url.protocol !== 'ws:') fail(`${target}: expected a ws:// or wss:// URL`);
if (url.protocol === 'ws:' && !allowInsecure) {
  fail('this never leaves the machine in plaintext; pass --insecure only for a loopback test');
}
if (url.pathname === '/' || url.pathname === '') url.pathname = '/ws';

const httpBase = new URL(url.toString());
httpBase.protocol = url.protocol === 'wss:' ? 'https:' : 'http:';
httpBase.pathname = '/';

const results = [];
function fail(message) {
  console.error(`FAIL  ${message}`);
  process.exit(1);
}

async function step(label, run) {
  const started = performance.now();
  try {
    const value = await run();
    const ms = Math.round(performance.now() - started);
    results.push({ ok: true, label });
    console.log(`  PASS  ${label}${typeof value === 'string' ? ` — ${value}` : ''} (${ms} ms)`);
    return value;
  } catch (error) {
    results.push({ ok: false, label });
    console.error(`  FAIL  ${label}`);
    throw error;
  }
}

/** Rounds a shared timeout into a readable error instead of a hung shell. */
function withTimeout(promise, ms, what) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`timed out after ${ms} ms waiting for ${what}`)), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function openSocket(address, what) {
  return withTimeout(
    new Promise((resolve, reject) => {
      const socket = new WebSocket(address);
      socket.binaryType = 'arraybuffer';
      socket.addEventListener('open', () => resolve(socket), { once: true });
      socket.addEventListener('error', (event) => {
        // Node leaves this empty on some DNS/TLS failures, so never print ":".
        const reason = event?.error?.message || event?.message || 'refused, unresolvable or certificate rejected';
        reject(new Error(`${what} (${address}): ${reason}`));
      }, { once: true });
    }),
    timeoutMs,
    `the WebSocket to ${address}`,
  );
}

/**
 * Text frames arrive as JSON messages, binary frames as `{ type: "binary" }`.
 * Waiters are matched in arrival order so interleaved messages (the second
 * peer's relay allocation, say) never steal someone else's frame.
 */
function mailbox(socket) {
  const queue = [];
  const waiters = [];
  let closed = null;
  const settle = (message) => {
    const index = waiters.findIndex((w) => w.match(message));
    if (index >= 0) {
      const [waiter] = waiters.splice(index, 1);
      waiter.resolve(message);
    } else {
      queue.push(message);
    }
  };
  socket.addEventListener('message', (event) => {
    if (typeof event.data === 'string') {
      let message;
      try {
        message = JSON.parse(event.data);
      } catch {
        message = { type: 'unparseable', raw: event.data };
      }
      settle(message);
    } else {
      settle({ type: 'binary', data: Buffer.from(event.data) });
    }
  });
  socket.addEventListener('close', () => {
    closed = closed ?? 'the server closed the connection';
    for (const waiter of waiters.splice(0)) waiter.reject(new Error(`${waiter.what}: ${closed}`));
  });

  return {
    take(match, what) {
      const index = queue.findIndex(match);
      if (index >= 0) return Promise.resolve(queue.splice(index, 1)[0]);
      if (closed) return Promise.reject(new Error(`${what}: ${closed}`));
      return withTimeout(
        new Promise((resolve, reject) => waiters.push({ match, resolve, reject, what })),
        timeoutMs,
        what,
      );
    },
    pending() {
      return queue;
    },
  };
}

/** A server error frame is never something this test should ignore. */
function checkError(message) {
  if (message.type === 'error') throw new Error(`server error: ${message.code}: ${message.message}`);
  if (message.type === 'peerUnavailable') throw new Error(`server says peer ${message.peer} is unavailable`);
  return message;
}

function deviceIdFrom(spki) {
  const raw = spki.subarray(spki.length - 32);
  const digest = createHash('sha256').update(raw).digest();
  const value = digest.readBigUInt64BE(0) % BigInt(10 ** DEVICE_ID_DIGITS);
  const minimum = BigInt(10 ** (DEVICE_ID_DIGITS - 1));
  return (value < minimum ? value + minimum : value).toString();
}

/** Authenticates one device and returns its socket, device id and mailbox. */
async function authenticate(label) {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const spki = publicKey.export({ type: 'spki', format: 'der' });
  const expectedId = deviceIdFrom(spki);

  const socket = await openSocket(url.toString(), `${label} WebSocket`);
  const box = mailbox(socket);
  socket.send(JSON.stringify({
    type: 'hello',
    publicKey: spki.subarray(spki.length - 32).toString('base64'),
    agentVersion: 'frek-signaling-smoke/1',
  }));

  const challenge = checkError(await box.take((m) => m.type === 'challenge', `${label} challenge`));
  const nonce = Buffer.from(challenge.nonce, 'base64');
  if (nonce.length !== 32) throw new Error(`${label}: challenge nonce is ${nonce.length} bytes, expected 32`);
  socket.send(JSON.stringify({
    type: 'prove',
    signature: sign(null, Buffer.concat([AUTH_CONTEXT, nonce]), privateKey).toString('base64'),
  }));

  const welcome = checkError(await box.take((m) => m.type === 'welcome', `${label} welcome`));
  if (welcome.deviceId !== expectedId) {
    throw new Error(`${label}: server assigned ${welcome.deviceId}, the client derived ${expectedId}`);
  }
  return { label, socket, box, deviceId: welcome.deviceId, welcome };
}

async function roundTrip(client) {
  // Small enough for a JS number to be exact, so the echo can be compared.
  const nonce = Math.floor(Math.random() * 2 ** 31);
  const started = performance.now();
  client.socket.send(JSON.stringify({ type: 'ping', nonce }));
  const pong = checkError(await client.box.take((m) => m.type === 'pong', `${client.label} pong`));
  if (pong.nonce !== nonce) throw new Error(`${client.label}: pong carried nonce ${pong.nonce}, expected ${nonce}`);
  return Math.round(performance.now() - started);
}

async function relayBytes(fromSocket, partnerBox, partnerName) {
  const payload = randomBytes(96);
  fromSocket.send(payload);
  const frame = await partnerBox.take(
    (m) => m.type === 'binary' && m.data.length === payload.length,
    `a 96-byte frame on ${partnerName}'s relay leg`,
  );
  if (!frame.data.equals(payload)) throw new Error(`the relay altered the bytes sent to ${partnerName}`);
  return '96 bytes each way';
}

async function main() {
  const tls = url.protocol === 'wss:';
  console.log(`frek signaling smoke test\n  target   ${url.toString()}\n  tls      ${tls ? 'wss, certificate verified by node' : 'none (insecure loopback)'}\n`);

  await step(`GET ${httpBase.origin}/healthz`, async () => {
    let response;
    try {
      response = await withTimeout(fetch(new URL('/healthz', httpBase), { signal: AbortSignal.timeout(timeoutMs) }), timeoutMs, '/healthz');
    } catch (error) {
      throw new Error(`cannot reach ${httpBase.origin}: ${error.cause?.code ?? error.message}`);
    }
    const body = (await response.text()).trim();
    if (!response.ok) throw new Error(`answered ${response.status}`);
    if (body !== 'ok') throw new Error(`answered ${response.status} with ${JSON.stringify(body)}`);
    return '200 ok';
  });

  const a = await step('first device authenticates over the edge', () => authenticate('device A'));
  const b = await step('second device authenticates over the edge', () => authenticate('device B'));
  console.log(`        A ${a.deviceId}   B ${b.deviceId}   stun ${JSON.stringify(a.welcome.stun)}`);

  const rtt = await step('signaling round trip', async () => Math.max(await roundTrip(a), await roundTrip(b)));
  console.log(`        pong in ${rtt} ms`);

  const sessionId = randomBytes(16).toString('hex');
  a.socket.send(JSON.stringify({ type: 'allocateRelay', sessionId, peer: b.deviceId }));
  const allocation = await step('relay allocation reaches both devices', async () => {
    const forA = checkError(await a.box.take((m) => m.type === 'relayAllocated' && m.sessionId === sessionId, 'A relayAllocated'));
    const forB = checkError(await b.box.take((m) => m.type === 'relayAllocated' && m.sessionId === sessionId, 'B relayAllocated'));
    if (forA.url !== forB.url) throw new Error(`peers were given different relay URLs: ${forA.url} vs ${forB.url}`);
    for (const [name, value] of [['A', forA.token], ['B', forB.token]]) {
      if (!/^[0-9a-f]{32}$/.test(value)) throw new Error(`peer ${name} got a malformed relay token`);
    }
    if (forA.token === forB.token) throw new Error('both peers got the same relay token');
    return { url: forA.url, tokenA: forA.token, tokenB: forB.token };
  });

  let relay;
  try {
    relay = new URL(allocation.url);
  } catch {
    throw new Error(`REMOTI_RELAY_URL is not a URL: ${allocation.url}`);
  }
  await step('advertised relay URL uses the edge protocol', async () => {
    if (tls && relay.protocol !== 'wss:') {
      throw new Error(`REMOTI_RELAY_URL is ${relay.protocol}, but this edge is TLS: set wss://${url.host}/relay`);
    }
    if (!tls && relay.protocol !== 'ws:') {
      throw new Error(`REMOTI_RELAY_URL is ${relay.protocol}, but this edge is plaintext: set ws://${url.host}/relay`);
    }
    return allocation.url;
  });
  if (relay.host !== url.host) {
    // Legitimate (an IP address while the public name is a DNS record), so the
    // relay legs below decide; this only explains a failure if they fail.
    console.log(`  WARN  REMOTI_RELAY_URL advertises ${relay.host} while you reached ${url.host}`);
  }

  const legUrl = (token) => {
    const leg = new URL(relay);
    leg.searchParams.set('token', token);
    return leg.toString();
  };

  const legs = await step('both relay legs complete a WebSocket upgrade', async () => {
    try {
      const [legA, legB] = await Promise.all([
        openSocket(legUrl(allocation.tokenA), 'relay leg A'),
        openSocket(legUrl(allocation.tokenB), 'relay leg B'),
      ]);
      return { legA, legB };
    } catch (error) {
      const hint = relay.host === url.host
        ? ''
        : ` — the server advertises ${relay.host}; set REMOTI_RELAY_URL to the URL that reaches this edge from the internet (wss://${url.host}/relay)`;
      throw new Error(`${error.message}${hint}`);
    }
  });
  const boxA = mailbox(legs.legA);
  const boxB = mailbox(legs.legB);

  await step('relay forwards an opaque frame from A to B', () => relayBytes(legs.legA, boxB, 'B'));
  await step('relay forwards an opaque frame from B to A', () => relayBytes(legs.legB, boxA, 'A'));

  for (const socket of [legs.legA, legs.legB, a.socket, b.socket]) socket.close();
  console.log(`\nPASS  ${results.length}/${results.length} steps: ${url.host} is reachable and relays traffic.`);
  process.exit(0);
}

main().catch((error) => {
  const passed = results.filter((result) => result.ok).length;
  console.error(`\nFAIL  ${error.message}`);
  console.error(`      ${passed}/${results.length} steps passed; see docs/signaling-deploy.md "Verify a client connects".`);
  process.exit(1);
});
