import { createLibp2p } from 'libp2p'
import { tcp } from '@libp2p/tcp'
import { webSockets } from '@libp2p/websockets'
import { noise } from '@chainsafe/libp2p-noise'
import { asCrypto, defaultCrypto } from '@chainsafe/libp2p-noise/crypto'
import { yamux } from '@chainsafe/libp2p-yamux'
import { identify } from '@libp2p/identify'
import { circuitRelayServer } from '@libp2p/circuit-relay-v2'
import { autoNAT } from '@libp2p/autonat'
import { ping } from '@libp2p/ping'
import { generateKeyPair, privateKeyFromProtobuf, privateKeyToProtobuf } from '@libp2p/crypto/keys'
import { existsSync, readFileSync, writeFileSync, renameSync } from 'node:fs'
import os from 'node:os'
const TCP_PORT = parseInt(process.env.RELAY_TCP_PORT || '30333', 10)
const WS_PORT = parseInt(process.env.RELAY_WS_PORT || '0', 10)
const RELAY_KEY_FILE = process.env.RELAY_KEY_FILE || './relay-key.protobuf'
const ANNOUNCE_PORT_OVERRIDE = parseInt(process.env.RELAY_ANNOUNCE_PORT || '0', 10)
function deriveInterfaceIp(): string {
  const nets = os.networkInterfaces()
  for (const rows of Object.values(nets)) { for (const row of rows ?? []) { if (row.family === 'IPv4' && !row.internal) return row.address } }
  return '' }
let PUBLIC_IP = process.env.PUBLIC_IP || process.env.FED_PUBLIC_IP || ''
const PUBLIC_IP_EXPLICIT = PUBLIC_IP !== ''
if (!PUBLIC_IP) {
  PUBLIC_IP = deriveInterfaceIp()
  if (PUBLIC_IP) {
    console.warn(`[relay] PUBLIC_IP unset — derived ${PUBLIC_IP} from the first non-internal interface. Correct for a bridge/LAN hub; an INTERNET-facing relay must still set PUBLIC_IP=<vm public ipv4>.`)
  } else {
    console.error('ERROR: PUBLIC_IP unset and no non-internal IPv4 interface to derive it from — set PUBLIC_IP=<announce address>')
    process.exit(1) } }
let privateKey
if (existsSync(RELAY_KEY_FILE)) {
  privateKey = privateKeyFromProtobuf(readFileSync(RELAY_KEY_FILE))
} else {
  privateKey = await generateKeyPair('Ed25519')
  writeFileSync(RELAY_KEY_FILE, privateKeyToProtobuf(privateKey))
  console.log('[relay] minted + persisted new identity ->', RELAY_KEY_FILE) }
let ANNOUNCE_PORT = TCP_PORT
if (ANNOUNCE_PORT_OVERRIDE > 0) {
  if (PUBLIC_IP_EXPLICIT) {
    ANNOUNCE_PORT = ANNOUNCE_PORT_OVERRIDE
    console.log(`[relay] listening on ${TCP_PORT}, announcing the published port ${PUBLIC_IP}:${ANNOUNCE_PORT}`)
  } else {
    console.warn(`[relay] RELAY_ANNOUNCE_PORT=${ANNOUNCE_PORT_OVERRIDE} ignored: PUBLIC_IP was derived from an interface, whose address is reached on the listen port ${TCP_PORT}. Set PUBLIC_IP to the address spokes reach for the published port to be announced.`)
  } }
const listen = [`/ip4/0.0.0.0/tcp/${TCP_PORT}`]
const announce = [`/ip4/${PUBLIC_IP}/tcp/${ANNOUNCE_PORT}`]
if (WS_PORT > 0) { listen.push(`/ip4/0.0.0.0/tcp/${WS_PORT}/ws`); announce.push(`/ip4/${PUBLIC_IP}/tcp/${WS_PORT}/ws`) }
const node = await createLibp2p({
  privateKey, addresses: { listen, announce }, transports: [tcp(), webSockets()],
  connectionEncrypters: [noise({ crypto: { ...defaultCrypto, chaCha20Poly1305Encrypt: asCrypto.chaCha20Poly1305Encrypt, chaCha20Poly1305Decrypt: asCrypto.chaCha20Poly1305Decrypt } })],
  streamMuxers: [yamux()], services: {
    identify: identify(), autonat: autoNAT(), ping: ping({
      timeout: parseInt(process.env.RELAY_PING_TIMEOUT_MS || '10000', 10), maxOutboundStreams: parseInt(process.env.RELAY_MAX_RESERVATIONS || '128', 10),
    }), relay: circuitRelayServer({
      reservations: {
        applyDefaultLimit: false, defaultDataLimit: BigInt(10 << 20),
        defaultDurationLimit: parseInt(process.env.RELAY_DURATION_LIMIT_MS || '600000', 10), maxReservations: parseInt(process.env.RELAY_MAX_RESERVATIONS || '128', 10),
        reservationTtl: parseInt(process.env.RELAY_RESERVATION_TTL_MS || '3600000', 10), }, }), }, })
