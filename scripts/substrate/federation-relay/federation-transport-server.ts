import { createVesselLibp2p, serveResolve, serveResolveHttp, resolveViaLibp2p, resolveViaHttp, type VesselLibp2p } from '@avigopal/libp2p-federation-transport'
import { ping } from '@libp2p/ping'
import { hostname } from 'node:os'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, writeFileSync } from 'node:fs'
import { AsyncLocalStorage } from 'node:async_hooks'
import { RELAY_V2_HOP_CODEC } from '@libp2p/circuit-relay-v2'
import { callerKeyFromHeader, decideIngress, echoRefusal, forwardAddresses, isRelayRefusal, makeEchoRateGate, makeOboMinter, makeValidator, oboAudience, pointerForDial, probeReservationOnce, reservationProbeMs, runReservationProbes, policyFromRecordsRows, resolveMode, stripCredentials, withoutFedAuth, type Decision, type Mode, type Policy } from './ingress-auth'
import { discoveryLocalShapes, mirrorRows } from './mirror-rows'
import { multiaddr } from '@multiformats/multiaddr'
process.on('uncaughtException', (err) => { console.error('[fed-transport] uncaughtException (continuing):', (err as Error)?.message ?? String(err)) })
process.on('unhandledRejection', (reason) => { console.error('[fed-transport] unhandledRejection (continuing):', (reason as Error)?.message ?? String(reason)) })
const VESSEL_ID = process.env.FED_VESSEL_ID || 'federation-transport-vessel'
let RELAY = process.env.RELAY_MULTIADDR || ''
const DISCOVERY = process.env.DISCOVERY_URL || 'http://127.0.0.1:8100'
const API_KEY = process.env.METABOB_API_KEY || ''
const HUB_API_KEY = process.env.HUB_API_KEY || API_KEY
const callerCtx = new AsyncLocalStorage<{ key: string | null; forward?: { authorization: string; audience: string } | null }>()
const FED_STATE_DIR = process.env.FED_STATE_DIR || '/workspace/.fed-transport'
let forwardRefusedCount = 0
let lastForwardRefusedLogAt = 0
const RATCHET_FILE = FED_STATE_DIR + '/ingress-auth-enforce-seen'
const POLICY_TTL_MS = 30_000
let policyCache: { at: number; policy: Policy | null } | null = null
async function readIngressPolicy(): Promise<Policy | null> {
  if (policyCache && Date.now() - policyCache.at < POLICY_TTL_MS) return policyCache.policy
  let policy: Policy | null = null
  try {
    const r = await fetch(DISCOVERY + '/resolve', {
      method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + API_KEY, 'X-Discovery-Depth': '99' },
      body: JSON.stringify({ pointer: { type: 'record_read', shape: 'fedIngressAuthPolicy', where: { role: 'owner' } } }), signal: AbortSignal.timeout(5000), })
    const j: any = r.ok ? await r.json() : null
    policy = policyFromRecordsRows(Array.isArray(j) ? j : j?.content)
  } catch { policy = null }
  policyCache = { at: Date.now(), policy }
  return policy }
const cachedPolicy = (): Policy | null => policyCache?.policy ?? null
let emergencyLoggedAt = 0
async function ingressMode(): Promise<Mode> {
  const policy = await readIngressPolicy()
  if (policy?.mode === 'enforce' && !existsSync(RATCHET_FILE)) {
    try { mkdirSync(FED_STATE_DIR, { recursive: true }); writeFileSync(RATCHET_FILE, new Date().toISOString() + '\n') }
    catch (e) { console.warn('[fed-ingress-auth] could not record the enforce ratchet: ' + String((e as Error)?.message ?? e)) } }
  const emergencyOff = process.env.FED_INGRESS_AUTH_EMERGENCY_OFF === '1'
  if (emergencyOff && Date.now() - emergencyLoggedAt >= 60_000) {
    emergencyLoggedAt = Date.now()
    console.warn('[fed-ingress-auth] EMERGENCY OFF (FED_INGRESS_AUTH_EMERGENCY_OFF=1): inbound authentication is DISABLED on this node') }
  return resolveMode(policy, existsSync(RATCHET_FILE), emergencyOff) }
const validateKey = makeValidator({
  identityUrl: () => process.env.IDENTITY_VESSEL_URL || '', fetchImpl: fetch as any, cacheEnabled: () => cachedPolicy()?.cache !== false, })
const mintObo = makeOboMinter({ identityUrl: () => process.env.IDENTITY_VESSEL_URL || '', actorKey: () => API_KEY, fetchImpl: fetch as any, log: (line) => console.log(line), })
const ingressAuthenticated = new WeakSet<object>()
const HEALTH_PORT = parseInt(process.env.FED_HEALTH_PORT || '8401', 10)
const BOOTSTRAP_URL = (process.env.BOOTSTRAP_URL || process.env.HUB_DISCOVERY_URL || DISCOVERY).replace(/\/$/, '')
const LOCAL_BOOTSTRAP_URL = DISCOVERY.replace(/\/$/, '')
async function fetchAnchor(url: string): Promise<string> {
  if (!url) return ''
  try {
    const r = await fetch(`${url}/bootstrap`, { signal: AbortSignal.timeout(5000) })
    if (!r.ok) return ''
    const b = await r.json() as { relay_multiaddrs?: string[] }
    const ma = b.relay_multiaddrs?.find((m) => typeof m === 'string' && m) ?? ''
    if (ma) console.log(`[fed-transport] relay from ${url}/bootstrap: ${ma}`)
    return ma
  } catch (e) {
    console.error(`[fed-transport] bootstrap fetch failed (${url}): ${(e as Error).message}`)
    return '' } }
