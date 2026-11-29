import { createHash } from 'node:crypto'
import { keeper, type Verdict } from './identity-ask'
export type Mode = 'off' | 'log' | 'enforce'
export const PUBLIC_SHAPES: ReadonlySet<string> = new Set(['substrateBootstrap', 'federation_probe', 'federation_echo'])
export const ECHO_MAX_BYTES = 131072
export const ECHO_RATE_MAX = 60
export const ECHO_RATE_WINDOW_MS = 60_000
export type EchoRateRefusal = { error: string; shape: 'federation_echo'; reason: 'rate_limited'; max: number; window_ms: number; retry_after_ms: number }
export function makeEchoRateGate(max = ECHO_RATE_MAX, windowMs = ECHO_RATE_WINDOW_MS, now: () => number = Date.now, maxPeers = 1024) {
  const seen = new Map<string, { start: number; count: number }>()
  return (peer: string): EchoRateRefusal | null => {
    const t = now()
    let w = seen.get(peer)
    if (!w || t - w.start >= windowMs) {
      if (!w && seen.size >= maxPeers) { for (const [k, v] of seen) if (t - v.start >= windowMs) seen.delete(k) }
      w = { start: t, count: 0 }
      seen.set(peer, w) }
    w.count += 1
    return w.count > max
      ? { error: `federation_echo rate bound: at most ${max} per ${windowMs} ms per peer`, shape: 'federation_echo', reason: 'rate_limited', max, window_ms: windowMs, retry_after_ms: Math.max(0, w.start + windowMs - t) }
      : null } }
export function echoRefusal(len: number): { error: string; shape: 'federation_echo'; reason: 'payload_too_large'; len: number; max_bytes: number } | null {
  return len > ECHO_MAX_BYTES
    ? { error: `federation_echo payload of ${len} bytes exceeds the ${ECHO_MAX_BYTES}-byte bound`, shape: 'federation_echo', reason: 'payload_too_large', len, max_bytes: ECHO_MAX_BYTES }
    : null }
export const CREDENTIAL_FIELDS = ['_fedAuth', '_auth'] as const
export interface Principal { org_id: string; user_id: string; key_hash: string; key_id: string }
export type Validation =
  | { valid: true; principal: Principal }
  | { valid: false; reason: 'invalid' | 'validator_unreachable' }
export interface Audience { node: string; shape: string }
export type Validate = (credential: string, audience: Audience) => Promise<Validation>
export interface Decision { allow: boolean; reason: 'public' | 'valid' | 'absent' | 'not_obo' | 'invalid' | 'validator_unreachable'; principal?: Principal }
export const keyHash = (k: string): string => createHash('sha256').update(k).digest('hex').slice(0, 12)
export function stripCredentials(pointer: unknown): { pointer: Record<string, unknown>; credential: string | null; carried: boolean } {
  const src = pointer && typeof pointer === 'object' ? (pointer as Record<string, unknown>) : {}
  const out: Record<string, unknown> = {}
  let carried = false
  for (const [k, v] of Object.entries(src)) if (!(CREDENTIAL_FIELDS as readonly string[]).includes(k)) out[k] = v; else carried = true
  const fed = typeof src._fedAuth === 'string' && src._fedAuth.trim() ? src._fedAuth.trim() : null
  return { pointer: out, credential: fed, carried } }
export const oboToken = (credential: string): string | null => {
  const m = /^Bearer\s+(\S+)\s*$/.exec(credential)
  return m ? m[1]! : null }
export async function decideIngress(shape: string, credential: string | null, self: string, validate: Validate): Promise<Decision> {
  if (PUBLIC_SHAPES.has(shape)) return { allow: true, reason: 'public' }
  if (!credential) return { allow: false, reason: 'absent' }
  if (!oboToken(credential)) return { allow: false, reason: 'not_obo' }
  let v: Validation
  try { v = await validate(credential, { node: self, shape }) } catch { v = { valid: false, reason: 'validator_unreachable' } }
  if (v.valid) return { allow: true, reason: 'valid', principal: v.principal }
  return { allow: false, reason: v.reason } }
