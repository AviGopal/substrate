export type RegistryRow = { vesselId?: unknown; protocol?: unknown; endpoint?: unknown; shapes?: unknown }
export function mirrorRows(vessels: RegistryRow[], own: string, unreachable: RegExp, discoveryLocal: ReadonlySet<string> | null, ): Array<{ vesselId: string; shapes: string[] }> {
  const rows: Array<{ vesselId: string; shapes: string[] }> = []
  for (const v of vessels) {
    const id = String(v?.vesselId ?? '')
    if (!id || id.startsWith(own) || v?.protocol === 'libp2p' || id.includes('@')) continue
    if (unreachable.test(String(v?.endpoint ?? ''))) continue
    const shapes = (Array.isArray(v?.shapes) ? v.shapes : []).filter((s: unknown): s is string => typeof s === 'string' && s !== '')
    if (shapes.length === 0) continue
    if (discoveryLocal !== null && shapes.every((s) => discoveryLocal.has(s))) continue
    rows.push({ vesselId: id, shapes }) }
  return rows }
export async function discoveryLocalShapes(discovery: string, fetchFn: typeof fetch = fetch): Promise<Set<string> | null> {
  try {
    const r = await fetchFn(discovery + '/shapes', { signal: AbortSignal.timeout(5000) })
    if (!r.ok) return null
    const j = (await r.json()) as { shapes?: unknown }
    return Array.isArray(j?.shapes) ? new Set(j.shapes.filter((s): s is string => typeof s === 'string' && s !== '')) : null
  } catch { return null } }