const PEER_MULTIADDR = process.env.PEER_MULTIADDR || ''
let LEARNED_ANCHORS: Record<string, unknown> | null = null
async function anchorFromPeer(): Promise<string> {
  if (!PEER_MULTIADDR) return ''
  let boot: any = null
  try {
    const bootId = `${VESSEL_ID}@${process.env.FED_SUBSTRATE_ID || hostname()}-boot`
    boot = await createVesselLibp2p({ vesselId: bootId, enableHttp: true })
    const res: any = await resolveViaHttp(boot, PEER_MULTIADDR, { type: 'substrateBootstrap' })
    const c = (res && typeof res === 'object' && 'content' in res) ? (res as any).content : res
    LEARNED_ANCHORS = (c && typeof c === 'object') ? c : null
    const ma = String((c?.relay_multiaddrs ?? [])[0] ?? '')
    if (ma) console.log(`[fed-transport] relay learned from peer over libp2p: ${ma}`)
    else console.log('[fed-transport] peer answered substrateBootstrap with no relay anchor — continuing direct-only')
    return ma
  } catch (e) {
    console.error(`[fed-transport] multiaddr bootstrap failed (continuing): ${String((e as Error)?.message ?? e)}`)
    return ''
  } finally { if (boot) await boot.stop().catch(() => {}) } }
async function resolveAnchor(): Promise<string> {
  return (await anchorFromPeer())
    || (await fetchAnchor(BOOTSTRAP_URL))
    || (BOOTSTRAP_URL === LOCAL_BOOTSTRAP_URL ? '' : await fetchAnchor(LOCAL_BOOTSTRAP_URL)) }
if (!RELAY) RELAY = await resolveAnchor()
if (!RELAY) console.warn('[fed-transport] no relay anchor yet — starting DIRECT-ONLY (direct ≡ punchthrough); an anchor is re-attempted on a backoff and adopted if one appears')
const LIBP2P_IDENTITY = `${VESSEL_ID}@${process.env.FED_SUBSTRATE_ID || hostname()}`
const buildNode = (relay: string): Promise<VesselLibp2p> => createVesselLibp2p({
  vesselId: LIBP2P_IDENTITY, ...(relay ? { relayMultiaddr: relay } : {}), enableHttp: true, extraServices: { ping: ping() }, })
let vl: VesselLibp2p = await buildNode(RELAY)
const EXTRA_SHAPE = process.env.FED_EXTRA_SHAPE || ''
async function localDiscoveryResolve(pointer: any, allowFanout = false): Promise<any[]> {
  const dr = await fetch(DISCOVERY + '/resolve', {
    method: 'POST', headers: {
      'Content-Type': 'application/json', Authorization: 'ApiKey ' + API_KEY, 'X-Discovery-Depth': allowFanout ? '0' : '99', },
    body: JSON.stringify({ pointer }), signal: AbortSignal.timeout(5000), })
  const dj = (await dr.json().catch(() => ({}))) as any
  return (dj?.content?.vessels ?? []) as any[] }
const HOST_LOCAL_UNREACHABLE = /(^|\/\/)host\.docker\.internal(:|\/|$)/i
const LOOPBACK_ENDPOINT = /(^|\/\/)(127\.0\.0\.1|localhost|\[::1\])(:|\/|$)/i
function isForeignRow(v: any): boolean {
  const id = String(v?.vesselId ?? '')
  const at = id.lastIndexOf('@')
  return at !== -1 && id.slice(at + 1) !== SUBSTRATE_ID }
function reachableHttp(v: any): boolean {
  const endpoint = String(v?.endpoint ?? '')
  if (HOST_LOCAL_UNREACHABLE.test(endpoint)) return false
  if (LOOPBACK_ENDPOINT.test(endpoint) && isForeignRow(v)) return false
  return true }
function isSelfCircuit(v: any): boolean {
  const ma = Array.isArray(v?.libp2p_multiaddr) ? String(v.libp2p_multiaddr[0] ?? '') : ''
  return !!ma && ma.includes(vl.peerId) }