type Fetch = (url: string, init: { method: string; headers: Record<string, string>; body: string; signal: AbortSignal }) => Promise<{ ok: boolean; status: number; json(): Promise<unknown> }>
export interface ValidatorOptions { identityUrl: () => string; fetchImpl: Fetch; now?: () => number; cacheEnabled?: () => boolean; positiveMs?: number; negativeMs?: number; max?: number; timeoutMs?: number; log?: (line: string) => void }
const failureClass = (e: unknown): string => {
  const x = e as { name?: unknown; code?: unknown; cause?: { code?: unknown } } | undefined
  const code = typeof x?.code === 'string' ? x.code : typeof x?.cause?.code === 'string' ? x.cause.code : ''
  const name = typeof x?.name === 'string' ? x.name : 'Error'
  return ('error ' + name + (code ? ' ' + code : '')).replace(/[^A-Za-z0-9 _.-]/g, '').slice(0, 64) }
export function makeValidator(o: ValidatorOptions): Validate {
  const now = o.now ?? (() => Date.now())
  const pos = o.positiveMs ?? 60_000, neg = o.negativeMs ?? 10_000, max = o.max ?? 512
  const cache = new Map<string, { until: number; v: Validation }>()
  const inflight = new Map<string, Promise<Validation>>()
  const log = o.log ?? ((line: string) => console.warn(line))
  const said = new Map<string, { at: number; count: number }>()
  const note = (cls: string): void => {
    const s = said.get(cls)
    if (s && now() - s.at < 60_000) { s.count++; return }
    log('[ingress] validator unreachable: ' + cls + (s && s.count > 0 ? ' (' + (s.count + 1) + ' in the last minute)' : ''))
    said.set(cls, { at: now(), count: 0 }) }
  return async (credential: string, audience: Audience): Promise<Validation> => {
    const token = oboToken(credential)
    if (!token) return { valid: false, reason: 'invalid' }
    const h = createHash('sha256').update(credential).update('\n' + audience.node + '/' + audience.shape).digest('hex')
    const useCache = o.cacheEnabled ? o.cacheEnabled() : true
    if (useCache) {
      const hit = cache.get(h)
      if (hit && now() < hit.until) return hit.v }
    const base = o.identityUrl().replace(/\/$/, '')
    if (!base) return { valid: false, reason: 'validator_unreachable' }
    if (useCache) {
      const flying = inflight.get(h)
      if (flying) return flying }
    const asked = ask(base, token, audience, h, credential, useCache)
    if (!useCache) return asked
    const shared = asked.finally(() => inflight.delete(h))
    inflight.set(h, shared)
    return shared }
  async function ask(base: string, token: string, audience: Audience, h: string, credential: string, useCache: boolean): Promise<Validation> {
    let v: Validation
    let expires = 0
    try {
      const r = await o.fetchImpl(base + '/v1/auth/resolve', {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ impulse: { type: 'authentication', pointer: { type: 'session', token, audience } } }), signal: AbortSignal.timeout(o.timeoutMs ?? 5_000), })
      if (r.status === 401 || r.status === 403) v = { valid: false, reason: 'invalid' }
      else if (!r.ok) { note('status ' + r.status); return { valid: false, reason: 'validator_unreachable' } }
      else {
        const d = ((await r.json()) as { data?: Record<string, unknown> })?.data ?? {}
        const obo = d.obo as Record<string, unknown> | undefined
        v = d.authenticated === true && obo && obo.node === audience.node && obo.shape === audience.shape
          ? { valid: true, principal: { org_id: String(d.orgId ?? ''), user_id: String(d.userId ?? ''), key_hash: keyHash(credential), key_id: String(d.keyId ?? '') } }
          : { valid: false, reason: 'invalid' }
        const e = Date.parse(String(obo?.expires_at ?? ''))
        expires = Number.isFinite(e) ? e : 0 }
    } catch (e) { note(failureClass(e)); return { valid: false, reason: 'validator_unreachable' } }
    const until = v.valid ? Math.min(now() + pos, expires) : now() + neg
    if (useCache && until > now()) {
      if (cache.size >= max) cache.delete(cache.keys().next().value as string)
      cache.set(h, { until, v }) }
    return v } }
export interface Policy { mode: Mode; cache: boolean; reservation_probe_s?: number }
const isMode = (m: unknown): m is Mode => m === 'off' || m === 'log' || m === 'enforce'
export function parsePolicy(body: unknown): Policy | null {
  if (!body || typeof body !== 'object') return null
  const b = body as Record<string, unknown>
  if (!isMode(b.mode)) return null
  const pace = typeof b.reservation_probe_s === 'number' && Number.isFinite(b.reservation_probe_s) ? { reservation_probe_s: b.reservation_probe_s } : {}
  return { mode: b.mode, cache: b.cache !== false, ...pace } }