await node.start()
const KEEPALIVE_MS = parseInt(process.env.RELAY_KEEPALIVE_MS || '20000', 10)
const PING_TIMEOUT_MS = parseInt(process.env.RELAY_PING_TIMEOUT_MS || '10000', 10)
const CLOSE_AFTER_FAILS = parseInt(process.env.RELAY_KEEPALIVE_CLOSE_AFTER || '2', 10)
const pongedEver = new Set<string>()
const consecFails = new Map<string, number>()
setInterval(() => {
  for (const peerId of node.services.relay.reservations.keys()) {
    const pid = peerId.toString()
    const direct = node.getConnections(peerId).filter((c) => c.limits == null && c.status === 'open')
    if (direct.length === 0) { consecFails.delete(pid); continue }
    void node.services.ping.ping(peerId, { signal: AbortSignal.timeout(PING_TIMEOUT_MS) }).then(() => {
        if (!pongedEver.has(pid)) { pongedEver.add(pid); console.log(`[relay] reserved peer …${pid.slice(-8)} answers pings — liveness tracking active`) }
        consecFails.set(pid, 0) }).catch((err) => {
        const n = (consecFails.get(pid) ?? 0) + 1
        consecFails.set(pid, n)
        if (n === 1 || n % 10 === 0) console.log(`[relay] keep-alive ping to …${pid.slice(-8)} failed (#${n}): ${String((err as Error)?.message ?? err).slice(0, 90)}`)
        if (pongedEver.has(pid) && n >= CLOSE_AFTER_FAILS) {
          consecFails.set(pid, 0)
          console.log(`[relay] reserved peer …${pid.slice(-8)} failed ${n} consecutive pings after prior success — closing dead connection to force re-dial`)
          for (const c of direct) { c.close().catch(() => c.abort(new Error('keep-alive: dead connection'))) } }
      }) }
}, KEEPALIVE_MS)
console.log('[relay] started. peerId=', node.peerId.toString())
console.log(`[relay] reserved-peer keep-alive: ping every ${KEEPALIVE_MS}ms, close after ${CLOSE_AFTER_FAILS} consec fails (ponged peers only)`)
for (const ma of node.getMultiaddrs()) console.log('[relay] listening:', ma.toString())
const pub = node.getMultiaddrs().map(m => m.toString()).filter(m => m.includes(PUBLIC_IP))
const relayMultiaddr = pub.find(m => m.includes(`/tcp/${ANNOUNCE_PORT}/`)) || pub[0] || `/ip4/${PUBLIC_IP}/tcp/${ANNOUNCE_PORT}/p2p/${node.peerId.toString()}`
console.log('\nRELAY_MULTIADDR=' + relayMultiaddr)
const ENV_FILE = process.env.SUBSTRATE_ENV_FILE || '/etc/substrate/env'
const PROVENANCE_FILE = process.env.SUBSTRATE_PROVENANCE_FILE || `${ENV_FILE}.provenance`
let anchorIsOperators = false
try {
  anchorIsOperators = existsSync(PROVENANCE_FILE) && /^RELAY_MULTIADDR=env$/m.test(readFileSync(PROVENANCE_FILE, 'utf-8'))
} catch { /* unreadable provenance: treat the anchor as ours to write */ }
try {
  if (anchorIsOperators) {
    console.log(`[relay] RELAY_MULTIADDR was supplied by the operator; leaving ${ENV_FILE} unchanged (this relay: ${relayMultiaddr})`)
  } else if (existsSync(ENV_FILE)) {
    const line = `RELAY_MULTIADDR="${relayMultiaddr}"`
    const content = readFileSync(ENV_FILE, 'utf-8')
    const next = /^RELAY_MULTIADDR=/m.test(content)
      ? content.replace(/^RELAY_MULTIADDR=.*$/m, line)
      : content + (content.endsWith('\n') ? '' : '\n') + line + '\n'
    if (next !== content) {
      const tmp = `${ENV_FILE}.relay-tmp`
      writeFileSync(tmp, next, { mode: 0o600 })
      renameSync(tmp, ENV_FILE)
      console.log(`[relay] persisted RELAY_MULTIADDR to ${ENV_FILE}`)
    } }
} catch (err) {
  console.warn(`[relay] could not persist RELAY_MULTIADDR to ${ENV_FILE}: ${(err as Error).message} — the printed line above is the fallback contract`)
}
process.on('SIGINT', async () => { await node.stop(); process.exit(0) })
process.on('SIGTERM', async () => { await node.stop(); process.exit(0) })
