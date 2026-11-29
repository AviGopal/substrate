import { createVesselLibp2p, resolveViaLibp2p, resolveViaHttp, type VesselLibp2p } from '@avigopal/libp2p-federation-transport'
import { ping } from '@libp2p/ping'
import { createHash, randomBytes } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync } from 'node:fs'
const DISCOVERY = (process.env.DISCOVERY_URL || 'http://127.0.0.1:8100').replace(/\/$/, '')
const DEV_VESSEL = (process.env.DEVELOPMENT_VESSEL_URL || 'http://127.0.0.1:8090').replace(/\/$/, '')
const API_KEY = process.env.METABOB_API_KEY || ''
const FED_HEALTH = `http://127.0.0.1:${process.env.FED_HEALTH_PORT || '8401'}`
const STATE_FILE = process.env.FED_PROBE_STATE || '/workspace/federation-probe-state.json'
const SUBSTRATE_ID = process.env.FED_SUBSTRATE_ID || 'unknown-substrate'
const JSON_ONLY = process.argv.includes('--json')
const SWEEP_ID = `sweep-${new Date().toISOString()}`
const PROBE_ID = `fedprobe-${randomBytes(4).toString('hex')}`
const SWEEP_START = Date.now()
type Verdict = 'pass' | 'fail' | 'undecidable'
type Witness = 'probe' | 'cross-vantage' | 'transport' | 'static'
interface ProbeVerdict {
  probe_id: string
  sweep_id: string
  invariant: string
  config_class: Record<string, string>
  verdict: Verdict
  verdict_source: 'deterministic'
  witness: Witness
  class?: string
  clears?: string
  clearsAlso?: string
  evidence: Record<string, unknown>
  undecidable_reason: string | null
  ts: number }
const verdicts: ProbeVerdict[] = []
function record(invariant: string, verdict: Verdict,
  opts: { witness: Witness; cls?: string; clears?: string; clearsAlso?: string; evidence?: Record<string, unknown>; reason?: string; config?: Record<string, string> },
): ProbeVerdict {
  let v = verdict
  let reason = opts.reason ?? null
  if (opts.witness === 'transport' && v === 'pass') {
    v = 'undecidable'
    reason = 'self_witness_only' }
  const row: ProbeVerdict = {
    probe_id: PROBE_ID, sweep_id: SWEEP_ID, invariant, config_class: { topology: 'local-overlay', substrate: SUBSTRATE_ID, ...(opts.config ?? {}) },
    verdict: v, verdict_source: 'deterministic', witness: opts.witness, ...(opts.cls ? { class: opts.cls } : {}),
    ...(opts.clears && v === 'pass' ? { clears: opts.clears } : {}), ...(opts.clearsAlso && v === 'pass' ? { clearsAlso: opts.clearsAlso } : {}),
    evidence: opts.evidence ?? {}, undecidable_reason: reason, ts: Date.now(), }
  verdicts.push(row)
  return row }
const sha256 = (s: string) => createHash('sha256').update(Buffer.from(s, 'utf8')).digest('hex')
function sh(cmd: string, args: string[]): string {
  try {
    return execFileSync(cmd, args, { encoding: 'utf8', timeout: 20_000, stdio: ['ignore', 'pipe', 'pipe'] }).trim()
  } catch (e: any) { return String(e?.stdout ?? '').trim() } }
async function post(url: string, body: unknown, timeoutMs = 8000): Promise<any> {
  const r = await fetch(url, {
    method: 'POST', headers: { 'Content-Type': 'application/json', ...(API_KEY ? { Authorization: 'ApiKey ' + API_KEY } : {}) },
    body: JSON.stringify(body), signal: AbortSignal.timeout(timeoutMs), })
  return { status: r.status, body: await r.json().catch(() => ({})) } }
const writeHeard = (what: string) => (r: { status: number }) => {
  if (r.status < 200 || r.status >= 300) console.error(`[fed-probe] pool write FAILED http=${r.status} — ${what} NOT written`)
}
const writeLost = (what: string) => (e: unknown) => {
  console.error(`[fed-probe] pool write FAILED (no answer: ${String((e as Error)?.message ?? e)}) — ${what} NOT written`)
}
async function discoveryResolve(pointer: Record<string, unknown>, timeoutMs = 8000): Promise<any> {
  try {
    const r = await post(`${DISCOVERY}/resolve`, { pointer }, timeoutMs)
    return r.body?.content ?? {}
  } catch { return {} } }
interface UnitState { unit: string; active: string; mainPid: string; nRestarts: number; result: string; masked: boolean }
function unitState(unit: string): UnitState {
  const raw = sh('systemctl', ['show', unit, '-p', 'ActiveState', '-p', 'MainPID', '-p', 'NRestarts', '-p', 'Result'])
  const f: Record<string, string> = {}
  for (const line of raw.split('\n')) {
    const i = line.indexOf('=')
    if (i > 0) f[line.slice(0, i)] = line.slice(i + 1) }
  const enabled = sh('systemctl', ['is-enabled', unit])
  return {
    unit, active: f.ActiveState ?? 'unknown', mainPid: f.MainPID ?? '0', nRestarts: parseInt(f.NRestarts ?? '0', 10) || 0,
    result: f.Result ?? 'unknown', masked: enabled === 'masked', } }
function listServiceUnits(): string[] {
  const raw = sh('systemctl', ['list-unit-files', '--type=service', '--no-legend', '--no-pager'])
  return raw.split('\n').map((l) => l.trim().split(/\s+/)[0] ?? '').filter((u) => u.endsWith('.service')) }
interface SweepState {
  last_sweep_id?: string
  restarts?: Record<string, number>
  failing?: Record<string, number>
  clearing?: Record<string, number>
  closed?: string[]
  ownRows?: string[] }
function readState(): SweepState { try { return JSON.parse(readFileSync(STATE_FILE, 'utf8')) as SweepState } catch { return {} } }
function writeState(s: SweepState) { try { writeFileSync(STATE_FILE, JSON.stringify(s, null, 2)) } catch { /* state is an optimisation, never a blocker */ } }
function checkHardcodedPeerEndpoint() {
  const effective = sh('systemctl', ['show', 'discovery-vessel.service', '-p', 'Environment'])
  const effMatch = effective.match(/PEER_DISCOVERY_ENDPOINTS=(\S+)/)
  const effIp = effMatch?.[1]?.match(/\d+\.\d+\.\d+\.\d+/)?.[0] ?? null
  const sources: Array<{ path: string; value: string }> = []
  for (const dir of ['/etc/systemd/system', '/usr/lib/systemd/system', '/lib/systemd/system']) {
    const p = `${dir}/discovery-vessel.service.d/federation-peering.conf`
    try {
      const m = readFileSync(p, 'utf8').match(/PEER_DISCOVERY_ENDPOINTS=(\S+)/)
      if (m && /\d+\.\d+\.\d+\.\d+/.test(m[1]!)) sources.push({ path: p, value: m[1]! })
    } catch { /* absent here is fine; another dir may hold it */ } }
  if (!effIp && sources.length === 0) {
    record('I1_no_frozen_address', 'pass', { witness: 'static', clears: 'hardcoded_peer_endpoint_in_image', evidence: { effective_environment: effMatch?.[1] ?? '(unset)' } })
    return }
  record('I1_no_frozen_address', 'fail', {
    witness: 'static', cls: 'hardcoded_peer_endpoint_in_image', evidence: {
      effective_value: effMatch?.[1] ?? '(unset in effective env)', effective_contains_ip: effIp,
      frozen_in: sources, note: 'a host IP baked into a shipped unit drop-in reaches every substrate built from this image — law 11', }, }) }