async function proxyToLocalOwner(pointer: any): Promise<any> {
  const t = String(pointer?.type ?? '')
  const hop = Number(pointer?._fedHop ?? 0)
  const DISCOVERY_SHAPES = new Set(['vesselRegistry', 'vesselCapability', 'vesselEndpoint', 'vesselHealth'])
  if (t === 'substrateBootstrap') {
    try {
      const r = await fetch(DISCOVERY + '/bootstrap', { signal: AbortSignal.timeout(5000) })
      const b = await r.json()
      return { shape: 'substrateBootstrap', produced_by: VESSEL_ID, ...(b as Record<string, unknown>) }
    } catch (e) { return { error: 'substrateBootstrap unavailable: ' + String((e as Error)?.message ?? e) } } }
  if (DISCOVERY_SHAPES.has(t)) {
    if ((process.env.FED_DISCOVERY_OVERLAY_AUTH ?? '1') !== '0') {
      const presented = String((pointer as any)?._auth ?? '')
      if (!ingressAuthenticated.has(pointer) && (!API_KEY || presented !== API_KEY)) {
        console.log(`[fed-transport] refused uncredentialed overlay ${t} (registry contents are not public)`)
        return { error: 'unauthorized', shape: t, note: 'registry shapes over the overlay require pointer._auth; substrateBootstrap is the public anchor-only alternative' } } }
    try {
      const rows = await localDiscoveryResolve(pointer)
      return { shape: t, produced_by: VESSEL_ID, vessels: rows, found: rows.length > 0 }
    } catch (e) { return { error: 'discovery short-circuit failed: ' + String((e as Error)?.message ?? e) } } }
  const forwardLibp2p = async (v: any) => {
    const live = (((vl.health() as any)?.connections ?? []) as Array<{ addr?: unknown }>).map((c) => String(c?.addr ?? ''))
    const tries = forwardAddresses(v, live)
    let res: any = { error: 'no libp2p address to forward ' + t + ' to' }
    for (const [i, a] of tries.entries()) {
      console.log('[fed-transport] ingress→libp2p forward ' + t + (i === 0 ? ' to ' : ' retry via ') + a.slice(-20))
      res = await resolveOverLibp2p(a, { ...pointer, _fedHop: hop + 1 }).catch((e) => ({ error: String((e as Error)?.message ?? e) }))
      if (!isRelayRefusal(res)) break
      forwardRefusedCount++
      if (Date.now() - lastForwardRefusedLogAt >= 60_000) {
        lastForwardRefusedLogAt = Date.now()
        console.log(`[fed-transport] forward relay refusal #${forwardRefusedCount} type=${t} target=…${a.slice(-20)} tries=${tries.length}`)
      } }
    return (res && typeof res === 'object' && 'content' in (res as any)) ? (res as any).content : res }
  const wanted = String(pointer?._fedTargetVessel ?? '').split('@')[0]
  const fedTarget = String(pointer?._fedTargetVessel ?? '')
  const fedOwner = fedTarget.includes('@') ? fedTarget.slice(fedTarget.lastIndexOf('@') + 1) : ''
  if (fedOwner && fedOwner !== SUBSTRATE_ID) {
    const rows = await localDiscoveryResolve({ type: 'vesselRegistry' })
    const ownerRow = rows.find((v: any) => String(v?.vesselId ?? v?.id ?? '') === fedTarget)
    if (hop < 1 && ownerRow?.protocol === 'libp2p' && Array.isArray(ownerRow.libp2p_multiaddr) && ownerRow.libp2p_multiaddr[0] && !isSelfCircuit(ownerRow))
      return forwardLibp2p(ownerRow)
    return { error: 'not the owner: ' + fedTarget + ' is a vessel of substrate ' + fedOwner + ', this is ' + SUBSTRATE_ID } }
  if (wanted) {
    const all = await localDiscoveryResolve({ type: 'vesselRegistry' })
    const cand = all.find((v: any) => String(v?.vesselId ?? '') === wanted && !String(v.vesselId).startsWith(VESSEL_ID))
    if (cand) {
      if (hop < 1 && cand.protocol === 'libp2p' && Array.isArray(cand.libp2p_multiaddr) && cand.libp2p_multiaddr[0] && !isSelfCircuit(cand))
        return forwardLibp2p(cand)
      if (cand.protocol !== 'libp2p' && reachableHttp(cand)) return proxyToVessel(pointer, t, cand) } }
  const vessels = await localDiscoveryResolve({ type: 'vesselCapability', shape: t })
  const httpCandidates = vessels.filter((v: any) => v?.vesselId && !String(v.vesselId).startsWith(VESSEL_ID) && v?.protocol !== 'libp2p' && reachableHttp(v), )
  const policyOf = (v: any) => String(v?.distribution_policy ?? 'stateless')
  const pinnedOwner = httpCandidates.find((v: any) => policyOf(v) === 'unique_authoritative' || policyOf(v) === 'stateful_data_owner_pin', )
  const owner = pinnedOwner ?? httpCandidates[0]
  if (!owner) {
    const libp2pFilter = (v: any) => v?.vesselId && !String(v.vesselId).startsWith(VESSEL_ID)
      && v?.protocol === 'libp2p' && Array.isArray(v?.libp2p_multiaddr) && v.libp2p_multiaddr[0] && !isSelfCircuit(v)
    let libp2pRows = hop < 1 ? vessels.filter(libp2pFilter) : []
    if (hop < 1 && libp2pRows.length === 0) { libp2pRows = (await localDiscoveryResolve({ type: 'vesselCapability', shape: t }, true)).filter(libp2pFilter) }
    const remote = libp2pRows.find((v: any) => !String(v.vesselId).includes('@')) ?? libp2pRows[0]
    if (remote) return forwardLibp2p(remote)
    const hostLocal = (wanted
      ? vessels.filter((v: any) => String(v?.vesselId ?? '') === wanted)
      : vessels
    ).find((v: any) => v?.vesselId && !String(v.vesselId).startsWith(VESSEL_ID)
      && v?.protocol !== 'libp2p' && String(v?.endpoint ?? '') && !reachableHttp(v))
    if (hostLocal) {
      console.log('[fed-transport] ingress→host-local HTTP fallback ' + t + ' via ' + String(hostLocal.vesselId))
      return proxyToVessel(pointer, t, hostLocal) }
    return { error: 'unknown shape: ' + t, note: 'no local or remote producer via ' + VESSEL_ID } }
  return proxyToVessel(pointer, t, owner) }
function ownerStatus(res: any): number | undefined {
  const s = Number(res?.owner_status ?? res?.content?.owner_status)
  return Number.isInteger(s) && s >= 400 && s <= 599 ? s : undefined }
