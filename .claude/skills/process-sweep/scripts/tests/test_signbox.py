"""A sign's box on each photo it was seen on (signbox.py): the phone's box matched to the reader's sighting."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import signbox  # noqa: E402


def photo(pid, hints, w=2560, h=1440):
    return {'id': pid, 'width': w, 'height': h, 'orientation': 'landscape', 'signHints': hints}


def hint(code, box):
    x0, y0, x1, y1 = box
    return {'code': code, 'x': (x0 + x1) / 2, 'w': x1 - x0, 'h': y1 - y0, 'box': box}


class SignBoxTest(unittest.TestCase):
    def test_sighting_takes_the_matching_phone_box(self):
        # a round sign: the box is about as wide as tall in pixels (0.03 x 2560 = 77 px, 0.053 x 1440 = 77 px)
        photos = [photo('p0', [hint('P.102', [0.40, 0.30, 0.43, 0.353]), hint('W.207b', [0.70, 0.30, 0.73, 0.353])]),
                  photo('p1', []),
                  photo('p2', [hint('', [0.10, 0.20, 0.13, 0.253])])]
        sign = {'code': 'P.102', 'sightings': [{'photo': 2, 'x': 0.115}, {'photo': 0, 'x': 0.414}, {'photo': 1, 'x': 0.5},
                                               {'photo': 0, 'x': 0.42}]}
        files = {0: 'BEST1_#00_p0.jpg', 1: 'BEST2_#01_p1.jpg', 2: 'COVER_#02_p2.jpg'}
        boxes = signbox.sign_boxes(sign, photos, files)
        self.assertEqual([b['photoId'] for b in boxes], ['p0', 'p1', 'p2'])            # shooting order, once each
        self.assertEqual(boxes[0]['box'], [0.40, 0.30, 0.43, 0.353])
        self.assertEqual(boxes[0]['from'], 'phone')
        self.assertIsNone(boxes[1]['box'])                                              # no phone box: drawn by the reviewer
        self.assertEqual(boxes[2]['box'], [0.10, 0.20, 0.13, 0.253])                    # no code on the box, still the one at x
        self.assertEqual(boxes[2]['file'], 'COVER_#02_p2.jpg')

    def test_far_or_misshapen_boxes_do_not_count(self):
        photos = [photo('p0', [hint('P.102', [0.40, 0.30, 0.43, 0.353]),           # round, but far from x
                               hint('I.408', [0.60, 0.30, 0.70, 0.33])])]          # a wide board at x: not a round sign
        sign = {'code': 'P.102', 'sightings': [{'photo': 0, 'x': 0.65}]}
        self.assertIsNone(signbox.sign_boxes(sign, photos, {0: 'a.jpg'})[0]['box'])

    def test_photos_outside_the_folder_are_left_out(self):
        photos = [photo('p0', []), photo('p1', [])]
        sign = {'code': 'P.102', 'sightings': [{'photo': 0, 'x': 0.5}, {'photo': 1, 'x': 0.5}]}
        self.assertEqual([b['photoId'] for b in signbox.sign_boxes(sign, photos, {1: 'b.jpg'})], ['p1'])


if __name__ == '__main__':
    unittest.main()
