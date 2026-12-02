"""A traffic sign's box on each photo it was seen on, for the reviewer and the training labels (ml/signs plan:
"use the reviewer's decisions as labels"). No image library here: build.py uses it, tests/test_signbox.py tests it.

A sighting (places.json: {photo, x, w?, h?}) is matched to the phone detector's box at that x on that photo
(photos.json signHints, from the phone's `signs`): the same code preferred, of the sign's shape. The matched box (fractions
of the upright photo, [x0, y0, x1, y1]) becomes the sign's box on that photo, `from: "phone"`; without a match the box
is null and the reviewer draws it (the reader gives only a centre x, not label-grade).
"""
import re

BOX_PAD = 0.0035                # of the photo width; places.json "signBoxPad" overrides


def sign_shape(code):
    """circle | triangle | octagon | None (rectangle or unknown) from a QCVN 41 code."""
    c = (code or '').strip().upper()
    m = re.match(r'(DP|P|W|R|I|S)\.?(\d+)', c)
    if not m:
        return None
    letter, num = m.group(1), int(m.group(2))
    if letter in ('P', 'DP'):
        return 'circle'
    if letter == 'W':
        return 'triangle' if num < 245 else None   # W.245+ are rectangles (go slow, chevrons, ...)
    if letter == 'R':
        return 'octagon' if num == 122 else 'circle' if num < 400 else None
    return None


def upright_aspect(photo):
    """Height / width of the upright photo."""
    w, h = photo.get('width') or 0, photo.get('height') or 0
    if not w or not h:
        return 9 / 16
    if photo.get('orientation') == 'portrait' and w > h or photo.get('orientation') == 'landscape' and h > w:
        w, h = h, w
    return h / w


def match_hint(s, photo, sign):
    """The phone detector's box (a signHints entry) a sighting is about, or None: at the sighting's x (within
    max(0.02, 0.6 w)), of the sign's shape (a box of another shape, e.g. a lane board, does not count), the same code
    preferred, then the nearest."""
    if s.get('x') is None:
        return None
    shape = sign_shape(sign.get('code'))
    best = None
    for hnt in photo.get('signHints') or []:
        if hnt.get('w') is None or hnt.get('x') is None:
            continue
        if hnt.get('h'):
            ratio = hnt['w'] / (hnt['h'] * upright_aspect(photo))
            if not (0.75 <= ratio <= 1.45 if shape else True):
                continue
        dx = abs(hnt['x'] - s['x'])
        if dx > max(0.02, 0.6 * hnt['w']):
            continue
        key = (0 if (hnt.get('code') or '') == (sign.get('code') or '') else 1, dx)
        if best is None or key < best[0]:
            best = (key, hnt)
    return best[1] if best else None


def sign_boxes(sign, photos, files):
    """The sign's box on each photo it was seen on: [{photoId, sweepIndex, file, box, from}], in shooting order.
    [files]: sweep index -> the photo's file in the place folder (photos not in the folder are left out: a label needs
    its image). box = [x0, y0, x1, y1] (fractions of the upright photo) from the phone's detector, or None."""
    out = []
    seen = set()
    for s in sorted(sign.get('sightings') or [], key=lambda s: s.get('photo', 0)):
        i = s.get('photo')
        if i is None or i in seen or i not in files or not 0 <= i < len(photos):
            continue
        seen.add(i)
        p = photos[i]
        h = match_hint(s, p, sign)
        box = h.get('box') if h else None
        ok = isinstance(box, (list, tuple)) and len(box) == 4
        out.append({'photoId': p.get('id'), 'sweepIndex': i, 'file': files[i],
                    'box': [round(float(v), 4) for v in box] if ok else None, 'from': 'phone' if ok else None})
    return out