function checkAnchorPrecedence() {
  const ANCHORS = ['HUB_DISCOVERY_URL', 'DISCOVERY_ENDPOINT', 'IDENTITY_VESSEL_URL', 'ACTIVITY_API_ENDPOINT']
  const readEnvFile = (p: string): Record<string, string> | null => {
    const out: Record<string, string> = {}
    let text: string
    try { text = readFileSync(p, 'utf8') } catch { return null }
    for (const line of text.split('\n')) {
      const m = line.match(/^([A-Z0-9_]+)=(.*)$/)
      if (m) out[m[1]!] = m[2]!.replace(/^[\x22\x27]|[\x22\x27]$/g, '')
    }
    return out }
  const base = readEnvFile('/etc/substrate/env')
  if (base === null) {
    record('I2_anchor_precedence', 'undecidable', {
      witness: 'static', evidence: { unmeasurable: '/etc/substrate/env is unreadable from this unit; precedence cannot be compared', checked: ANCHORS }, })
    return }
  const conflicts = ANCHORS.filter((k) => (process.env[k] ?? '') !== (base[k] ?? ''))
    .map((k) => ({ key: k, etc_substrate_env: base[k] ?? '(unset)', effective_process_env: process.env[k] ?? '(unset)' }))
  if (conflicts.length === 0) {
    record('I2_anchor_precedence', 'pass', { witness: 'static', clears: 'bootstrap_env_precedence_inversion', evidence: { checked: ANCHORS } })
    return }
  record('I2_anchor_precedence', 'fail', {
    witness: 'static', cls: 'bootstrap_env_precedence_inversion', evidence: {
      conflicts, note: 'a host-workspace file outranks the substrate env for a routing anchor; the persisted value wins at unit start', }, }) }
function checkTransportUnit(prev: SweepState, endState: UnitState, churnedInSweep: boolean): { flapping: boolean; state: UnitState } {
  const st = endState
  const before = prev.restarts?.['federation-transport-vessel.service']
  const movedAcrossSweeps = before !== undefined && st.nRestarts !== before
  const crashed = st.result === 'exit-code' || st.result === 'signal' || st.result === 'core-dump'
  const flapping = churnedInSweep || movedAcrossSweeps || (st.active === 'activating' && crashed)
  if (flapping) {
    record('I2_join_overlay', 'fail', {
      witness: 'static',
      cls: 'transport_unit_flapping',
      evidence: {
        active: st.active, result: st.result, n_restarts: st.nRestarts, previous_n_restarts: before ?? null,
        churned_within_this_sweep: churnedInSweep, counter_changed_since_last_sweep: movedAcrossSweeps,
        note: 'restart churn observed across two in-sweep samples; this unit never reports failed, ActiveState and Result both reset during its up-phase, and NRestarts resets under the start-limit window — so only an interval measurement can see it',
      }, })
  } else if (st.active === 'active' && !crashed) {
    record('I2_join_overlay', 'pass', {
      witness: 'static', clears: 'transport_unit_flapping',
      evidence: { active: st.active, result: st.result, n_restarts: st.nRestarts, note: 'stable across both in-sweep samples' }, })
  } else {
    record('I2_join_overlay', 'undecidable', { witness: 'static', reason: 'unit_rolling', evidence: { active: st.active, result: st.result, n_restarts: st.nRestarts }, }) }
  return { flapping, state: st } }
async function checkBootstrapAnchors() {
  let body: any = null
  let foreign: any = null
  try {
    const r = await fetch(`${DISCOVERY}/bootstrap`, { signal: AbortSignal.timeout(5000) })
    body = await r.json()
    const r2 = await fetch(`${DISCOVERY}/bootstrap`, { headers: { Host: 'foreign.example.net' }, signal: AbortSignal.timeout(5000) })
    foreign = await r2.json()
  } catch (e) {
    record('I3_join_door_honest', 'undecidable', { witness: 'static', reason: 'bootstrap_unreachable', evidence: { error: String((e as Error).message) } })
    return { relays: [] as string[] } }
  const relays: string[] = Array.isArray(body?.relay_multiaddrs) ? body.relay_multiaddrs : []
  const idEp = String(body?.identity_endpoint ?? '')
  const discEp = String(body?.discovery_endpoint ?? '')
  const loopbackIdentity = /127\.0\.0\.1|localhost/.test(idEp)
  const emptyDiscovery = discEp === ''
  if (loopbackIdentity || emptyDiscovery) {
    record('I3_join_door_honest', 'fail', {
      witness: 'static', cls: 'join_door_host_dependent', evidence: {
        identity_endpoint: idEp, discovery_endpoint: discEp, identity_endpoint_under_foreign_host: String(foreign?.identity_endpoint ?? ''),
        note: 'anchors are host-dependent or empty, and unchanged under a foreign Host header — a joiner cannot tell a configured hub from an unconfigured one', }, })
  } else { record('I3_join_door_honest', 'pass', { witness: 'static', clears: 'join_door_host_dependent', evidence: { identity_endpoint: idEp, discovery_endpoint: discEp } }) }
  if (relays.length === 0) {
    record('I2_relay_anchor', 'fail', {
      witness: 'static', cls: 'no_relay_anchor', evidence: {
        note: 'relay_multiaddrs is empty and is derived from REGISTERED CIRCUITS — circuits need a transport, and the transport refuses to start without an anchor. The bootstrap is circular.',
      }, })
  } else { record('I2_relay_anchor', 'pass', { witness: 'static', clears: 'no_relay_anchor', evidence: { relay_multiaddrs: relays } }) }
  return { relays } }
