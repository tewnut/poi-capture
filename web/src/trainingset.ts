// Training labels for the traffic-sign detector from a reviewed session (ml/signs plan: "use the reviewer's decisions
// as labels"). The boxes the processing found (Place.sign.boxes: the phone detector's, matched to what the agent read)
// as the reviewer left them (Review.signBoxes: kept, moved, drawn, or "no sign here"), with the sign's code and text as
// confirmed. Codes, not class ids: ml/signs/fetch_dataset.py maps them to the model's classes when it builds the
// training data, so a class added later needs no new review. Only the processing's photos (blurred), never the
// reviewer's own (added / cropped). Pure, for tests; checkin uploads it (connection.ts uploadTrainingSet).
import type { Box, Dataset, Place, Review, SignBoxState } from './types'
import { layerOf } from './types'

export const LABEL_SCHEMA = 'sign-labels/1'

export type LabelBox = {
  code: string                 // QCVN 41 code as confirmed ("P.127", "W.207b"; "" when the reviewer left it out)
  text: string | null          // what is written on it (P.127's speed, a place name), as confirmed
  box: Box                     // fractions of the upright photo
  place: string                // the sign's place id
  state: SignBoxState | 'phone'
}
export type LabelImage = {
  file: string                 // one stored path of the photo (images/<file> in the training zip)
  /** The photo's id on the phone: two signs on one pole are on the same photos, each folder with its copy; the
   *  image is the photo, with the boxes of every sign on it. */
  photoId: string | null
  /** Every traffic sign on the photo is boxed: the reviewer said so, and every sign seen on it is decided. Only
   *  complete images train the detector (an unboxed sign would teach it "no sign here"); with no box it is a negative. */
  complete: boolean
  boxes: LabelBox[]
}
export type SignLabels = {
  schema: typeof LABEL_SCHEMA
  sessionId: string
  result: { generatedAt: string | null }
  reviewer: string
  at: string
  images: LabelImage[]
}

/** The stored path of a sign's photo: the place's photo whose file ends with the box's file name. */
function pathOf(p: Place, file: string): string | null {
  const hit = p.photos.find((x) => x.file === file || x.file.endsWith('/' + file))
  return hit && !hit.source ? hit.file : null
}

/** A sign's box on a photo as it stands after the review: the reviewer's, else the processing's; null = none. */
export function boxOn(p: Place, review: Review | undefined, path: string): { box: Box | null; state: SignBoxState | 'phone' | null } {
  const mine = review?.signBoxes?.[path]
  if (mine) return { box: mine.state === 'deleted' ? null : mine.box, state: mine.state }
  const seen = (p.sign?.boxes || []).find((b) => pathOf(p, b.file) === path)
  return { box: seen?.box ?? null, state: seen?.box ? 'phone' : null }
}

/** The phone's id of a stored photo: from the sign's boxes, else from its name ("COVER_#04_<id>.jpg"). */
export function photoIdOf(p: Place, path: string): string | null {
  const b = (p.sign?.boxes || []).find((x) => pathOf(p, x.file) === path)
  if (b?.photoId) return b.photoId
  const m = /_#\d+_(.+)\.jpe?g$/i.exec(path)
  return m ? m[1] : null
}

/** The photos (stored paths) a sign was seen on, in order (its boxes' photos, else its own photos). */
export function signPhotos(p: Place): string[] {
  const fromBoxes = (p.sign?.boxes || []).map((b) => pathOf(p, b.file)).filter((x): x is string => !!x)
  const own = p.photos.filter((x) => !x.source).map((x) => x.file)
  return [...new Set([...fromBoxes, ...own])].filter((f) => !/^(added|crop)\//.test(f))
}

const valid = (b: Box | null): b is Box =>
  !!b && b.length === 4 && b.every((v) => Number.isFinite(v)) && b[2] - b[0] > 0.002 && b[3] - b[1] > 0.002

/**
 * The training labels of a session: every photo of a sign place, its boxes (confirmed signs only) and whether it is
 * complete. Signs not decided yet keep their photos incomplete; a rejected sign gives no box (a duplicate's box is the
 * kept sign's, "not a sign" is no sign).
 */
export function signLabels(d: Dataset, reviews: Record<string, Review>, reviewer: string, at: string): SignLabels {
  const signs = d.places.filter((p) => layerOf(p) === 'sign')
  // one image per photo (its id): the signs of a pole share their photos, each folder keeps a copy
  const images = new Map<string, LabelImage & { undecided: boolean; ticked: boolean }>()
  for (const p of signs) {
    const r = reviews[p.id]
    const decision = r?.decision || 'todo'
    for (const path of signPhotos(p)) {
      const photoId = photoIdOf(p, path)
      const key = photoId ?? path
      const img = images.get(key) ?? { file: path, photoId, complete: false, boxes: [], undecided: false, ticked: false }
      if (decision === 'todo' || decision === 'visit') img.undecided = true
      if (r?.complete?.includes(path)) img.ticked = true
      if (decision === 'confirmed') {
        const { box, state } = boxOn(p, r, path)
        const code = r?.fields?.signCode && r.fields.signCode.state !== 'rejected' ? r.fields.signCode.value
          : r?.fields?.signCode?.state === 'rejected' ? '' : p.fields.signCode?.value || p.sign?.code || ''
        const text = r?.fields?.signText && r.fields.signText.state !== 'rejected' ? r.fields.signText.value
          : r?.fields?.signText?.state === 'rejected' ? null : p.fields.signText?.value ?? null
        if (valid(box)) img.boxes.push({ code, text, box, place: p.id, state: state ?? 'phone' })
      }
      images.set(key, img)
    }
  }
  return {
    schema: LABEL_SCHEMA, sessionId: d.id, result: { generatedAt: d.resultAt ?? null }, reviewer, at,
    images: [...images.values()].map(({ undecided, ticked, ...img }) => ({ ...img, complete: ticked && !undecided })),
  }
}

/** Something worth uploading: at least one complete image. */
export const hasTrainingData = (l: SignLabels) => l.images.some((i) => i.complete)