async function proxyToVessel(pointer: any, t: string, owner: any): Promise<any> {
  const base = String(owner.endpoint ?? '').replace(/\/$/, '')
  const rawResolve = String(owner.resolve_endpoint ?? '/v2/impulses/resolve')
  const url = /^https?:\/\//.test(rawResolve) ? rawResolve : base + (rawResolve.startsWith('/') ? rawResolve : '/' + rawResolve)
  const fwd: any = { ...pointer }
  delete fwd._fedTargetVessel
  delete fwd._fedHop
  const forward = callerCtx.getStore()?.forward
  const rr = await fetch(url, {
    method: 'POST', headers: forward
      ? { 'Content-Type': 'application/json', Authorization: forward.authorization, 'X-Auth-Audience': forward.audience }
      : { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + API_KEY }, body: JSON.stringify({ ...fwd, impulse: { ...fwd, pointer: fwd } }),
    signal: AbortSignal.timeout(120000), })
  const rj = (await rr.json().catch(() => ({}))) as any
  if (!rr.ok) {
    const said = rj?.failure ?? rj
    const reason = typeof said?.body === 'string' ? said.body : typeof rj?.error === 'string' ? rj.error : JSON.stringify(said).slice(0, 2000)
    return { shape: t, produced_by: owner.vesselId + '@' + VESSEL_ID, owner_status: rr.status, failure: { status: rr.status, body: reason }, note: 'refused by the owning vessel on the peer substrate' }
  }
  const body = rj?.body ?? rj?.content ?? rj
  const carried: Record<string, unknown> = {}
  if (rj && typeof rj === 'object') {
    for (const k of ['tool_calls', 'iterations', 'usage', 'model', 'provider', 'stop_reason']) { if ((rj as any)[k] !== undefined) carried[k] = (rj as any)[k] } }
  return { shape: t, produced_by: owner.vesselId + '@' + VESSEL_ID, ...carried, ...((body && typeof body === 'object') ? { body } : { value: body }), note: 'proxied to the owning vessel on the peer substrate over libp2p' }
}
const resolveHandler = async (pointer: any): Promise<any> => {
  const t = pointer?.type
  if (t === 'federation_probe')
    return { shape: 'federation_probe', produced_by: VESSEL_ID, value: 'hello-over-libp2p-http', note: 'resolved where the data lives, over libp2p' }
  if (EXTRA_SHAPE && t === EXTRA_SHAPE)
    return { shape: EXTRA_SHAPE, produced_by: VESSEL_ID, value: 'cross-substrate-resolve-ok', note: 'resolved on the PEER substrate over libp2p (genuine cross-substrate)' }
  if (t === 'federation_verification_report') {
    const DEV_POOL_URL = (process.env.DEVELOPMENT_VESSEL_URL || 'http://127.0.0.1:8090') + '/v2/impulses/resolve'
    const FRESH_MS = Number(process.env.FED_REPORT_FRESH_MS || 3_600_000)
    let report: any = null
    try {
      const r = await fetch(DEV_POOL_URL, {
        method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + API_KEY },
        body: JSON.stringify({ impulse: { pointer: { type: 'poolImpulse', shape: 'federationVerificationReport', limit: 200 } } }), signal: AbortSignal.timeout(8000), })
      const j: any = await r.json()
      const rows = (j?.body?.impulses ?? []).filter((i: any) => i?.shape === 'federationVerificationReport')
      rows.sort((a: any, b: any) => String(a?.body?.sweep_id ?? '').localeCompare(String(b?.body?.sweep_id ?? '')))
      report = rows.length ? rows[rows.length - 1].body : null
      if (!report) console.error(`[fed-transport] federation_verification_report: pool returned ${(j?.body?.impulses ?? []).length} impulse(s), 0 of shape federationVerificationReport`)
    } catch (e) {
      console.error(`[fed-transport] federation_verification_report: pool read FAILED (${DEV_POOL_URL}): ${String((e as Error)?.message ?? e)}`)
    }
    const ts = report?.ts ?? (report?.sweep_id ? Date.parse(String(report.sweep_id).replace('sweep-', '')) : 0)
    const ageMs = ts ? Date.now() - ts : Number.MAX_SAFE_INTEGER
    let refreshStarted = false
    if (ageMs > FRESH_MS) {
      try {
        Bun.spawn({
          cmd: [process.env.BUN_BIN || '/root/.bun/bin/bun', probeScriptPath()], cwd: new URL('.', import.meta.url).pathname,
          env: process.env as Record<string, string>, stdout: 'ignore', stderr: 'ignore', }).unref()
        refreshStarted = true
      } catch (e) { console.error('[fed-transport] sweep spawn failed:', String((e as Error)?.message ?? e)) } }
    return {
      shape: 'federation_verification_report', produced_by: VESSEL_ID, report_age_ms: ageMs === Number.MAX_SAFE_INTEGER ? null : ageMs, report_is_fresh: ageMs <= FRESH_MS,
      refresh_started: refreshStarted, report, note: report
        ? 'measured by federation-probe-tick from an independent ephemeral libp2p peer; this vessel serves the report, it does not author it'
        : 'no federation verification report exists yet; a sweep has been started if possible', } }
  if (t === 'federation_echo') {
    const hasObj = Object.prototype.hasOwnProperty.call(pointer ?? {}, 'payload_obj')
    const payload = hasObj ? JSON.stringify(pointer.payload_obj) : String(pointer?.payload ?? '')
    const bytes = Buffer.from(payload, 'utf8')
    const tooLarge = echoRefusal(bytes.length)
    if (tooLarge) return tooLarge
    return {
      shape: 'federation_echo', produced_by: VESSEL_ID, len: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex'),
      echo: payload, source_field: hasObj ? 'payload_obj' : 'payload', } }
  try {
    return await proxyToLocalOwner(pointer)
  } catch (e) { return { error: 'ingress proxy failed: ' + String((e as Error)?.message ?? e) } } }
const CREDENTIAL_KEYS = new Set(['auth', 'fedauth', 'authorization', 'apikey', 'xapikey', 'token', 'accesstoken', 'authtoken', 'bearer',
  'idtoken', 'refreshtoken', 'sessiontoken', 'jwt', 'secret', 'clientsecret', 'password', 'credential', 'credentials', ])
function carriesCredential(v: any, depth = 0): boolean {
  if (!v || typeof v !== 'object' || depth > 2) return false
  for (const k of Object.keys(v)) {
    if (CREDENTIAL_KEYS.has(k.toLowerCase().replace(/[^a-z0-9]/g, ''))) return true
    if (carriesCredential(v[k], depth + 1)) return true }
  return false }
const logSafe = (x: unknown) => String(x ?? '').replace(/[^A-Za-z0-9_.:@\/-]/g, '?').slice(0, 96) || '?'
const echoRateGate = makeEchoRateGate()
const ingressHandler = async (raw: any, ctx?: { remotePeer?: string, transport?: string }): Promise<any> => {
  const { pointer, credential, carried } = stripCredentials(raw)
  const credentialPresent = carried || carriesCredential(pointer)
  const shape = String((pointer as any)?.type ?? '')
  let outcome = 'error'
  let mode: Mode = 'off'
  let decision: Decision | null = null
  try {
    mode = await ingressMode()
    if (mode !== 'off') decision = await decideIngress(shape, credential, vl.peerId, validateKey)
    if (decision?.reason === 'valid') ingressAuthenticated.add(pointer)
    if (mode === 'enforce' && decision && !decision.allow) {
      outcome = 'refused'
      return { error: 'unauthorized', shape, reason: decision.reason, note: decision.reason === 'validator_unreachable' ? 'the identity validator could not be reached; refused (fail closed)' : 'this shape requires a caller credential identity validates' }
    }
    if (shape === 'federation_echo') {
      const limited = echoRateGate(String(ctx?.remotePeer ?? 'unknown'))
      if (limited) { outcome = 'refused'; return limited } }
    const forward = decision?.reason === 'valid' && credential ? { authorization: credential, audience: vl.peerId + '/' + shape } : null
    const res = await callerCtx.run({ key: null, forward }, () => resolveHandler(pointer))
    outcome = (res && typeof res === 'object' && 'error' in res) ? 'error' : 'ok'
    return res
  } finally {
    console.log(`[fed-ingress] shape=${logSafe(shape)} peer=${logSafe(ctx?.remotePeer ?? 'unknown')} transport=${logSafe(ctx?.transport ?? 'unknown')} carries_credential=${credentialPresent ? 'y' : 'n'} outcome=${outcome}`)
    if (mode !== 'off') {
      const pr = decision?.principal
      console.log(`[fed-ingress-auth] mode=${mode} shape=${logSafe(shape)} decision=${decision?.allow ? 'allow' : 'refuse'} reason=${decision?.reason ?? 'none'} credential_present=${credentialPresent ? 'y' : 'n'} principal=${pr ? logSafe(pr.org_id) + '/' + logSafe(pr.user_id) + '/' + pr.key_hash + '/' + logSafe(pr.key_id) : '-'} enforced=${mode === 'enforce' ? 'y' : 'n'}`)
    } } }