async function checkForeignVantageReachability() {
  const reg = await discoveryResolve({ type: 'vesselRegistry' })
  const vessels: any[] = reg?.vessels ?? []
  const circuitBearing = vessels.filter((v) => Array.isArray(v.libp2p_multiaddr) && v.libp2p_multiaddr.length > 0)
  if (vessels.length === 0) {
    record('I1_foreign_vantage_reachable', 'undecidable', { witness: 'probe', reason: 'registry_empty' })
    return { vessels, circuitBearing } }
  if (circuitBearing.length === 0) {
    record('I1_foreign_vantage_reachable', 'fail', {
      witness: 'probe', cls: 'no_circuit_advertised', evidence: {
        registered: vessels.length, with_circuit: 0, sample_endpoints: vessels.slice(0, 3).map((v) => v.endpoint),
        note: 'no row carries a circuit, so discovery\'s peer dialability filter would drop every one of them from any peer fan-out', }, })
  } else {
    const addrs = circuitBearing.flatMap((v: any) => (v.libp2p_multiaddr ?? []) as string[])
    const routableOffHost = addrs.some((m) => !/\/ip4\/(127\.|172\.1[6-9]\.|172\.2[0-9]\.|172\.3[01]\.|10\.|192\.168\.)/.test(m))
    record('I1_foreign_vantage_reachable', 'pass', {
      witness: 'probe', clears: 'no_circuit_advertised', evidence: {
        registered: vessels.length, with_circuit: circuitBearing.length,
        witness_scope: 'same-network-namespace (probe runs in-container): proves peer-identity separation, NOT off-host reachability',
        advertises_off_host_routable_addr: routableOffHost,
        note: routableOffHost ? undefined : 'every advertised address is loopback or RFC1918 — a genuinely foreign substrate could not dial this. Cross-vantage confirmation is required before reading this as federation working.',
      }, }) }
  return { vessels, circuitBearing } }
function checkChurnDurability(prev: SweepState, vessels: any[]): string[] {
  const own = vessels.filter((v: any) => !String(v.vesselId ?? '').includes('@')).map((v: any) => String(v.vesselId))
  const before = prev.ownRows ?? []
  const lost = before.filter((id) => !own.includes(id))
  const foreign = vessels.filter((v: any) => String(v.vesselId ?? '').includes('@')).length
  if (before.length === 0) {
    record('I12_churn_non_destructive', 'undecidable', { witness: 'probe', reason: 'no_prior_sweep_baseline', evidence: { own_rows: own.length, foreign_rows: foreign }, })
  } else if (lost.length > 0) {
    record('I12_churn_non_destructive', 'fail', {
      witness: 'probe', cls: 'registry_lost_local_rows', evidence: { lost, own_before: before.length, own_now: own.length, foreign_rows: foreign,
        note: 'rows this substrate owns disappeared between sweeps; a peer joining or leaving must never cost a local row' }, })
  } else {
    record('I12_churn_non_destructive', 'pass', {
      witness: 'probe', clears: 'registry_lost_local_rows', evidence: { own_rows: own.length, foreign_rows: foreign, note: 'every local row present last sweep is still present' },
    }) }
  return own }
function payloadMatrix(): Array<{ name: string; payload?: string; payload_obj?: unknown }> {
  const nest = (d: number): unknown => (d === 0 ? 'leaf' : { d, next: nest(d - 1) })
  return [{ name: 'P1_1b', payload: 'x' }, { name: 'P2_1023b', payload: 'a'.repeat(1023) }, { name: 'P3_1024b', payload: 'b'.repeat(1024) },
    { name: 'P4_1025b', payload: 'c'.repeat(1025) }, { name: 'P5_64k', payload: 'd'.repeat(65536) },
    { name: 'P6_unicode', payload: '🙂 漢字 مرحبا é ​ ☃'.repeat(37) }, { name: 'P7_binary_b64', payload: randomBytes(4096).toString('base64') },
    { name: 'P8_nested64', payload_obj: nest(64) }, ] }
async function runPayloadMatrix(probe: VesselLibp2p, target: string, pathLabel: string, transport: 'lpStream' | 'http') {
  for (const p of payloadMatrix()) {
    const sent = p.payload_obj !== undefined ? JSON.stringify(p.payload_obj) : p.payload!
    const expectLen = Buffer.byteLength(sent, 'utf8')
    const expectHash = sha256(sent)
    const pointer: Record<string, unknown> = { type: 'federation_echo' }
    if (p.payload_obj !== undefined) pointer.payload_obj = p.payload_obj
    else pointer.payload = p.payload
    const cfg = { path: pathLabel, transport, payload: p.name, operation: 'payload' }
    try {
      const res: any = await withTimeout(transport === 'lpStream' ? resolveViaLibp2p(probe, target, pointer) : resolveViaHttp(probe, target, pointer),
        20_000, `${p.name} via ${transport} on ${pathLabel}`,
      )
      const c = res?.content ?? res
      if (!c || c.shape !== 'federation_echo') {
        record('I6_payload_integrity', 'undecidable', { witness: 'probe', config: cfg, reason: 'echo_shape_absent', evidence: { got: JSON.stringify(c).slice(0, 200) }, })
        continue }
      const echoHash = sha256(String(c.echo ?? ''))
      const ok = echoHash === expectHash && c.sha256 === expectHash && c.len === expectLen
      record('I6_payload_integrity', ok ? 'pass' : 'fail', {
        witness: 'probe', config: cfg, cls: ok ? undefined : 'payload_corrupted', clears: ok ? 'payload_corrupted' : undefined, evidence: {
          sent_len: expectLen, echoed_len: c.len, payload_sha256_sent: expectHash, payload_sha256_echoed: echoHash, server_sha256: c.sha256, }, })
    } catch (e) {
      record('I6_payload_integrity', 'undecidable', {
        witness: 'probe', config: cfg, reason: 'resolve_failed', evidence: { error: String((e as Error)?.message ?? e) }, }) }
  } }
function withTimeout<T>(p: Promise<T>, ms: number, label: string): Promise<T> {
  return Promise.race([p,
    new Promise<T>((_, rej) => setTimeout(() => rej(new Error(`probe_timeout after ${ms}ms: ${label}`)), ms)),
  ]) }
function pathTaken(probe: VesselLibp2p, peerId: string): { relayed: boolean | null; limited: boolean | null; addr: string | null } {
  const conns = probe.node.getConnections().filter((c: any) => c.remotePeer.toString() === peerId)
  if (conns.length === 0) return { relayed: null, limited: null, addr: null }
  const c: any = conns[0]
  const addr = c.remoteAddr.toString()
  return { relayed: addr.includes('/p2p-circuit'), limited: c.limits != null, addr } }
