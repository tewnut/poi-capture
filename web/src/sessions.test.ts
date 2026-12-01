import { describe, expect, it } from 'vitest'
import { rows, uploadsOf } from './sessions'
import type { CloudItem } from './cloud'
import type { Dataset } from './types'

const item = (o: Partial<CloudItem>): CloudItem => ({
  id: 'u' + Math.random().toString(36).slice(2), size: 1000, offset: 1000, complete: true, createdAt: '2026-11-20T10:00:00Z',
  type: 'processed-result', sessionId: 's1', name: 'Ride 1', kind: 'sweep', target: null, filename: 'x.zip', by: null, metadata: {}, trip: null, ...o,
})
const ds = (id: string, importedAt: string, name = id) =>
  ({ id, source: 'result', importedAt, session: { id, name, startedAt: '2026-11-19T08:00:00Z', kind: 'sweep' }, places: [], tasks: [] }) as unknown as Dataset

describe('session rows', () => {
  it('a processed session is to download, here once downloaded, updated when the server has a newer one', () => {
    const p = item({ createdAt: '2026-11-20T10:00:00Z' })
    expect(rows([p], [])[0]).toMatchObject({ sessionId: 's1', state: 'remote', item: p })
    expect(rows([p], [ds('s1', '2026-11-21T00:00:00Z')])[0].state).toBe('here')
    expect(rows([p], [ds('s1', '2026-11-19T00:00:00Z')])[0].state).toBe('updated')
  })

  it('the newest processed result wins; its raw ride is attached', () => {
    const newer = item({ createdAt: '2026-11-21T10:00:00Z' })
    const older = item({ createdAt: '2026-11-20T10:00:00Z' })
    const raw = item({ type: 'raw-session', createdAt: '2026-11-19T10:00:00Z' })
    const r = rows([newer, older, raw], [])
    expect(r).toHaveLength(1)
    expect(r[0].item).toBe(newer)
    expect(r[0].raw).toBe(raw)
  })

  it('a raw ride alone is waiting for the agent; unfinished uploads are left out', () => {
    const r = rows([item({ type: 'raw-session', sessionId: 's2', name: 'Ride 2' }), item({ sessionId: 's3', complete: false })], [])
    expect(r.map((x) => [x.sessionId, x.state])).toEqual([['s2', 'waiting']])
  })

  it('a session only in this browser stays listed; newest first', () => {
    const r = rows([item({ sessionId: 's1', trip: { startedAt: '2026-11-20T06:00:00Z', track: null, endedAt: null, distanceM: null, photos: null } })],
      [ds('old', '2026-11-01T00:00:00Z')])
    expect(r.map((x) => [x.sessionId, x.state])).toEqual([['s1', 'remote'], ['old', 'local']])
  })

  it('the ride’s target comes from the upload metadata; a processed result without one takes its raw ride’s', () => {
    const r = rows([item({ sessionId: 's1' }), item({ type: 'raw-session', sessionId: 's1', target: 'signs' }),
      item({ type: 'raw-session', sessionId: 's2', target: 'addresses' })], [])
    expect(Object.fromEntries(r.map((x) => [x.sessionId, x.target]))).toEqual({ s1: 'signs', s2: 'addresses' })
    const local = { ...ds('d', 'x'), session: { id: 'd', target: 'signs' } } as unknown as Dataset
    expect(rows(null, [local])[0].target).toBe('signs')
    expect(rows([item({ sessionId: 's3' })], [])[0].target).toBeNull()   // not said: shops
  })

  it('no connection: the downloaded sessions only', () => {
    expect(rows(null, [ds('a', 'x')]).map((x) => x.state)).toEqual(['local'])
  })
})

describe("a ride's uploads (delete from the server)", () => {
  it('every upload of the session, finished or not, raw rides first; other sessions left alone', () => {
    const res1 = item({ id: 'res1', createdAt: '2026-11-21T10:00:00Z' })
    const res2 = item({ id: 'res2', createdAt: '2026-11-20T10:00:00Z' })
    const half = item({ id: 'half', type: 'raw-session', complete: false, offset: 10 })
    const raw = item({ id: 'raw', type: 'raw-session', createdAt: '2026-11-19T10:00:00Z' })
    const other = item({ id: 'other', sessionId: 's2' })
    expect(uploadsOf([res1, res2, half, raw, other], 's1').map((u) => u.id)).toEqual(['half', 'raw', 'res1', 'res2'])
  })

  it('an upload without a session id is its own session; no list, nothing', () => {
    const bare = item({ id: 'bare', sessionId: null })
    expect(uploadsOf([bare], 'bare').map((u) => u.id)).toEqual(['bare'])
    expect(uploadsOf(null, 's1')).toEqual([])
  })
})