await serveResolve(vl, ingressHandler)
await serveResolveHttp(vl, ingressHandler)
async function resolveOverLibp2p(target: string, pointer: any): Promise<any> {
  const key = callerCtx.getStore()?.key ?? null
  const audience = oboAudience(target, pointer)
  const out = pointerForDial(pointer, key && audience ? await mintObo(key, audience) : null)
  try { return await resolveViaLibp2p(vl, target, out) }
  catch { return await resolveViaHttp(vl, target, out) } }
const currentCircuit = () => vl.advertiseMultiaddrs().find((m) => m.includes('p2p-circuit')) ?? ''
const currentDirectAddrs = () => vl.advertiseMultiaddrs().filter((m) => !m.includes('p2p-circuit'))
const advertisedAddrs = () => [currentCircuit(), ...currentDirectAddrs()].filter(Boolean)
if (RELAY) { for (let i = 0; i < 40 && !currentCircuit(); i++) { await new Promise((r) => setTimeout(r, 500)) } }
const circuit = currentCircuit()
Bun.serve({
  port: HEALTH_PORT, hostname: '0.0.0.0', async fetch(req) {
    const u = new URL(req.url)
    if (u.pathname === '/health') {
      const rt = reservationTruth()
      const transport = {...(vl.health() as unknown as Record<string, unknown>),
        redialCount, egressNoReservationCount, forwardRefusedCount, lastRedialReason, reservationsHeld: rt.held,
        reservationRelays: rt.relays, reservationExpiresInMs: rt.expiresInMs, phantomSuspected: rt.held === 0 && !!currentCircuit(), }
      return Response.json({ status: 'ok', service: VESSEL_ID, transport, libp2p_peer_id: vl.peerId, libp2p_multiaddr: currentCircuit() }) }
    if (u.pathname.startsWith('/identity/')) {
      const base = String((LEARNED_ANCHORS as any)?.identity_endpoint ?? process.env.IDENTITY_UPSTREAM_URL ?? '').replace(/\/$/, '')
      if (!base) return Response.json({ error: 'no identity endpoint learned yet — this substrate has not completed a peer bootstrap' }, { status: 503 })
      const target = base + u.pathname.replace(/^\/identity/, '') + u.search
      try {
        const r = await fetch(target, {
          method: req.method, headers: req.headers, body: req.method === 'GET' || req.method === 'HEAD' ? undefined : await req.text(), signal: AbortSignal.timeout(10_000), })
        return new Response(await r.text(), { status: r.status, headers: { 'Content-Type': r.headers.get('content-type') ?? 'application/json' } })
      } catch (e) { return Response.json({ error: 'identity proxy failed', upstream: target, detail: String((e as Error)?.message ?? e) }, { status: 502 }) } }
    if (u.pathname === '/anchors' && req.method === 'GET') {
      return Response.json({
        peer_multiaddr: PEER_MULTIADDR || null, learned: LEARNED_ANCHORS,
        relay: RELAY || null, source: LEARNED_ANCHORS ? 'peer:substrateBootstrap over libp2p' : (RELAY ? 'http:/bootstrap or env' : 'none'), }) }
    if (u.pathname === '/egress/resolve' && req.method === 'POST') {
      return await callerCtx.run({ key: callerKeyFromHeader(req.headers.get('authorization')) }, async () => {
      try {
        const body = (await req.json().catch(() => ({}))) as any
        const target = u.searchParams.get('target') || req.headers.get('x-libp2p-target') || body?.target || ''
        let pointer = withoutFedAuth(body?.impulse?.pointer ?? body?.impulse ?? body?.pointer ?? body) as any
        const targetVessel = u.searchParams.get('vessel') || body?.vessel || ''
        if (targetVessel) pointer = { ...pointer, _fedTargetVessel: targetVessel }
        if (!target && !targetVessel) return Response.json({ error: 'missing libp2p target (?target= query, X-Libp2p-Target header, or body.target) or ?vessel=' }, { status: 400 })
        const errOf = (e: any) => ({ error: String((e as Error)?.message ?? e) })
        let res: any = null
        if (target && String(target).includes(vl.peerId)) {
          res = { content: await resolveHandler(pointer), metadata: { shape: String((pointer as any)?.type ?? '') } }
        } else if (target) {
          console.log('[fed-transport] egress/resolve -> ' + String((pointer as any)?.type ?? '?') + ' via ' + String(target).slice(-20))
          res = await resolveOverLibp2p(String(target), pointer).catch(errOf) }
        if (target && res?.error && /NO_RESERVATION|failed to connect via relay/i.test(String(res.error))) {
          egressNoReservationCount++
          if (Date.now() - lastEgressNoResLogAt >= 60_000) {
            lastEgressNoResLogAt = Date.now()
            console.log(`[fed-transport] egress NO_RESERVATION/relay-connect fail #${egressNoReservationCount} type=${String((pointer as any)?.type ?? '?')} target=…${String(target).slice(-20)}`)
          }
          if (!currentCircuit() || relayConnections().length === 0) await redialRelay('egress relay-side down')
          res = await resolveOverLibp2p(String(target), pointer).catch(errOf) }
        if ((!res || res.error) && targetVessel) {
          const conns = ((vl.health() as any)?.connections ?? []) as Array<{ addr: string }>
          const circuits = [...new Set(conns.map((c) => String(c.addr)).filter((a) => a.includes('/p2p-circuit/p2p/') && !a.includes(vl.peerId)))]
          const nestedRefusal = (r: any) => {
            const c = r?.content
            if (!c || typeof c !== 'object') return false
            const b = (c as any).body
            if (!b || typeof b !== 'object') return false
            return typeof b.error === 'string' || b.resolved === false }
          const isHollowErr = (r: any) => (r?.content && typeof r.content === 'object' && (r.content as any).error
            && !('shape' in r.content) && !('body' in r.content) && !('value' in r.content))
            || nestedRefusal(r)
          let reached = false
          const wantedShape = String((pointer as any)?.type ?? '')
          if (wantedShape) {
            const rows = await localDiscoveryResolve({ type: 'vesselCapability', shape: wantedShape }, true).catch(() => [] as any[])
            const named = rows.find((v: any) => (v?.vesselId ?? v?.id) === targetVessel
              && Array.isArray(v?.libp2p_multiaddr) && v.libp2p_multiaddr[0] && !isSelfCircuit(v))
            if (!named) console.log('[fed-transport] egress ' + wantedShape + ': no registered libp2p row for ' + targetVessel + ' (' + rows.length + ' row(s) for the shape)')
            if (named) {
              const alt = await resolveOverLibp2p(String(named.libp2p_multiaddr[0]), pointer).catch(errOf)
              if (!alt || alt.error || isHollowErr(alt)) console.log('[fed-transport] egress ' + wantedShape + ': registered circuit of ' + targetVessel + ' failed: ' + String(alt?.error ?? 'hollow answer').slice(0, 200) + ' (…' + String(named.libp2p_multiaddr[0]).slice(-24) + ')')
              if (alt && !alt.error && !isHollowErr(alt)) { console.log('[fed-transport] egress -> ' + wantedShape + ' via the registered circuit of ' + targetVessel); res = alt; reached = true }
              else res = res ?? alt } }
          const wantedOwner = targetVessel.includes('@') ? targetVessel.slice(targetVessel.lastIndexOf('@') + 1) : ''
          const foreignAnswer = (r: any) => {
            if (!wantedOwner) return false
            const by = String(r?.content?.produced_by ?? '')
            return !(by.includes('@') && by.slice(by.lastIndexOf('@') + 1) === wantedOwner) }
          for (const a of (reached ? [] : circuits)) {
            const alt = await resolveOverLibp2p(a, pointer).catch(errOf)
            if (alt && foreignAnswer(alt)) {
              console.log('[fed-transport] egress ' + String((pointer as any)?.type ?? '?') + ': skipped an answer from ' + String(alt?.content?.produced_by ?? 'an unattributed peer') + ' for ' + targetVessel)
              res = res ?? ((alt.error || isHollowErr(alt)) ? alt : { error: 'no answer from the owner of ' + targetVessel + ' (skipped one from ' + String(alt?.content?.produced_by ?? 'an unattributed peer') + ')' })
              continue }
            if (alt && !alt.error && !isHollowErr(alt)) { console.log('[fed-transport] egress repair -> ' + String((pointer as any)?.type ?? '?') + ' via live circuit …' + a.slice(-16)); res = alt; reached = true; break }
            res = res ?? alt }
          if (!reached) void redialRelay('egress could not reach ' + targetVessel + ' over any live circuit') }
        const contentErr = res?.content && typeof res.content === 'object' && (res.content as any).error
          && !('shape' in res.content) && !('body' in res.content) && !('value' in res.content)
        return Response.json(res ?? { error: 'empty libp2p resolve' }, { status: ownerStatus(res) ?? ((res && !res.error && !contentErr) ? 200 : 502) })
      } catch (e) { return Response.json({ error: 'libp2p egress failed: ' + String((e as Error)?.message ?? e) }, { status: 502 }) }
      }) }
    if (u.pathname === '/v2/impulses/resolve' && req.method === 'POST') {
      return await callerCtx.run({ key: callerKeyFromHeader(req.headers.get('authorization')) }, async () => {
      try {
        const body = (await req.json().catch(() => ({}))) as any
        const pointer = withoutFedAuth(body?.impulse?.pointer ?? body?.impulse ?? body?.pointer ?? body) as any
        console.log('[fed-transport] local/resolve -> ' + String((pointer as any)?.type ?? '?'))
        const res = await resolveHandler(pointer)
        return Response.json({ content: res, metadata: { shape: String((pointer as any)?.type ?? '') } }, { status: ownerStatus(res) ?? 200 })
      } catch (e) { return Response.json({ error: 'local resolve failed: ' + String((e as Error)?.message ?? e) }, { status: 502 }) }
      }) }
    return new Response('not found', { status: 404 }) }, })