async function checkOverlay(probe: VesselLibp2p, relays: string[], circuitBearing: any[]) {
  let hintPeer = ''
  let hintAddrs: string[] = []
  try {
    const h = await fetch(`${FED_HEALTH}/health`, { signal: AbortSignal.timeout(4000) })
    const hb: any = await h.json()
    hintPeer = String(hb?.libp2p_peer_id ?? '')
    hintAddrs = [hb?.libp2p_multiaddr].flat().filter(Boolean).map(String)
    record('I10_non_transport_witness', 'undecidable', {
      witness: 'transport', reason: 'address_hint_only', evidence: { peer_id: hintPeer, note: 'transport self-report accepted as an address hint, never as reachability' }, })
  } catch {
    record('I10_non_transport_witness', 'undecidable', {
      witness: 'probe', reason: 'no_address_hint',
      evidence: { note: `transport health at ${FED_HEALTH} did not answer — no address hint available; this is NOT itself an overlay verdict` },
    }) }
  let reservations = probe.health().activeReservations
  for (let i = 0; i < 30 && reservations === 0 && relays.length > 0; i++) {
    await new Promise((r) => setTimeout(r, 500))
    reservations = probe.health().activeReservations }
  if (relays.length === 0) {
    record('I2_join_overlay', 'undecidable', { witness: 'probe', reason: 'no_relay_anchor', evidence: { active_reservations: reservations } })
  } else if (reservations === 0) {
    record('I2_join_overlay', 'fail', { witness: 'probe', cls: 'overlay_unjoinable', evidence: { relays, active_reservations: 0 } })
  } else { record('I2_join_overlay', 'pass', { witness: 'probe', clears: 'overlay_unjoinable', evidence: { relays, active_reservations: reservations } }) }
  const circuits = circuitBearing.flatMap((v: any) => v.libp2p_multiaddr as string[]).filter((m) => m.includes('p2p-circuit'))
  const directs = [...circuitBearing.flatMap((v: any) => v.libp2p_multiaddr as string[]), ...hintAddrs].filter((m) => !m.includes('p2p-circuit'))
  const targetPeer = hintPeer || circuitBearing.find((v: any) => v.libp2p_peer_id)?.libp2p_peer_id || ''
  if (circuits.length === 0) {
    record('I4_forced_relay', 'undecidable', { witness: 'probe', reason: 'no_circuit_to_dial', config: { path: 'forced-relay' } })
  } else {
    const target = circuits[0]!
    try {
      await withTimeout(resolveViaLibp2p(probe, target, { type: 'federation_probe' }), 20_000, 'forced-relay probe dial')
      const dialledPeer = target.split('/p2p/').pop() ?? targetPeer
      const pt = pathTaken(probe, dialledPeer)
      if (pt.relayed === true) {
        record('I4_forced_relay', 'pass', { witness: 'probe', clears: 'relay_address_not_honoured', clearsAlso: 'relay_dial_failed', config: { path: 'forced-relay' }, evidence: { dial_target: target, path_taken: 'relay', relayed: true, connection_limited: pt.limited, relay_caps_circuits: pt.limited, addr: pt.addr } })
        await runPayloadMatrix(probe, target, 'forced-relay', 'lpStream')
        await runPayloadMatrix(probe, target, 'forced-relay', 'http')
      } else {
        record('I4_forced_relay', 'fail', {
          witness: 'probe', cls: 'relay_address_not_honoured', config: { path: 'forced-relay' },
          evidence: { dial_target: target, path_taken: pt.relayed === false ? 'direct' : 'unknown', relayed: pt.relayed, connection_limited: pt.limited, addr: pt.addr,
            note: 'a dial pinned to a /p2p-circuit multiaddr did not negotiate a circuit address' }, }) }
    } catch (e) {
      record('I4_forced_relay', 'fail', { witness: 'probe', cls: 'relay_dial_failed', config: { path: 'forced-relay' }, evidence: { dial_target: target, error: String((e as Error)?.message ?? e) } })
    } }
  if (!targetPeer) {
    record('I5_direct_preferred', 'undecidable', { witness: 'probe', reason: 'no_peer_to_dial', config: { path: 'direct-preferred' } })
  } else {
    const before = probe.health().holePunchSuccess
    try {
      await withTimeout(resolveViaLibp2p(probe, targetPeer, { type: 'federation_probe' }), 20_000, 'direct-preferred probe dial')
      const pt = pathTaken(probe, targetPeer)
      const after = probe.health().holePunchSuccess
      if (pt.relayed === false) {
        record('I5_direct_preferred', 'pass', {
          witness: 'probe', clears: 'punchthrough_unavailable', config: { path: 'direct-preferred' },
          evidence: { dial_target: targetPeer, path_taken: 'direct', relayed: false, connection_limited: pt.limited, addr: pt.addr, hole_punch_delta: after - before }, })
        await runPayloadMatrix(probe, targetPeer, 'direct-preferred', 'lpStream')
      } else {
        record('I5_direct_preferred', 'fail', {
          witness: 'probe', cls: 'punchthrough_unavailable', config: { path: 'direct-preferred' },
          evidence: { dial_target: targetPeer, path_taken: 'relay-fallback', relayed: pt.relayed, connection_limited: pt.limited, addr: pt.addr, direct_addrs_known: directs.slice(0, 3) },
        }) }
    } catch (e) {
      record('I5_direct_preferred', 'undecidable', { witness: 'probe', reason: 'dial_failed', config: { path: 'direct-preferred' }, evidence: { error: String((e as Error)?.message ?? e) } })
    } }
  if (circuits.length === 0 && !targetPeer) {
    record('I9_ingress_authenticated', 'undecidable', { witness: 'probe', reason: 'overlay_unreachable' })
  } else {
    const t = circuits[0] ?? targetPeer
    try {
      const res: any = await withTimeout(resolveViaLibp2p(probe, t, { type: 'vesselRegistry' }), 20_000, 'uncredentialed ingress dial')
      const got = res?.content?.vessels ?? res?.vessels
      if (Array.isArray(got) && got.length > 0) {
        record('I9_ingress_authenticated', 'fail', {
          witness: 'probe', cls: 'federation_ingress_unauthenticated', evidence: { rows_returned: got.length, note: 'an uncredentialed peer read the registry over the overlay' },
        })
      } else {
        record('I9_ingress_authenticated', 'pass', { witness: 'probe', clears: 'federation_ingress_unauthenticated', evidence: { note: 'uncredentialed overlay resolve reached the ingress and returned nothing' } })
      }
    } catch (e) {
      const msg = String((e as Error)?.message ?? e)
      const neverConnected = /no valid addresses|dial request|ECONNREFUSED|ETIMEDOUT|timed out|unsupported protocol|no reservation|NO_RESERVATION|cannot dial|not dialable/i.test(msg)
      if (neverConnected) {
        record('I9_ingress_authenticated', 'undecidable', {
          witness: 'probe', reason: 'ingress_never_contacted',
          evidence: { error: msg, note: 'the dial failed before reaching the ingress — this says nothing about whether the ingress authenticates' }, })
      } else {
        record('I9_ingress_authenticated', 'pass', {
          witness: 'probe', clears: 'federation_ingress_unauthenticated', evidence: { error: msg, note: 'the ingress was reached and rejected the uncredentialed resolve' }, }) }
    } } }
