"""Turn the reviewers' traffic-sign boxes (training-set uploads, server/README.md "Training sets") into the COCO layout
YOLOX reads, like prepare_vnts.py does for VNTS.

    python fetch_dataset.py --out D:/poi-capture-ml/data/reviewed_coco            (from the server)
    python fetch_dataset.py --out D:/poi-capture-ml/data/reviewed_coco --zips DIR (from zips already downloaded)

Server: POI_CLOUD_URL (or --url, the tus endpoint, e.g. https://host/files/) and POI_CLOUD_TOKEN (or --token-file), a
key with "read"; the token is never printed. The zips are kept in <out>/_zips/ (an upload already there is not
downloaded again). Standard library + Pillow; no other part of the repo needed.

What is used:
  * per session the newest training set (a later check-in sends a newer one);
  * only "complete" photos (the reviewer ticked "all signs on this photo are boxed" and every sign on it is decided):
    their boxes are labels, a complete photo with no box is a negative (no sign);
  * codes, not class ids: a box's QCVN code (and, for signs whose classes differ by what is written, e.g. P.127 speed
    limits, the digits of its text) is mapped to classes.csv. A photo with a box that maps to no class is left out
    whole (dropping just the box would teach "no sign there") and the code is reported: add the class, or ignore.

Split: by session (photos of one ride are near-duplicates, like VNTS's video frames): a session goes to val when a
hash of its id says so (--val-every 5: ~1 in 5 sessions), or when listed in --val-sessions.

Output:
    <out>/train2017/*.jpg, <out>/val2017/*.jpg    upright (EXIF orientation applied), as blurred by the processing
    <out>/annotations/instances_train2017.json, instances_val2017.json
    <out>/report.json                              sessions, images, boxes, left-out photos and unmapped codes

Known gap: the processing's privacy blur (faces, plates) may overlap a sign's box; such boxes are kept as they are.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import io
import json
import os
import re
import shutil
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCHEMA = 'sign-labels/1'
TYPE = 'training-set'


# ----------------------------------------------------------------------------------------------- classes

def load_classes(path=os.path.join(HERE, 'classes.csv')):
    with open(path, encoding='utf-8') as f:
        return list(csv.DictReader(f))


def _norm(code):
    """'p 127', 'P.127', 'p127' -> 'P.127'; 'W.205C' -> 'W.205c'."""
    c = re.sub(r'\s+', '', (code or '').strip())
    m = re.match(r'(?i)(DP|P|W|R|I|S)\.?(\d+)([a-z]*)$', c)
    return f'{m.group(1).upper()}.{m.group(2)}{m.group(3).lower()}' if m else c


def _words(s):
    return ' '.join((s or '').lower().split())


class ClassMap:
    """QCVN code (+ text) -> class id. classes.csv: "qcvn" is the QCVN code, with what is written in brackets when
    classes differ by it ("P.127 (50)": P.127 reading 50); "code" is the dataset's, its part after "*" the plate's
    text when classes differ by words ("S.505a*Xe máy"). A class with no QCVN code ("qcvn" in brackets) is matched by its
    dataset code only ("Camera", "B.8a")."""

    def __init__(self, rows):
        self.by_code = {}      # QCVN code -> [(digits, words, id)]
        self.exact = {}        # dataset code -> id
        for r in rows:
            i = int(r['id'])
            self.exact[_words(r['code'])] = i
            q = (r.get('qcvn') or r['code']).strip()
            if q.startswith('('):
                continue
            m = re.match(r'([^ (]+)\s*(?:\((.*)\))?$', q)
            if not m:
                continue
            digits = re.findall(r'\d+', m.group(2) or '')
            words = _words(r['code'].split('*', 1)[1]) if '*' in r['code'] else ''
            self.by_code.setdefault(_norm(m.group(1)), []).append((digits, words if not digits else '', i))

    def id_of(self, code, text=None):
        rows = self.by_code.get(_norm(code))
        if not rows:
            return self.exact.get(_words(code)) if code else None
        plain = [i for d, w, i in rows if not d and not w]
        variants = [r for r in rows if r[0] or r[1]]
        if not variants:
            return plain[0]
        digits, words = re.findall(r'\d+', text or ''), _words(text)
        for d, w, i in variants:
            if d and digits and digits[:len(d)] == d or w and words == w:
                return i
        return plain[0] if plain else None

    @staticmethod
    def key(code, text=None):
        d = re.findall(r'\d+', text or '')
        return _norm(code) + (f' ({d[0]})' if d else '')


# ----------------------------------------------------------------------------------------------- choosing

def newest_per_session(uploads):
    """The finished training-set uploads, newest per session id."""
    best = {}
    for u in uploads:
        m = u.get('metadata') or {}
        if m.get('type') != TYPE or not u.get('complete', True) or not m.get('sessionId'):
            continue
        at = m.get('createdAt') or u.get('createdAt') or ''
        cur = best.get(m['sessionId'])
        if cur is None or at > cur[0]:
            best[m['sessionId']] = (at, u)
    return {s: u for s, (_, u) in sorted(best.items())}


def is_val(session_id, every, listed=()):
    if session_id in listed:
        return True
    if every <= 0:
        return False
    return int(hashlib.sha1(session_id.encode('utf-8')).hexdigest(), 16) % every == 0


# ----------------------------------------------------------------------------------------------- building

def _upright(data):
    """(bytes, width, height) of the upright photo: EXIF orientation applied (re-encoded only when needed)."""
    from PIL import Image, ImageOps
    im = Image.open(io.BytesIO(data))
    if (im.getexif() or {}).get(0x0112, 1) in (None, 1):
        return data, im.width, im.height
    im = ImageOps.exif_transpose(im).convert('RGB')
    out = io.BytesIO()
    im.save(out, 'JPEG', quality=95)
    return out.getvalue(), im.width, im.height


def build(zips, out, classes, val_every=5, val_sessions=(), log=print):
    """zips: [(session_id, zip_path)]. Writes the COCO folders; returns the report."""
    cmap = ClassMap(classes)
    cats = [{'id': int(c['id']), 'name': c['code'], 'supercategory': c.get('group', '')} for c in classes]
    coco = {s: {'images': [], 'annotations': [], 'categories': cats} for s in ('train2017', 'val2017')}
    report = {'sessions': [], 'unmapped': {}, 'images': 0, 'negatives': 0, 'boxes': 0, 'leftOut': 0}
    img_id = ann_id = 0
    for split in coco:
        d = os.path.join(out, split)
        if os.path.isdir(d):
            shutil.rmtree(d)
        os.makedirs(d)
    for sid, path in zips:
        split = 'val2017' if is_val(sid, val_every, val_sessions) else 'train2017'
        with zipfile.ZipFile(path) as z:
            labels = json.loads(z.read('labels.json'))
            if labels.get('schema') != SCHEMA:
                log(f'{sid}: {path}: schema {labels.get("schema")!r}, not {SCHEMA}; skipped')
                continue
            names = set(z.namelist())
            row = {'sessionId': sid, 'split': split, 'reviewer': labels.get('reviewer'), 'at': labels.get('at'),
                   'images': 0, 'boxes': 0, 'leftOut': 0}
            for im in labels.get('images') or []:
                if not im.get('complete'):
                    continue
                member = 'images/' + im['file']
                ids = [cmap.id_of(b.get('code'), b.get('text')) for b in im.get('boxes') or []]
                missing = [cmap.key(b.get('code'), b.get('text')) or '(no code)'
                           for b, i in zip(im.get('boxes') or [], ids) if i is None]
                if missing or member not in names:
                    for k in missing:
                        report['unmapped'][k] = report['unmapped'].get(k, 0) + 1
                    row['leftOut'] += 1
                    continue
                data, w, h = _upright(z.read(member))
                img_id += 1
                stem = re.sub(r'[^A-Za-z0-9._-]+', '_', im.get('photoId') or os.path.splitext(os.path.basename(im['file']))[0])
                name = f'{re.sub(r"[^A-Za-z0-9._-]+", "_", sid)}_{stem}.jpg'
                with open(os.path.join(out, split, name), 'wb') as f:
                    f.write(data)
                coco[split]['images'].append({'id': img_id, 'file_name': name, 'width': w, 'height': h})
                row['images'] += 1
                for b, cid in zip(im.get('boxes') or [], ids):
                    x0, y0, x1, y1 = (max(0.0, min(1.0, float(v))) for v in b['box'])
                    x0, x1, y0, y1 = x0 * w, x1 * w, y0 * h, y1 * h
                    if x1 - x0 < 1 or y1 - y0 < 1:
                        continue
                    ann_id += 1
                    coco[split]['annotations'].append({
                        'id': ann_id, 'image_id': img_id, 'category_id': cid, 'iscrowd': 0,
                        'bbox': [round(x0, 2), round(y0, 2), round(x1 - x0, 2), round(y1 - y0, 2)],
                        'area': round((x1 - x0) * (y1 - y0), 2),
                    })
                    row['boxes'] += 1
                if not im.get('boxes'):
                    report['negatives'] += 1
        report['sessions'].append(row)
        for k in ('images', 'boxes', 'leftOut'):
            report[k] += row[k]
        log(f'{sid}: {split[:-4]}, {row["images"]} photos, {row["boxes"]} boxes, {row["leftOut"]} left out')
    os.makedirs(os.path.join(out, 'annotations'), exist_ok=True)
    for s, d in coco.items():
        with open(os.path.join(out, 'annotations', f'instances_{s}.json'), 'w', encoding='utf-8') as f:
            json.dump(d, f, ensure_ascii=False)
        log(f'{s}: {len(d["images"])} images, {len(d["annotations"])} boxes')
    with open(os.path.join(out, 'report.json'), 'w', encoding='utf-8') as f:
        json.dump(report, f, ensure_ascii=False, indent=1)
    if report['unmapped']:
        log('codes with no class (their photos left out): ' +
            ', '.join(f'{k} x{n}' for k, n in sorted(report['unmapped'].items(), key=lambda x: -x[1])))
    return report


# ----------------------------------------------------------------------------------------------- main

def _local(dir_):
    """Zips already on disk: their session id from labels.json."""
    found = {}
    for n in sorted(os.listdir(dir_)):
        if not n.lower().endswith('.zip'):
            continue
        p = os.path.join(dir_, n)
        with zipfile.ZipFile(p) as z:
            lab = json.loads(z.read('labels.json'))
        sid = lab.get('sessionId') or n
        if sid not in found or (lab.get('at') or '') > found[sid][0]:
            found[sid] = (lab.get('at') or '', p)
    return [(s, p) for s, (_, p) in sorted(found.items())]


class Server:
    """The two calls needed: the listing (GET <base>index.json?type=) and a download (GET <base><id>)."""

    def __init__(self, url, token):
        self.base = url.rstrip('/') + '/'
        self._token = token or None

    def _get(self, url):
        # own User-Agent: Cloudflare's edge refuses Python's default one (error 1010)
        h = {'Tus-Resumable': '1.0.0', 'User-Agent': 'poi-capture-fetch-dataset/1'}
        if self._token:
            h['Authorization'] = 'Bearer ' + self._token
        try:
            return urllib.request.urlopen(urllib.request.Request(url, headers=h), timeout=300)
        except urllib.error.HTTPError as e:
            if e.code in (401, 403):
                raise SystemExit(f'GET {url}: {e.code} (set POI_CLOUD_TOKEN or --token-file: a key with "read")')
            raise

    def index(self, type_):
        with self._get(self.base + 'index.json?' + urllib.parse.urlencode({'type': type_})) as r:
            return json.load(r).get('uploads', [])

    def download(self, upload_id, out_path):
        with self._get(self.base + urllib.parse.quote(upload_id)) as r, open(out_path + '.part', 'wb') as f:
            shutil.copyfileobj(r, f, 1 << 20)
        os.replace(out_path + '.part', out_path)


def _remote(a, cache):
    if not a.url:
        raise SystemExit('no server: --url or POI_CLOUD_URL (or --zips DIR)')
    token = open(a.token_file, encoding='utf-8').read().strip() if a.token_file else os.environ.get('POI_CLOUD_TOKEN')
    cloud = Server(a.url, token)
    picked = newest_per_session(cloud.index(TYPE))
    os.makedirs(cache, exist_ok=True)
    out = []
    for sid, u in picked.items():
        p = os.path.join(cache, re.sub(r'[^A-Za-z0-9._-]+', '_', u['id']) + '.zip')
        if not (os.path.exists(p) and os.path.getsize(p) == u.get('size')):
            print(f'{sid}: downloading {u["id"]} ({u.get("size")} B)')
            cloud.download(u['id'], p)
        out.append((sid, p))
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--out', required=True)
    ap.add_argument('--zips', help='a folder of training-set zips (instead of the server)')
    ap.add_argument('--url', default=os.environ.get('POI_CLOUD_URL'), help='tus endpoint, e.g. https://host/files/')
    ap.add_argument('--token-file', help='file holding the bearer token (else POI_CLOUD_TOKEN)')
    ap.add_argument('--val-every', type=int, default=5, help='~1 in N sessions to val (0: none)')
    ap.add_argument('--val-sessions', default='', help='comma-separated session ids that go to val')
    a = ap.parse_args(argv)
    zips = _local(a.zips) if a.zips else _remote(a, os.path.join(a.out, '_zips'))
    if not zips:
        print('no training sets')
        return 1
    build(zips, a.out, load_classes(), a.val_every, {s for s in a.val_sessions.split(',') if s})
    return 0


if __name__ == '__main__':
    sys.exit(main())
