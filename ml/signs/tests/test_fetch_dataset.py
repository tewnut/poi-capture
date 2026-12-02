"""fetch_dataset.py: class mapping, choosing the newest set per session, COCO from a training-set zip.

    python -m unittest discover -s ml/signs/tests
"""
import io
import json
import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import fetch_dataset as fd  # noqa: E402


def jpeg(w, h, orientation=1):
    from PIL import Image
    im = Image.new('RGB', (w, h), (90, 120, 150))
    out = io.BytesIO()
    ex = Image.Exif()
    ex[0x0112] = orientation
    im.save(out, 'JPEG', exif=ex.tobytes())
    return out.getvalue()


class ClassMapTest(unittest.TestCase):
    def setUp(self):
        self.m = fd.ClassMap(fd.load_classes())

    def test_plain_and_spelling(self):
        self.assertEqual(self.m.id_of('W.224'), 0)
        self.assertEqual(self.m.id_of('w 224'), 0)
        self.assertEqual(self.m.id_of('P.102'), 2)
        self.assertEqual(self.m.id_of('W.205C'), 1)

    def test_speed_limits_by_text(self):
        self.assertEqual(self.m.id_of('P.127', '50'), 38)
        self.assertEqual(self.m.id_of('P.127', '60 km/h'), 39)
        self.assertIsNone(self.m.id_of('P.127', '70'))     # no such class
        self.assertIsNone(self.m.id_of('P.127', None))     # which one?
        self.assertEqual(fd.ClassMap.key('P.127', '70 km/h'), 'P.127 (70)')

    def test_plates_by_words_and_dataset_codes(self):
        self.assertEqual(self.m.id_of('S.505a', 'Xe máy'), 25)
        self.assertEqual(self.m.id_of('S.505a', 'xe  tải'), 30)
        self.assertEqual(self.m.id_of('Camera'), 31)
        self.assertEqual(self.m.id_of('P.117'), 16)

    def test_unknown(self):
        self.assertIsNone(self.m.id_of('I.999'))
        self.assertIsNone(self.m.id_of(''))


class ChoosingTest(unittest.TestCase):
    def test_newest_per_session(self):
        up = [
            {'id': 'a', 'complete': True, 'metadata': {'type': 'training-set', 'sessionId': 's1', 'createdAt': '2026-01-01'}},
            {'id': 'b', 'complete': True, 'metadata': {'type': 'training-set', 'sessionId': 's1', 'createdAt': '2026-02-01'}},
            {'id': 'c', 'complete': False, 'metadata': {'type': 'training-set', 'sessionId': 's1', 'createdAt': '2026-03-01'}},
            {'id': 'd', 'complete': True, 'metadata': {'type': 'raw-session', 'sessionId': 's2'}},
        ]
        self.assertEqual({s: u['id'] for s, u in fd.newest_per_session(up).items()}, {'s1': 'b'})

    def test_split_is_stable(self):
        self.assertEqual(fd.is_val('abc', 5), fd.is_val('abc', 5))
        self.assertTrue(fd.is_val('abc', 5, {'abc'}))
        self.assertFalse(fd.is_val('abc', 0))


class BuildTest(unittest.TestCase):
    def test_coco_from_zip(self):
        labels = {'schema': 'sign-labels/1', 'sessionId': 's1', 'reviewer': 'r', 'at': '2026-12-01T00:00:00Z',
                  'result': {'generatedAt': None}, 'images': [
                      # landscape, two signs
                      {'file': 'p1/COVER_#01_A.jpg', 'photoId': 'A', 'complete': True, 'boxes': [
                          {'code': 'P.102', 'text': None, 'box': [0.1, 0.2, 0.2, 0.4], 'place': 'p1', 'state': 'phone'},
                          {'code': 'P.127', 'text': '50', 'box': [0.5, 0.5, 0.6, 0.7], 'place': 'p2', 'state': 'moved'}]},
                      # a negative, stored sideways (EXIF 6: rotate to portrait)
                      {'file': 'p1/x_#02_B.jpg', 'photoId': 'B', 'complete': True, 'boxes': []},
                      # a code with no class: the photo is left out whole
                      {'file': 'p3/x_#03_C.jpg', 'photoId': 'C', 'complete': True, 'boxes': [
                          {'code': 'I.999', 'text': None, 'box': [0.1, 0.1, 0.2, 0.2], 'place': 'p3', 'state': 'added'}]},
                      # not complete: not used
                      {'file': 'p3/x_#04_D.jpg', 'photoId': 'D', 'complete': False, 'boxes': []},
                  ]}
        with tempfile.TemporaryDirectory() as t:
            zp = os.path.join(t, 'ts.zip')
            with zipfile.ZipFile(zp, 'w') as z:
                z.writestr('labels.json', json.dumps(labels))
                z.writestr('images/p1/COVER_#01_A.jpg', jpeg(200, 100))
                z.writestr('images/p1/x_#02_B.jpg', jpeg(200, 100, orientation=6))
                z.writestr('images/p3/x_#03_C.jpg', jpeg(200, 100))
                z.writestr('images/p3/x_#04_D.jpg', jpeg(200, 100))
            out = os.path.join(t, 'coco')
            rep = fd.build([('s1', zp)], out, fd.load_classes(), val_every=0, log=lambda *_: None)
            self.assertEqual((rep['images'], rep['boxes'], rep['negatives'], rep['leftOut']), (2, 2, 1, 1))
            self.assertEqual(rep['unmapped'], {'I.999': 1})
            with open(os.path.join(out, 'annotations', 'instances_train2017.json'), encoding='utf-8') as f:
                tr = json.load(f)
            by_name = {i['file_name']: i for i in tr['images']}
            self.assertEqual(set(by_name), {'s1_A.jpg', 's1_B.jpg'})
            self.assertEqual((by_name['s1_B.jpg']['width'], by_name['s1_B.jpg']['height']), (100, 200))
            anns = sorted(tr['annotations'], key=lambda a: a['category_id'])
            self.assertEqual([a['category_id'] for a in anns], [2, 38])
            self.assertEqual(anns[0]['bbox'], [20.0, 20.0, 20.0, 20.0])
            for n in by_name:
                self.assertTrue(os.path.exists(os.path.join(out, 'train2017', n)))


if __name__ == '__main__':
    unittest.main()