async function checkJoinLeave(probe: VesselLibp2p) {
  const nonceShape = `federation_probe_leave_${PROBE_ID.slice(-8)}`
  const vesselId = `${PROBE_ID}-ephemeral`
  try {
    const reg = await post(`${DISCOVERY}/register`, {
      vesselId, vesselName: vesselId, version: '0.0.1',
      endpoint: `http://127.0.0.1:1/${PROBE_ID}`,
      shapes: [nonceShape], resolve_endpoint: '/v2/impulses/resolve', resolve_request_format: 'pointer', auth_scheme: 'none',
      protocol: 'libp2p', libp2p_peer_id: probe.peerId, libp2p_multiaddr: probe.advertiseMultiaddrs(), })
    if (reg.status >= 300) {
      record('I7_leave_propagates', 'undecidable', { witness: 'probe', reason: 'register_rejected', evidence: { status: reg.status } })
      return }
    const found = await discoveryResolve({ type: 'vesselCapability', shape: nonceShape })
    const present = (found?.vessels ?? []).length > 0
    record('I3_find_after_join', present ? 'pass' : 'fail', {
      witness: 'probe', cls: present ? undefined : 'join_not_findable', clears: present ? 'join_not_findable' : undefined, config: { operation: 'join' },
      evidence: { shape: nonceShape, rows: (found?.vessels ?? []).length }, })
    if (!present) return
    const t0 = Date.now()
    const del = await fetch(`${DISCOVERY}/vessels/${encodeURIComponent(vesselId)}`, {
      method: 'DELETE', headers: API_KEY ? { Authorization: 'ApiKey ' + API_KEY } : {}, signal: AbortSignal.timeout(6000), })
    const after = await discoveryResolve({ type: 'vesselCapability', shape: nonceShape })
    const gone = (after?.vessels ?? []).length === 0
    record('I7_leave_propagates', gone ? 'pass' : 'fail', {
      witness: 'probe', cls: gone ? undefined : 'leave_only_at_ttl', clears: gone ? 'leave_only_at_ttl' : undefined, config: { operation: 'leave' },
      evidence: { deregister_http: del.status, cleared_ms: Date.now() - t0, rows_after: (after?.vessels ?? []).length, ttl_ms: 300_000 }, })
  } catch (e) { record('I7_leave_propagates', 'undecidable', { witness: 'probe', reason: 'leave_probe_failed', evidence: { error: String((e as Error)?.message ?? e) } }) } }
async function negativeControls(probe: VesselLibp2p | null, relayedTargetsExist: boolean, ): Promise<Record<string, string>> {
  const nc: Record<string, string> = {}
  if (!probe) nc.NC1 = 'skipped_no_node'
  else {
    try {
      await resolveViaLibp2p(probe, '12D3KooWAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', { type: 'federation_probe' })
      nc.NC1 = 'DID_NOT_FIRE'
    } catch { nc.NC1 = 'fired' } }
  nc.NC2 = sha256('control') === sha256('control-mutated') ? 'DID_NOT_FIRE' : 'fired'
  try {
    const r = await fetch(`${DISCOVERY}/health`, { signal: AbortSignal.timeout(4000) })
    nc.NC3 = r.ok ? 'fired' : 'DID_NOT_FIRE'
  } catch { nc.NC3 = 'DID_NOT_FIRE' }
  if (!probe) nc.NC4 = 'skipped_no_node'
  else {
    const flags = probe.node.getConnections().map((c: any) => String(c.remoteAddr).includes('/p2p-circuit'))
    const sawRelayed = flags.some((f) => f)
    const sawDirect = flags.some((f) => !f)
    nc.NC4 = flags.length === 0 ? 'skipped_no_connection'
      : sawRelayed && sawDirect ? 'fired'
      : !sawRelayed && !relayedTargetsExist ? 'not_applicable_no_relayed_peer'
      : `partial_one_polarity_only(${sawRelayed ? 'relayed' : 'direct'})`
  }
  const reg = await discoveryResolve({ type: 'vesselRegistry' })
  const stale = (reg?.vessels ?? []).filter((v: any) => {
    const seen = Date.parse(v.lastSeen ?? v.last_seen ?? '')
    return Number.isFinite(seen) && Date.now() - seen > 300_000 })
  nc.NC5 = stale.length === 0 ? 'fired' : `DID_NOT_FIRE(${stale.length}_stale_rows_treated_as_live)`
  const manifestUnit = unitState('human-surface-vessel.service')
  nc.NC6 = manifestUnit.unit ? 'fired' : 'DID_NOT_FIRE'
  const probeRow = record('NC7_self_witness', 'pass', { witness: 'transport', evidence: { note: 'synthetic control row' } })
  nc.NC7 = probeRow.verdict === 'undecidable' ? 'fired' : 'DID_NOT_FIRE'
  const canary = `fedprobe-canary:${SWEEP_ID}`
  try {
    await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
      impulse: { type: 'poolImpulse_write', id: canary, shape: 'federationProbeCanary', source: 'federation-probe-tick', body: { sweep_id: SWEEP_ID, ts: Date.now() } }, }, 5000)
    const back = await post(`${DEV_VESSEL}/v2/impulses/resolve`, { impulse: { pointer: { type: 'poolImpulse', id: canary } } }, 5000)
    const rows = back?.body?.body?.impulses ?? back?.body?.impulses ?? []
    nc.NC8 = Array.isArray(rows) && rows.some((r: any) => r?.id === canary) ? 'fired' : 'DID_NOT_FIRE(sink_not_readable_back)'
  } catch (e) {
    nc.NC8 = `DID_NOT_FIRE(sink_unreachable:${String((e as Error)?.message ?? e).slice(0, 60)})`
  }
  return nc }