async function register() {
  try {
    const r = await fetch(DISCOVERY + '/register', {
      method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + API_KEY }, body: JSON.stringify({
        vesselId: VESSEL_ID, vesselName: VESSEL_ID, version: '0.1.0',
        endpoint: `http://127.0.0.1:${HEALTH_PORT}`,           // HTTP surface (health + self-recovery probe)
        shapes: ['federation_probe', 'federation_verification_report', 'substrateBootstrap', ...(EXTRA_SHAPE ? [EXTRA_SHAPE] : [])],
        resolve_endpoint: '/v2/impulses/resolve', resolve_request_format: 'pointer', auth_scheme: 'none', protocol: 'libp2p',
        libp2p_peer_id: vl.peerId, libp2p_multiaddr: advertisedAddrs(),
        shape_descriptions: { federation_probe: 'libp2p-reachable probe shape served by the federation transport vessel' }, }), })
    console.log('[fed-transport] register ->', r.status)
    if (r.status === 401 || r.status === 403) void emitJoinHealth('auth_rejected', 'local /register -> ' + r.status)
  } catch (e) { console.log('[fed-transport] register err', String(e)) } }
const ACTIVITY_API = (process.env.ACTIVITY_API_URL || process.env.ACTIVITY_API_ENDPOINT || 'http://127.0.0.1:8080').replace(/\/$/, '')
async function emitJoinHealth(state: string, detail: string) {
  if (!ACTIVITY_API) return
  try {
    await fetch(ACTIVITY_API + '/v2/impulses/resolve', {
      method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + API_KEY },
      body: JSON.stringify({ impulse: { type: 'federation_join_health', substrate: SUBSTRATE_ID, vessel: VESSEL_ID, state, detail, ts: Date.now() } }),
      signal: AbortSignal.timeout(5000), })
  } catch (e) { console.error('[fed-transport] join-health emit failed', String(e)) } }