const RANK: Record<Mode, number> = { off: 0, log: 1, enforce: 2 }
export function resolveMode(policy: Policy | null, ratchetSeen: boolean, emergencyOff: boolean): Mode {
  if (emergencyOff) return 'off'
  const floor: Mode = ratchetSeen ? 'enforce' : 'off'
  if (!policy) return floor
  return RANK[policy.mode] >= RANK[floor] ? policy.mode : floor }
export function policyFromRecordsRows(rows: unknown): Policy | null {
  if (!Array.isArray(rows)) return null
  const owned = rows.filter((r): r is Record<string, unknown> => !!r && typeof r === 'object' && (r as Record<string, unknown>).role === 'owner')
  const latest = owned.reduce<Record<string, unknown> | null>((a, r) => (!a || Number(r.seq) > Number(a.seq) ? r : a), null)
  return latest ? parsePolicy(latest) : null }
export function destinationPeer(target: string): string | null {
  const parts = String(target || '').split('/p2p/')
  if (parts.length < 2) return null
  const last = parts[parts.length - 1]!.split('/')[0]!.trim()
  return last || null }
export const isRelayRefusal = (res: unknown): boolean =>
  !!res && typeof res === 'object' && /NO_RESERVATION|failed to connect via relay/i.test(String((res as { error?: unknown }).error ?? ''))
export function forwardAddresses(row: unknown, live: readonly string[]): string[] {
  const addrs = (Array.isArray((row as { libp2p_multiaddr?: unknown })?.libp2p_multiaddr) ? ((row as { libp2p_multiaddr: unknown[] }).libp2p_multiaddr) : [])
    .map(String).filter((a) => a.length > 0)
  if (addrs.length === 0) return []
  const dest = destinationPeer(addrs[0]!)
  if (!dest) return [addrs[0]!]
  const sameDest = live.map(String).filter((a) => a.includes('/p2p-circuit/') && destinationPeer(a) === dest)
  const ownRest = addrs.slice(1).filter((a) => destinationPeer(a) === dest)
  return [...new Set([addrs[0]!, ...sameDest, ...ownRest])].slice(0, 6) }
export const HOP_STATUS: Readonly<Record<number, string>> = {
  0: 'UNUSED', 100: 'OK', 200: 'RESERVATION_REFUSED', 201: 'RESOURCE_LIMIT_EXCEEDED', 202: 'PERMISSION_DENIED',
  203: 'CONNECTION_FAILED', 204: 'NO_RESERVATION', 400: 'MALFORMED_MESSAGE', 401: 'UNEXPECTED_MESSAGE', }
export const HOP_RESERVE_FRAME = Uint8Array.of(0x02, 0x08, 0x00)
const varint = (b: Uint8Array, p: number): [number, number] | null => {
  let v = 0n, shift = 0n
  for (let i = p; i < b.length && i < p + 10; i++) {
    v |= BigInt(b[i]! & 0x7f) << shift
    if ((b[i]! & 0x80) === 0) return [Number(v), i + 1]
    shift += 7n }
  return null }
export function hopFrameFrom(acc: Uint8Array): Uint8Array | null {
  const h = varint(acc, 0)
  if (!h) return null
  const [len, at] = h
  return acc.length >= at + len ? acc.subarray(at, at + len) : null }
export function decodeHopStatus(b: Uint8Array): { type?: number; status?: number; expire?: number } {
  const out: { type?: number; status?: number; expire?: number } = {}
  for (let p = 0; p < b.length; ) {
    const k = varint(b, p)
    if (!k) break
    const [key, q] = k
    const field = key >>> 3, wire = key & 7
    if (wire === 0) {
      const v = varint(b, q)
      if (!v) break
      if (field === 1) out.type = v[0]
      if (field === 5) out.status = v[0]
      p = v[1]
    } else if (wire === 2) {
      const l = varint(b, q)
      if (!l) break
      const body = b.subarray(l[1], l[1] + l[0])
      if (field === 3) {
        for (let r = 0; r < body.length; ) {
          const rk = varint(body, r)
          if (!rk) break
          if ((rk[0] & 7) === 0) { const v = varint(body, rk[1]); if (!v) break; if (rk[0] >>> 3 === 1) out.expire = v[0]; r = v[1] }
          else if ((rk[0] & 7) === 2) { const rl = varint(body, rk[1]); if (!rl) break; r = rl[1] + rl[0] }
          else break } }
      p = l[1] + l[0]
    } else break }
  return out }