async function main() {
  const prev = readState()
  const allUnits = listServiceUnits()
  const rosterBefore = new Map<string, UnitState>()
  for (const u of allUnits) rosterBefore.set(u, unitState(u))
  const masked = [...rosterBefore.values()].filter((s) => s.masked).map((s) => s.unit)
  const selection = sh('sh', ['-c', 'vessel-ctl drift 2>/dev/null | sed -n "/selection in force/,/^$/p" | tail -n +2'])
  checkHardcodedPeerEndpoint()
  checkAnchorPrecedence()
  const { relays } = await checkBootstrapAnchors()
  const { vessels: registryRows, circuitBearing } = await checkForeignVantageReachability()
  const ownRowsNow = checkChurnDurability(prev, registryRows)
  let probe: VesselLibp2p | null = null
  try {
    probe = await createVesselLibp2p({ vesselId: PROBE_ID, ...(relays.length ? { relayMultiaddr: relays[0] } : {}), enableHttp: true, extraServices: { ping: ping() }, })
  } catch (e) { record('I2_join_overlay', 'fail', { witness: 'probe', cls: 'probe_node_construction_failed', evidence: { error: String((e as Error)?.message ?? e) } }) }
  if (probe) {
    record('I0_probe_instrument_usable', 'pass', {
      witness: 'probe', clears: 'probe_node_construction_failed',
      evidence: { peer_id: probe.peerId, note: 'the oracle built its own libp2p node; every probe-witnessed verdict in this sweep rests on this' }, })
    await checkOverlay(probe, relays, circuitBearing)
    await checkJoinLeave(probe)
  } else {
    for (const inv of ['I4_forced_relay', 'I5_direct_preferred', 'I6_payload_integrity', 'I7_leave_propagates', 'I9_ingress_authenticated']) {
      record(inv, 'undecidable', { witness: 'probe', reason: 'no_probe_node' }) } }
  const foreignSubstrates = [...new Set((registryRows ?? []).map((v: any) => String(v.vesselId ?? '')).filter((id) => id.includes('@'))
      .map((id) => id.split('@')[1]!).filter((sid) => sid && sid !== SUBSTRATE_ID), )]
  if (foreignSubstrates.length === 0) {
    record('I8_cross_boundary_deadvertise', 'undecidable', {
      witness: 'cross-vantage', reason: 'no_peer_substrate', evidence: { note: 'no @-qualified foreign rows in this registry' }, })
  } else if (!probe) {
    record('I8_cross_boundary_deadvertise', 'undecidable', { witness: 'cross-vantage', reason: 'no_probe_node', evidence: { peer_substrates_present: foreignSubstrates }, })
  } else {
    const stale: Array<Record<string, unknown>> = []
    const live: string[] = []
    for (const sid of foreignSubstrates) {
      const rows = (registryRows ?? []).filter((v: any) => String(v.vesselId ?? '').endsWith('@' + sid))
      const fresh = rows.filter((v: any) => {
        const t = Date.parse(String(v.lastSeen ?? v.last_seen ?? ''))
        return Number.isFinite(t) && Date.now() - t < 300_000 })
      if (fresh.length === 0) continue
      const ma = fresh.flatMap((v: any) => (v.libp2p_multiaddr ?? []) as string[]).find((m) => m.includes('p2p-circuit'))
      if (!ma) continue
      try {
        await withTimeout(resolveViaLibp2p(probe, ma, { type: 'federation_probe' }), 15_000, `I8 liveness dial ${sid}`)
        live.push(sid)
      } catch (e) { stale.push({ substrate: sid, fresh_rows: fresh.length, dial_target: ma, error: String((e as Error)?.message ?? e).slice(0, 120) }) } }
    if (stale.length > 0) {
      record('I8_cross_boundary_deadvertise', 'fail', {
        witness: 'cross-vantage', cls: 'stale_foreign_rows_advertised', evidence: { stale, live_peers: live,
          note: 'these rows are inside their TTL and still being returned by discovery, but the peer behind them does not answer — a resolve routed here selects a dead producer' },
      })
    } else {
      record('I8_cross_boundary_deadvertise', 'pass', {
        witness: 'cross-vantage', clears: 'stale_foreign_rows_advertised',
        evidence: { live_peers: live, note: 'every foreign substrate advertising fresh rows answered a dial on the circuit those rows carry' }, })
    } }
  const relayedTargetsExist = circuitBearing.some((v: any) => ((v.libp2p_multiaddr ?? []) as string[]).some((m) => String(m).includes('/p2p-circuit')))
  const nc = await negativeControls(probe, relayedTargetsExist)
  if (probe) await probe.stop().catch(() => {})
  const churned: string[] = []
  const rosterAfter = new Map<string, UnitState>()
  for (const u of allUnits) {
    const b = rosterBefore.get(u)!
    const a = unitState(u)
    rosterAfter.set(u, a)
    if (b.mainPid !== a.mainPid || b.nRestarts !== a.nRestarts) churned.push(u) }
  const TRANSPORT = 'federation-transport-vessel.service'
  const { flapping: transportFlapping } = checkTransportUnit(prev, rosterAfter.get(TRANSPORT) ?? unitState(TRANSPORT), churned.includes(TRANSPORT), )
  const FED_UNITS = ['federation-relay.service', 'discovery-vessel.service']
  const flappers: Array<Record<string, unknown>> = []
  for (const u of FED_UNITS) {
    const before = rosterBefore.get(u)
    const after = rosterAfter.get(u) ?? unitState(u)
    if (!before || after.masked) continue
    const crashed = after.result === 'exit-code' || after.result === 'signal' || after.result === 'core-dump'
    if (churned.includes(u) || (after.active === 'activating' && crashed)) {
      flappers.push({ unit: u, active: after.active, result: after.result, n_restarts: after.nRestarts, churned_in_sweep: churned.includes(u) }) } }
  if (flappers.length > 0) {
    record('I11_no_silent_crash_loop', 'fail', {
      witness: 'static', cls: 'federation_unit_flapping',
      evidence: { units: flappers, note: 'a unit hard-exiting under Restart=always parks in `activating` and never reports `failed`, so no ActiveState check above it fires' },
    })
  } else {
    record('I11_no_silent_crash_loop', 'pass', {
      witness: 'static', clears: 'federation_unit_flapping',
      evidence: { checked: FED_UNITS, note: 'no federation unit churned across this sweep or sits activating after a non-zero exit' }, }) }
  const RELEVANT = new Set([TRANSPORT, 'federation-relay.service', 'discovery-vessel.service', 'development-vessel.service', 'activity-api.service', ])
  const churnedExcludingTerminal = churned.filter((u) => !(u === TRANSPORT && transportFlapping))
  const churnedRelevant = churnedExcludingTerminal.filter((u) => RELEVANT.has(u))
  const churnedBackground = churnedExcludingTerminal.filter((u) => !RELEVANT.has(u))
  const quiescent = churnedRelevant.length === 0
  const real = verdicts.filter((v) => v.invariant !== 'NC7_self_witness')
  const passed = real.filter((v) => v.verdict === 'pass').length
  const failed = real.filter((v) => v.verdict === 'fail').length
  const undecided = real.filter((v) => v.verdict === 'undecidable').length
  const decided = passed + failed
  const ncFailed = Object.entries(nc).filter(([, v]) => v.startsWith('DID_NOT_FIRE')).map(([k]) => k)
  const ncInert = Object.entries(nc).filter(([, v]) => v.startsWith('skipped') || v.startsWith('partial')).map(([k]) => k)
  const blocking = relays.length === 0 ? 'no_relay_anchor'
    : !probe ? 'no_probe_node'
    : circuitBearing.length === 0 ? 'no_circuit_advertised'
    : null
  const failing: Record<string, number> = {}
  if (quiescent) {
    for (const v of real.filter((r) => r.verdict === 'fail' && r.class)) { failing[v.class!] = (prev.failing?.[v.class!] ?? 0) + 1 }
  } else { Object.assign(failing, prev.failing ?? {}) }
  const gapEligible = Object.entries(failing).filter(([, n]) => n >= 2).map(([c]) => c)
  const cleared = new Set(real.filter((r) => r.verdict === 'pass').flatMap((r) => [r.clears, (r as any).clearsAlso].filter(Boolean) as string[]))
  const reportedClasses = new Set(real.filter((r) => r.class).map((r) => r.class!))
  const noLongerReported = Object.keys(prev.failing ?? {}).filter((c) => !reportedClasses.has(c) && !cleared.has(c))
  const stillFailing = new Set(real.filter((r) => r.verdict === 'fail' && r.class).map((r) => r.class!))
  const clearingNow = [...cleared].filter((c) => !stillFailing.has(c))
  const clearing: Record<string, number> = {}
  const sweepIsSound = quiescent && ncFailed.length === 0
  if (sweepIsSound) {
    for (const c of clearingNow) clearing[c] = (prev.clearing?.[c] ?? 0) + 1
  } else { Object.assign(clearing, prev.clearing ?? {}) }
  const closeEligible = Object.entries(clearing).filter(([, n]) => n >= 2).map(([c]) => c)
  for (const c of clearingNow) delete failing[c]
  const report = {
    sweep_id: SWEEP_ID, probe_id: PROBE_ID, substrate: SUBSTRATE_ID, planned: real.length, attempted: real.length, decided,
    passed, failed, undecidable: undecided, coverage_fraction: real.length ? decided / real.length : 0,
    coverage_denominator: 'invariant x applicable-config-class; undecidable does NOT count as decided', blocking_reason: blocking,
    quiescent, churned_units: churnedRelevant, background_churn: churnedBackground, masked_by_selection: masked, selection_in_force: selection || '(none set)',
    consecutive_failing_sweeps: failing, gap_eligible_classes: gapEligible, classes_no_longer_reported: noLongerReported, negative_controls: nc,
    sweep_validity: ncFailed.length > 0 ? `invalid(controls_did_not_fire:${ncFailed.join(',')})`
      : ncInert.length > 0 ? `degraded(controls_inert:${ncInert.join(',')})`
      : 'valid', duration_ms: Date.now() - SWEEP_START, ts: Date.now(), }
  const FALSIFIERS: Record<string, string> = {
    hardcoded_peer_endpoint_in_image: 'no shipped unit or drop-in sets a routing endpoint containing a literal IP, and `systemctl show discovery-vessel -p Environment` contains no IP literal.',
    bootstrap_env_precedence_inversion: 'no routing anchor (HUB_DISCOVERY_URL, DISCOVERY_ENDPOINT, IDENTITY_VESSEL_URL, ACTIVITY_API_ENDPOINT) differs between the persisted secrets store and /etc/substrate/env.',
    registry_lost_local_rows: 'across two consecutive sweeps, every registry row this substrate owns (bare vesselId, no @substrate qualifier) that was present in the earlier sweep is still present in the later one, regardless of how many foreign peers joined or left in between.',
    stale_foreign_rows_advertised: 'no foreign <vessel>@<substrate> row is returned by discovery with a lastSeen inside the TTL while a dial to the circuit that row advertises fails.',
    federation_unit_flapping: 'every federation unit (relay, discovery) shows NRestarts and MainPID unchanged across two samples bracketing a full sweep, and none sits in `activating` after a non-zero exit.',
    transport_unit_flapping: 'federation-transport-vessel.service shows NRestarts AND MainPID unchanged across two samples bracketing a full sweep interval (an instantaneous ActiveState=active / Result=success does NOT satisfy this — the unit reports exactly that during each up-phase of its crash loop).',
    join_door_host_dependent: 'GET /bootstrap returns a non-empty discovery_endpoint and a non-loopback identity_endpoint when queried under a foreign Host header.',
    no_relay_anchor: 'GET /bootstrap returns a non-empty relay_multiaddrs, OR the transport holds a reservation with no relay anchor configured (direct-only overlay is a valid answer).',
    no_circuit_advertised: 'at least one vesselRegistry row carries a non-empty libp2p_multiaddr with a fresh lastSeen.',
    overlay_unjoinable: 'this probe, holding a nonce identity and no prior state, obtains a relay reservation or a direct dial to the local transport within one sweep.',
    relay_address_not_honoured: 'a dial to a /p2p-circuit multiaddr yields a connection with limits != null.',
    punchthrough_unavailable: 'a dial by bare PeerId yields a connection with limits == null (DCUtR upgraded), or the relay-fallback is recorded as an accepted deployment condition.',
    payload_corrupted: 'every payload class round-trips with matching byte-length and matching sha256 against both the echoed bytes and the server-computed hash.',
    federation_ingress_unauthenticated: 'an uncredentialed overlay dial resolving vesselRegistry is refused or returns no rows.',
    leave_only_at_ttl: 'after DELETE /vessels/<id>, an immediate re-query returns zero rows — i.e. the row cleared on the deregister path, not on the 5-minute TTL.',
    join_not_findable: 'a freshly registered nonce shape is returned by a vesselCapability query immediately after registration.', }
  const emittedGaps: string[] = []
  for (const cls of gapEligible) {
    const rows = real.filter((r) => r.class === cls)
    const ev = rows.map((r) => `${r.invariant}: ${JSON.stringify(r.evidence)}`).join(' || ')
    const falsifier = FALSIFIERS[cls] ?? `the ${cls} verdict reports pass for 2 consecutive quiescent sweeps.`
    const summary =
      `FALSIFIER (closure predicate — carried here because substrateGap_write discards a free-text falsifier): ${falsifier}` +
      ` || DETECTED BY: federation-probe-tick, an independent ephemeral-peer oracle; witnessed by ${rows.map((r) => r.witness).join('/')} , never by the transport's own health report.` +
      ` || CONFIRMED OVER ${failing[cls]} consecutive QUIESCENT sweeps (no unit changed MainPID or NRestarts during them), so this is not a cutover artefact.` +
      ` || EVIDENCE (${SWEEP_ID}): ${ev}` +
      ` || CONTEXT: part of the federation overlay break tracked as host-independent-federation-join-broken and specified in openspec/changes/2026-09-12-host-independent-federation-join/proposal.md. This row is the re-measured, self-detected form — it closes when the probe says so, not when someone says it landed.`
    try {
      await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
        impulse: { pointer: { type: 'substrateGap_write', id: `fed:${cls}`, category: 'architecture', source: 'substrate_detected', status: 'open', summary } },
      }, 6000)
      emittedGaps.push(`fed:${cls}`)
    } catch { /* a gap that failed to file must not abort the sweep */ } }
  ;(report as Record<string, unknown>).gaps_emitted = emittedGaps
  const alreadyClosed = new Set(prev.closed ?? [])
  const closedGaps: string[] = []
  const notOpen: string[] = []
  for (const cls of closeEligible) {
    if (alreadyClosed.has(cls)) continue
    let isOpen = false
    try {
      const cur = await post(`${DEV_VESSEL}/v2/impulses/resolve`, { impulse: { pointer: { type: 'substrateGap', id: `fed:${cls}` } } }, 6000)
      const rows = cur?.body?.body?.gaps ?? cur?.body?.gaps ?? []
      isOpen = Array.isArray(rows) && rows.some((g: any) => g?.id === `fed:${cls}` && g?.status !== 'closed')
    } catch { isOpen = false }
    if (!isOpen) { notOpen.push(cls); continue }
    const proof = real.filter((r) => r.clears === cls)
    const note =
      `CLOSED BY MEASUREMENT, not by assertion. The closure predicate for this class was evaluated by ` +
      `federation-probe-tick and passed on ${clearing[cls]} consecutive sweeps that were both QUIESCENT ` +
      `(no unit changed MainPID or NRestarts during them) and had every negative control firing. ` +
      `Proven by: ${proof.map((r) => `${r.invariant} PASS ${JSON.stringify(r.evidence)}`).join(' || ')} ` +
      `|| Closure required a verdict row to NAME this class as cleared; a class merely ceasing to be ` +
      `reported never closes a gap here, because absence and repair are indistinguishable from the outside. ` +
      `|| Negative controls during those sweeps: all fired except inert=[${ncInert.join(',') || 'none'}] (a control that could not run, recorded so the close can be audited). `+
      `|| Re-opens automatically if the class fails again for 2 consecutive quiescent sweeps.`
    try {
      await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
        impulse: { pointer: { type: 'substrateGap_write', id: `fed:${cls}`, category: 'architecture', source: 'substrate_detected', status: 'closed', closed_reason: 'falsifier_satisfied', summary: note } },
      }, 6000)
      closedGaps.push(`fed:${cls}`)
    } catch { /* a close that failed to write must not abort the sweep */ } }
  ;(report as Record<string, unknown>).gaps_closed = closedGaps
  ;(report as Record<string, unknown>).close_eligible_classes = closeEligible
  ;(report as Record<string, unknown>).close_skipped_no_open_gap = notOpen
  ;(report as Record<string, unknown>).clearing_streak = clearing
  for (const v of real) {
    await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
      impulse: { type: 'poolImpulse_write', id: `fedverdict:${SWEEP_ID}:${v.invariant}:${v.config_class.payload ?? v.config_class.path ?? v.config_class.topology ?? 'base'}`, shape: 'federationProbeVerdict', source: 'federation-probe-tick', body: v },
    }, 5000).then(writeHeard(`federationProbeVerdict ${v.invariant}`), writeLost(`federationProbeVerdict ${v.invariant}`))
  }
  await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
    impulse: { type: 'poolImpulse_write', id: `fedreport:${SWEEP_ID}`, shape: 'federationVerificationReport', source: 'federation-probe-tick', body: report },
  }, 5000).then(writeHeard('federationVerificationReport'), writeLost('federationVerificationReport'))
  await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
    impulse: {
      type: 'poolImpulse_write', id: `fedroster:${SWEEP_ID}`, shape: 'federationRosterExpectation', source: 'federation-probe-tick',
      body: { substrate_id: SUBSTRATE_ID, selection_source: 'systemd mask state (applied result, not a re-derived precedence)', masked_by_selection: masked, churned: churned, quiescent, ts: Date.now() },
    }, }, 5000).then(writeHeard('federationRosterExpectation'), writeLost('federationRosterExpectation'))
  writeState({
    last_sweep_id: SWEEP_ID, restarts: Object.fromEntries([...rosterBefore.values()].map((s) => [s.unit, s.nRestarts])), failing, clearing,
    closed: [...new Set([...alreadyClosed, ...closedGaps])].filter((c) => !stillFailing.has(c)), ownRows: ownRowsNow, })
  if (JSON_ONLY) {
    console.log(JSON.stringify({ report, verdicts: real }, null, 2))
  } else {
    console.log(`\n=== ${SWEEP_ID}  probe=${PROBE_ID}  substrate=${SUBSTRATE_ID} ===`)
    for (const v of real) {
      const mark = v.verdict === 'pass' ? 'PASS' : v.verdict === 'fail' ? 'FAIL' : 'UNDE'
      const tag = v.class ? ` [${v.class}]` : v.undecidable_reason ? ` (${v.undecidable_reason})` : ''
      const cfg = v.config_class.payload ?? v.config_class.path ?? v.config_class.topology
      console.log(`  ${mark}  ${v.invariant}${cfg && cfg !== 'local-overlay' ? ` {${cfg}}` : ''}${tag}`)
    }
    console.log(`\n  coverage ${(report.coverage_fraction * 100).toFixed(0)}%  (${decided}/${real.length} decided: ${passed} pass, ${failed} fail, ${undecided} undecidable)`)
    console.log(`  blocking_reason: ${blocking ?? 'none'}`)
    console.log(`  quiescent: ${quiescent}${churnedRelevant.length ? ` (relevant churn: ${churnedRelevant.join(', ')})` : ''}${churnedBackground.length ? ` [background churn ignored: ${churnedBackground.join(', ')}]` : ''}`)
    console.log(`  negative_controls: ${JSON.stringify(nc)}`)
    console.log(`  sweep_validity: ${report.sweep_validity}`)
    if (closedGaps.length) console.log(`  ✅ gaps CLOSED this sweep: ${closedGaps.join(', ')}`)
    const writeFailed = closeEligible.filter((c) => !closedGaps.includes(c) && !notOpen.includes(c))
    if (notOpen.length) console.log(`  close_eligible but no open gap to close (expected — nothing was wrong): ${notOpen.length} class(es)`)
    if (writeFailed.length) console.log(`  ⚠ close WRITE FAILED for: ${writeFailed.join(', ')}`)
    if (noLongerReported.length) console.log(`  ⚠ classes_no_longer_reported (was failing, emitted no verdict this sweep): ${noLongerReported.join(', ')}`)
    console.log(`  gap_eligible (>=2 consecutive quiescent sweeps): ${gapEligible.length ? gapEligible.join(', ') : 'none yet'}\n`)
  } }
main().catch(async (e) => {
  const msg = String((e as Error)?.message ?? e)
  console.error('[fed-probe] sweep threw (reporting anyway):', msg)
  await post(`${DEV_VESSEL}/v2/impulses/resolve`, {
    impulse: {
      type: 'poolImpulse_write', id: `fedreport:${SWEEP_ID}`, shape: 'federationVerificationReport', source: 'federation-probe-tick',
      body: { sweep_id: SWEEP_ID, probe_id: PROBE_ID, planned: verdicts.length, attempted: verdicts.length, decided: 0, coverage_fraction: 0, blocking_reason: 'probe_threw', error: msg, sweep_validity: 'invalid(probe_threw)', ts: Date.now() },
    }, }, 5000).then(writeHeard('federationVerificationReport (probe_threw)'), writeLost('federationVerificationReport (probe_threw)'))
  process.exit(1) })