const HUB_DISCOVERY = (process.env.HUB_DISCOVERY_URL || '').replace(/\/$/, '')
const SUBSTRATE_ID = process.env.FED_SUBSTRATE_ID || hostname()
const SELF_MIRROR = (() => {
  if (!HUB_DISCOVERY) return false
  try {
    const norm = (u: string) => {
      const p = new URL(u)
      const host = p.hostname === 'localhost' ? '127.0.0.1' : p.hostname
      return `${host}:${p.port || (p.protocol === 'https:' ? '443' : '80')}`
    }
    return norm(HUB_DISCOVERY) === norm(DISCOVERY)
  } catch { return false }
})()
if (SELF_MIRROR) console.log(`[fed-transport] hub mirror disabled: HUB_DISCOVERY_URL (${HUB_DISCOVERY}) is this substrate's own discovery — nothing to federate into`)
const HUB_VESSEL_ID = VESSEL_ID.endsWith(`@${SUBSTRATE_ID}`) ? VESSEL_ID : `${VESSEL_ID}@${SUBSTRATE_ID}`
async function localVesselRows(): Promise<Array<{ vesselId: string; shapes: string[] }>> {
  const vessels = await localDiscoveryResolve({ type: 'vesselRegistry' })
  return mirrorRows(vessels, VESSEL_ID, HOST_LOCAL_UNREACHABLE, await discoveryLocalShapes(DISCOVERY)) }
let noCircuitWarnedAt = 0
const NO_CIRCUIT_WARN_WINDOW_MS = 600_000
let mirroredVesselIds = new Set<string>()
async function deadvertiseAtHub(gone: string[]): Promise<void> {
  if (gone.length === 0) return
  const results = await Promise.all(gone.map(async (id) => {
    try {
      const r = await fetch(`${HUB_DISCOVERY}/vessels/${encodeURIComponent(id)}`, {
        method: 'DELETE', headers: { Authorization: 'ApiKey ' + HUB_API_KEY }, signal: AbortSignal.timeout(5000), })
      return `${id}:${r.status}`
    } catch (e) { return `${id}:err:${String((e as Error)?.message ?? e)}` }
  }))
  const failed = results.filter((s) => !/:(200|202|204|404)$/.test(s))
  console.log(`[fed-transport] hub-deadvertise (${results.length} rows) -> ${failed.length === 0 ? 'all ok' : 'FAILED ' + failed.join(', ')}`)
}
async function registerAtHub() {
  if (!HUB_DISCOVERY || SELF_MIRROR) return
  const liveCircuit = currentCircuit()
  if (!liveCircuit) {
    if (Date.now() - noCircuitWarnedAt >= NO_CIRCUIT_WARN_WINDOW_MS) {
      noCircuitWarnedAt = Date.now()
      console.error(`[federation] ${RELAY ? 'no relay reservation' : 'no relay anchor (direct-only)'} — remote visibility suspended (hub mirror skipped; refreshes immediately on reacquisition)`)
    }
    return }
  noCircuitWarnedAt = 0
  try {
    const rows = await localVesselRows()
    if (rows.length === 0) return
    const registrations = [...(SELF_MIRROR ? [] : [{ vesselId: HUB_VESSEL_ID, shapes: ['federation_probe', ...(EXTRA_SHAPE ? [EXTRA_SHAPE] : [])] }]),
      ...rows.map((r) => ({ vesselId: `${r.vesselId}@${SUBSTRATE_ID}`, shapes: r.shapes })),
    ]
    const results = await Promise.all(registrations.map(async (reg) => {
      const r = await fetch(HUB_DISCOVERY + '/register', {
        method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + HUB_API_KEY }, body: JSON.stringify({
          vesselId: reg.vesselId, vesselName: reg.vesselId, version: '0.1.0',
          endpoint: `http://127.0.0.1:${HEALTH_PORT}`, // local-only surface; reachability is the circuit below
          shapes: reg.shapes, resolve_endpoint: '/v2/impulses/resolve', resolve_request_format: 'pointer', auth_scheme: 'none', protocol: 'libp2p', libp2p_peer_id: vl.peerId,
          libp2p_multiaddr: [liveCircuit, ...currentDirectAddrs()], }), }).catch((e) => ({ status: 'err:' + String((e as Error)?.message ?? e) } as any))
      return `${reg.vesselId}:${r.status}`
    }))
    const failed = results.filter((s) => !/:(200|201)$/.test(s))
    console.log(`[fed-transport] hub-register per-vessel (${results.length} rows) -> ${failed.length === 0 ? 'all ok' : 'FAILED ' + failed.join(', ')}`)
    if (failed.some((s) => /:40[13]$/.test(s))) void emitJoinHealth('auth_rejected', 'hub /register FAILED ' + failed.join(', '))
    const currentIds = new Set(registrations.map((r) => r.vesselId))
    await deadvertiseAtHub([...mirroredVesselIds].filter((id) => !currentIds.has(id)))
    mirroredVesselIds = currentIds
  } catch (e) { console.log('[fed-transport] hub-register err', String(e)) } }
function probeScriptPath(): string {
  const candidates = [process.env.FED_PROBE_PATH || '', '/usr/local/lib/substrate/federation-probe-tick.ts', new URL('./federation-probe-tick.ts', import.meta.url).pathname,
  ].filter(Boolean)
  for (const c of candidates) {
    try { if (existsSync(c)) return c } catch (e) {
      console.error(`[fed-transport] probe candidate ${c} could not be checked: ${String((e as Error)?.message ?? e)}`)
    } }
  console.error('[fed-transport] probe script not found in any of: ' + candidates.join(', '))
  return candidates[candidates.length - 1]! }
function reservationTruth(): { held: number; relays: string[]; expiresInMs: number | null } {
  try {
    const ts = (vl.node as any)?.components?.transportManager?.getTransports?.() ?? []
    for (const t of ts) {
      const map = (t as any)?.reservationStore?.reservations
      if (!map || typeof map.size !== 'number') continue
      const relays: string[] = []
      let soonest: number | null = null
      for (const [k, v] of map) {
        relays.push(String(k))
        const exp = (v as any)?.reservation?.expire
        if (exp != null) {
          const ms = Number(exp) * 1000 - Date.now()
          if (soonest == null || ms < soonest) soonest = ms } }
      return { held: map.size, relays, expiresInMs: soonest } }
  } catch { /* introspection is best-effort and must never break health */ }
  return { held: -1, relays: [], expiresInMs: null } }