export const reservationProbeMs = (policy: Policy | null): number => {
  const s = policy?.reservation_probe_s
  return 1000 * (typeof s === 'number' && Number.isFinite(s) ? Math.min(3600, Math.max(60, s)) : 600) }
export interface ProbeDeps {
  openHop: () => Promise<{ send: (b: Uint8Array) => unknown; close: (opts?: { signal?: AbortSignal }) => Promise<unknown>; [Symbol.asyncIterator]: () => AsyncIterator<unknown> } | null>
  redial: (why: string) => Promise<unknown>
  log: (line: string) => void
  now?: () => number
  timeoutMs?: number }
export async function probeReservationOnce(d: ProbeDeps): Promise<'held' | 'redialed' | 'no-connection'> {
  const now = d.now ?? (() => Date.now())
  let answer: { status?: number; expire?: number } | null = null
  let why = ''
  let stream: Awaited<ReturnType<ProbeDeps['openHop']>> = null
  const limit = d.timeoutMs ?? 10_000
  try {
    stream = await d.openHop()
    if (!stream) return 'no-connection'
    stream.send(HOP_RESERVE_FRAME)
    const read = (async () => {
      let acc = new Uint8Array(0)
      for await (const chunk of stream as AsyncIterable<unknown>) {
        const c = chunk instanceof Uint8Array ? chunk : (chunk as { subarray: () => Uint8Array }).subarray()
        const next = new Uint8Array(acc.length + c.length); next.set(acc); next.set(c, acc.length); acc = next
        const body = hopFrameFrom(acc)
        if (body) return decodeHopStatus(body) }
      return null
    })()
    let timer: ReturnType<typeof setTimeout> | undefined
    const late = new Promise<'late'>((r) => { timer = setTimeout(() => r('late'), limit) })
    const got = await Promise.race([read, late])
    clearTimeout(timer)
    if (got === 'late') why = `no answer within ${Math.round(limit / 1000)} s`
    else if (!got) why = 'no answer'
    else answer = got
  } catch (e) {
    why = 'stream error: ' + String((e as Error)?.message ?? e).replace(/[^A-Za-z0-9 _.:-]/g, '?').slice(0, 80)
  } finally { if (stream) await stream.close({ signal: AbortSignal.timeout(limit) }).catch(() => {}) }
  if (answer?.status === 100) {
    const left = answer.expire ? Math.max(0, Math.round(answer.expire - now() / 1000)) : null
    d.log(`[federation] reservation probe: the relay granted a reservation (new or refreshed${left === null ? '' : `; expires in ${left} s`})`)
    return 'held' }
  const said = why || `status ${HOP_STATUS[answer?.status ?? -1] ?? String(answer?.status)}`
  d.log(`[federation] reservation probe: the relay answered ${said}; re-dialing for a fresh reservation`)
  await d.redial('reservation probe: ' + said).catch(() => {})
  return 'redialed' }
export interface ProbeScheduleDeps {
  connected: () => boolean
  probe: () => Promise<unknown>
  paceMs: () => number
  log: (line: string) => void
  sleep?: (ms: number) => Promise<unknown>
  pollMs?: number
  firstWaitMs?: number
  stop?: () => boolean }
export async function runReservationProbes(d: ProbeScheduleDeps): Promise<void> {
  const sleep = d.sleep ?? ((ms: number) => new Promise((r) => setTimeout(r, ms)))
  const poll = d.pollMs ?? 1_000
  const first = d.firstWaitMs ?? 120_000
  let waiting = true
  let quiet = false
  let unsaid = 0
  const said = (what: string, e: unknown) => {
    if (quiet) { unsaid++; return }
    d.log(`[federation] reservation probe schedule: ${what} threw (${
      String((e as Error)?.message ?? e).replace(/[^A-Za-z0-9 _.:-]/g, '?').slice(0, 80)}); asked again next time`)
  }
  const isUp = (): boolean => { try { return d.connected() } catch (e) { said('the relay connection check', e); quiet = quiet || waiting; return false } }
  const pace = (): number => { try { return d.paceMs() } catch (e) { said('the pace', e); return reservationProbeMs(null) } }
  const probe = async (): Promise<void> => { try { await d.probe() } catch (e) { said('the probe', e) } }
  let waited = 0
  while (!isUp() && waited < first) {
    if (d.stop?.()) return
    await sleep(poll)
    waited += poll }
  const up = isUp()
  waiting = false
  quiet = false
  if (unsaid > 0) d.log(`[federation] reservation probe schedule: the relay connection check threw ${unsaid} more time(s) in the first wait`)
  if (up) await probe()
  else d.log(`[federation] reservation probe: no relay connection within ${Math.round(first / 1000)} s of start; the paced probe asks once one is up`)
  while (!d.stop?.()) {
    await sleep(pace())
    await probe() } }
