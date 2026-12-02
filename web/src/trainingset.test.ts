import { describe, expect, it } from 'vitest'
import { boxOn, hasTrainingData, signLabels, signPhotos } from './trainingset'
import { merge3 } from './merge'
import type { Dataset, Place, Review } from './types'

// two signs on one pole, seen on the same two photos; a third photo only the second one was seen on
const p102: Place = {
  id: 's1-03', folder: '03_sign_P102', name: 'Cấm đi ngược chiều', status: 'open', layer: 'sign',
  sign: { code: 'P.102', boxes: [
    { photoId: 'pA', sweepIndex: 4, file: 'COVER_#04_pA.jpg', box: [0.4, 0.3, 0.43, 0.35], from: 'phone' },
    { photoId: 'pB', sweepIndex: 5, file: 'BEST1_#05_pB.jpg', box: null, from: null }] },
  fields: { signCode: { value: 'P.102' } },
  photos: [{ file: '03_sign_P102/COVER_#04_pA.jpg', cover: true }, { file: '03_sign_P102/BEST1_#05_pB.jpg' }],
  pins: {},
}
const p127: Place = {
  id: 's1-04', folder: '04_sign_P127', name: 'Tốc độ tối đa', status: 'open', layer: 'sign',
  sign: { code: 'P.127', boxes: [
    { photoId: 'pA', sweepIndex: 4, file: 'COVER_#04_pA.jpg', box: [0.4, 0.36, 0.43, 0.41], from: 'phone' },
    { photoId: 'pC', sweepIndex: 6, file: 'BEST1_#06_pC.jpg', box: [0.5, 0.3, 0.55, 0.38], from: 'phone' }] },
  fields: { signCode: { value: 'P.127' }, signText: { value: '50' } },
  photos: [{ file: '04_sign_P127/COVER_#04_pA.jpg', cover: true }, { file: '04_sign_P127/BEST1_#06_pC.jpg' }],
  pins: {},
}
const shop: Place = { id: 's1-01', name: 'Shop', status: 'open', fields: {}, photos: [{ file: '01_Shop/COVER.jpg' }], pins: {} }
const ds = { id: 's1', resultAt: '2026-12-01T09:00:00Z', session: { id: 's1' }, places: [shop, p102, p127], tasks: [] } as unknown as Dataset
const confirm = (extra: Partial<Review> = {}): Review => ({ decision: 'confirmed', fields: {}, ...extra })

describe('sign training labels', () => {
  it('a sign photo is its stored path; the boxes the processing gave or the reviewer left', () => {
    expect(signPhotos(p102)).toEqual(['03_sign_P102/COVER_#04_pA.jpg', '03_sign_P102/BEST1_#05_pB.jpg'])
    expect(boxOn(p102, undefined, '03_sign_P102/COVER_#04_pA.jpg')).toEqual({ box: [0.4, 0.3, 0.43, 0.35], state: 'phone' })
    expect(boxOn(p102, undefined, '03_sign_P102/BEST1_#05_pB.jpg')).toEqual({ box: null, state: null })
    const moved: Review = confirm({ signBoxes: { '03_sign_P102/COVER_#04_pA.jpg': { box: [0.41, 0.3, 0.44, 0.35], state: 'moved' } } })
    expect(boxOn(p102, moved, '03_sign_P102/COVER_#04_pA.jpg').box).toEqual([0.41, 0.3, 0.44, 0.35])
    const gone: Review = confirm({ signBoxes: { '03_sign_P102/COVER_#04_pA.jpg': { box: [0.4, 0.3, 0.43, 0.35], state: 'deleted' } } })
    expect(boxOn(p102, gone, '03_sign_P102/COVER_#04_pA.jpg').box).toBeNull()
  })

  it('only confirmed signs give boxes; a photo is complete when ticked and every sign on it is decided', () => {
    const reviews: Record<string, Review> = {
      's1-03': confirm({ complete: ['03_sign_P102/COVER_#04_pA.jpg'],
        signBoxes: { '03_sign_P102/BEST1_#05_pB.jpg': { box: [0.2, 0.2, 0.25, 0.28], state: 'added' } } }),
      // P.127 still to review: photo pA (which shows it too) is not complete yet
    }
    let l = signLabels(ds, reviews, 'A', '2026-12-02T00:00:00Z')
    expect(l.schema).toBe('sign-labels/1')
    expect(l.result.generatedAt).toBe('2026-12-01T09:00:00Z')
    // photo pA is in both folders: one image, with the boxes of both signs; P.127 is not decided, so not complete
    const a = l.images.find((i) => i.photoId === 'pA')!
    expect(l.images.filter((i) => i.photoId === 'pA')).toHaveLength(1)
    expect(a.complete).toBe(false)
    expect(a.boxes.map((b) => b.code)).toEqual(['P.102'])
    expect(l.images.find((i) => i.file === '03_sign_P102/BEST1_#05_pB.jpg')!.boxes[0]).toMatchObject({ state: 'added', box: [0.2, 0.2, 0.25, 0.28] })
    expect(hasTrainingData(l)).toBe(false)

    reviews['s1-04'] = confirm({ fields: { signText: { state: 'edited', value: '60' } } })
    l = signLabels(ds, reviews, 'A', '2026-12-02T00:00:00Z')
    const a2 = l.images.find((i) => i.photoId === 'pA')!
    expect(a2.complete).toBe(true)
    expect(a2.boxes.map((b) => b.code).sort()).toEqual(['P.102', 'P.127'])
    const c = l.images.find((i) => i.photoId === 'pC')!
    expect(c.boxes[0]).toMatchObject({ code: 'P.127', text: '60' })          // the reviewer's text
    expect(c.complete).toBe(false)                                          // not ticked
    expect(hasTrainingData(l)).toBe(true)
  })

  it('a sign rejected as not a sign gives no box; its ticked photo is a negative', () => {
    const reviews: Record<string, Review> = {
      's1-03': { decision: 'rejected', rejectReason: 'not_a_sign', fields: {}, complete: ['03_sign_P102/BEST1_#05_pB.jpg'] },
    }
    const b = signLabels(ds, reviews, 'A', 'x').images.find((i) => i.file === '03_sign_P102/BEST1_#05_pB.jpg')!
    expect(b).toMatchObject({ complete: true, boxes: [] })
  })

  it('box edits are part of a place in the three-way merge', () => {
    const base = { reviews: { 's1-03': confirm() }, removals: {} }
    const mine = { reviews: { 's1-03': confirm({ signBoxes: { f: { box: [0.1, 0.1, 0.2, 0.2], state: 'moved' } } }) }, removals: {} }
    const theirs = { reviews: { 's1-03': confirm() }, removals: {} }
    const m = merge3(base, mine, theirs)
    expect(m.conflicts).toEqual([])
    expect(m.merged.reviews['s1-03'].signBoxes?.f.state).toBe('moved')                // only I changed it: kept
    const both = merge3(base, mine, { reviews: { 's1-03': confirm({ complete: ['f'] }) }, removals: {} })
    expect(both.conflicts.map((c) => c.key)).toEqual(['s1-03'])                       // both changed it: the reviewer decides
  })
})