let shuttingDown = false
async function withdrawAndExit(sig: string): Promise<void> {
  if (shuttingDown) return
  shuttingDown = true
  const ids = [...mirroredVesselIds]
  console.log(`[fed-transport] ${sig}: withdrawing ${ids.length} mirrored row(s) from the hub before exit`)
  try {
    await Promise.race([deadvertiseAtHub(ids), new Promise((res) => setTimeout(res, 5000)), ])
    console.log(`[fed-transport] ${sig}: withdrawal complete`)
  } catch (e) {
    console.error(`[fed-transport] ${sig}: withdrawal failed (rows will decay on the hub TTL):`, String((e as Error)?.message ?? e))
  }
  process.exit(0) }
process.on('SIGTERM', () => { void withdrawAndExit('SIGTERM') })
process.on('SIGINT', () => { void withdrawAndExit('SIGINT') })
await register()
await registerAtHub()
setInterval(register, 120_000)
setInterval(() => { void ingressMode().then((m) => console.log(`[fed-ingress-auth] window circuit_up=${currentCircuit() ? 'y' : 'n'} reservations_held=${reservationTruth().held} mode=${m}`)).catch(() => {}) }, 300_000)
setInterval(registerAtHub, 120_000)
let hadCircuit = !!currentCircuit()
setInterval(() => {
  const has = !!currentCircuit()
  if (has && !hadCircuit) {
    console.log('[federation] relay reservation (re)acquired — refreshing local + hub registrations immediately')
    void register()
    void registerAtHub()
  } else if (!has && hadCircuit) { console.error('[federation] relay reservation lost — remote visibility suspended until reacquired') }
  hadCircuit = has
}, 5_000)
const relayPeer = () => RELAY.match(/\/p2p\/([^/]+)/)?.[1] ?? ''
const relayConnections = () => {
  const p = relayPeer()
  return p ? vl.node.getConnections().filter((c) => c.remotePeer.toString() === p) : [] }
let redialing = false
let lastReserveAt = Date.now()
let lastRedialAttemptAt = 0
let redialCount = 0
let egressNoReservationCount = 0
let lastEgressNoResLogAt = 0
let lastRedialReason = ''
let probing = false
async function probeReservation(): Promise<void> {
  if (probing || !RELAY) return
  probing = true
  try {
    await probeReservationOnce({
      openHop: async () => {
        const c: any = relayConnections()[0]
        return c ? await c.newStream(RELAY_V2_HOP_CODEC, { signal: AbortSignal.timeout(10_000) }) : null }, redial: (why) => redialRelay(why), log: (line) => console.log(line), })
  } finally { probing = false } }
void runReservationProbes({
  connected: () => relayConnections().length > 0, probe: () => probeReservation(), paceMs: () => reservationProbeMs(cachedPolicy()), log: (line) => console.log(line), })
async function redialRelay(reason: string): Promise<void> {
  if (redialing) return
  if (!RELAY) return
  if (reason.startsWith('egress') && Date.now() - Math.max(lastReserveAt, lastRedialAttemptAt) < 30_000) return
  lastRedialAttemptAt = Date.now()
  redialCount++
  lastRedialReason = reason
  redialing = true
  try {
    await Promise.allSettled(relayConnections().map((c) => c.close()))
    await vl.node.dial(multiaddr(RELAY))
    lastReserveAt = Date.now()
    console.log(`[federation] relay re-dial (${reason}) — reservation refreshed; circuit=${currentCircuit() ? 'up' : '(pending)'}`)
  } catch (e) {
    console.error(`[federation] relay re-dial (${reason}) failed:`, (e as Error)?.message ?? String(e))
  } finally { redialing = false } }
let phantomStrikes = 0
setInterval(() => {
  if (!RELAY) return
  const circuitUp = !!currentCircuit()
  const relayUp = relayConnections().length > 0
  if (!circuitUp || !relayUp) { phantomStrikes = 0; void redialRelay(!circuitUp ? 'circuit empty' : 'relay connection gone'); return }
  const truth = reservationTruth()
  if (truth.held === 0) {
    phantomStrikes = 0
    void redialRelay('PHANTOM CONFIRMED: a /p2p-circuit listen address is advertised while the reservation store holds 0 reservations')
    return }
  if (truth.held > 0) { phantomStrikes = 0; return }
  const circuitConns = vl.node.getConnections().filter((c) => c.remoteAddr?.toString().includes('p2p-circuit'))
  if (circuitConns.length === 0) {
    phantomStrikes++
    if (phantomStrikes >= 2) { phantomStrikes = 0; void redialRelay('phantom-reservation suspicion: reservation claims valid but no circuit peers for 2 ticks') }
  } else phantomStrikes = 0
}, 300_000)
let adopting = false
async function adoptAnchor(anchor: string): Promise<void> {
  if (adopting || !anchor) return
  adopting = true
  const previous = vl
  try {
    console.log(`[fed-transport] relay anchor acquired (${anchor}) — rebuilding the libp2p node to adopt it (listen addrs are construction-time)`)
    const next = await buildNode(anchor)
    await serveResolve(next, ingressHandler)
    await serveResolveHttp(next, ingressHandler)
    RELAY = anchor
    vl = next
    await previous.stop().catch(() => {})
  } catch (e) {
    console.error(`[fed-transport] relay adoption failed (staying direct-only, will retry): ${(e as Error)?.message ?? String(e)}`)
  } finally { adopting = false } }
const ANCHOR_POLL_MIN_MS = 15_000
const ANCHOR_POLL_MAX_MS = 600_000
let anchorPollMs = ANCHOR_POLL_MIN_MS
const pollForAnchor = async () => {
  if (!RELAY) {
    const anchor = await resolveAnchor()
    if (anchor) {
      await adoptAnchor(anchor)
      if (RELAY) anchorPollMs = ANCHOR_POLL_MIN_MS
    } else { anchorPollMs = Math.min(anchorPollMs * 2, ANCHOR_POLL_MAX_MS) } }
  setTimeout(() => void pollForAnchor(), RELAY ? ANCHOR_POLL_MAX_MS : anchorPollMs) }
setTimeout(() => void pollForAnchor(), anchorPollMs)
console.log(`[fed-transport] up id=${VESSEL_ID} peer=${vl.peerId} health=:${HEALTH_PORT} circuit=${circuit || (RELAY ? '(none yet)' : '(direct-only, no relay anchor)')} hub=${HUB_DISCOVERY || '(no hub mirror)'}`)