export const OBO_TTL_SECONDS = 30
export const OBO_REUSE_MARGIN_MS = 10_000
const UNSUFFIXED_WRITE_SHAPES: readonly string[] = ['impulseSignatureConcept']
export const writesShape = (shape: unknown): boolean => typeof shape !== 'string' || shape === '' || shape.endsWith('_write') || UNSUFFIXED_WRITE_SHAPES.includes(shape)
export function oboAudience(address: string, pointer: unknown): Audience | null {
  const node = destinationPeer(address)
  const type = pointer && typeof pointer === 'object' ? (pointer as Record<string, unknown>).type : undefined
  const shape = typeof type === 'string' ? type : ''
  return node && shape ? { node, shape } : null }
export type Mint = (callerKey: string, audience: Audience) => Promise<string | null>
export interface MinterOptions { identityUrl: () => string; actorKey: () => string; fetchImpl: Fetch; timeoutMs?: number; log?: (line: string) => void; now?: () => number }
export function makeOboMinter(o: MinterOptions): Mint {
  const now = o.now ?? (() => Date.now())
  const minted = keeper<{ token: string; until?: number }>(now)
  const said = new Map<string, number>()
  const refused = (status: string, audience: Audience): null => {
    const t = now()
    const last = said.get(status)
    if (o.log && (last === undefined || t - last >= 60_000)) {
      said.set(status, t)
      o.log(`[fed-egress] obo mint refused status=${status} shape=${audience.shape.replace(/[^A-Za-z0-9_.:-]/g, '?').slice(0, 64)} peer=…${audience.node.slice(-8)}`)
    }
    return null }
  return async (callerKey: string, audience: Audience): Promise<string | null> => {
    const base = o.identityUrl().replace(/\/$/, '')
    const actor = o.actorKey()
    if (!callerKey) return null
    if (!base || !actor) return refused('no_identity', audience)
    const mint = async (): Promise<Verdict<{ token: string; until?: number }>> => {
      try {
        const r = await o.fetchImpl(base + '/v1/auth/on-behalf-of', {
          method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'ApiKey ' + actor },
          body: JSON.stringify({ caller: 'ApiKey ' + callerKey, audience, ttl_seconds: OBO_TTL_SECONDS }), signal: AbortSignal.timeout(o.timeoutMs ?? 5_000), })
        if (!r.ok) {
          refused(String(r.status), audience)
          return r.status === 401 || r.status === 403 ? { no: true } : { transient: true } }
        const data = ((await r.json().catch(() => null)) as { data?: { token?: unknown; expires_at?: unknown } } | null)?.data
        const token = data?.token
        if (typeof token !== 'string' || !token || token === callerKey) { refused('no_token', audience); return { no: true } }
        const expires = Date.parse(String(data?.expires_at ?? ''))
        return { yes: { token, ...(Number.isFinite(expires) ? { until: expires - OBO_REUSE_MARGIN_MS } : {}) } }
      } catch { refused('unreachable', audience); return { transient: true } } }
    const key = createHash('sha256').update(callerKey).digest('hex') + '\n' + audience.node + '\n' + audience.shape
    const v = await minted(key, mint, { keepYes: true, yesUntil: (m) => m.until, fresh: writesShape(audience.shape) })
    return 'yes' in v ? v.yes.token : null } }
export function pointerForDial(pointer: unknown, obo: string | null): Record<string, unknown> {
  const { pointer: out } = stripCredentials(pointer)
  return obo ? { ...out, _fedAuth: 'Bearer ' + obo } : out }
export function withoutFedAuth(pointer: unknown): Record<string, unknown> {
  const src = pointer && typeof pointer === 'object' ? (pointer as Record<string, unknown>) : {}
  const { _fedAuth: _drop, ...rest } = src
  return rest }
export function callerKeyFromHeader(h: string | null): string | null {
  const m = /^ApiKey\s+(\S+)\s*$/i.exec(String(h ?? ''))
  return m ? m[1]! : null }
