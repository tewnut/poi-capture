"""Which LLM read the photos: recorded in result.json, place.json readBy and the processed result's upload metadata
(ml plan item "record the model of every result")."""
import json
import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import cloud  # noqa: E402
import result  # noqa: E402


class ModelTest(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.env = os.environ.pop('POI_AGENT_MODEL', None)

    def tearDown(self):
        if self.env is not None:
            os.environ['POI_AGENT_MODEL'] = self.env
        else:
            os.environ.pop('POI_AGENT_MODEL', None)

    def write(self, name, doc):
        json.dump(doc, open(os.path.join(self.d, name), 'w', encoding='utf-8'))

    def test_given_kept_then_environment(self):
        self.assertIsNone(result.agent_model(self.d))
        os.environ['POI_AGENT_MODEL'] = ' claude-sonnet-5-5 '
        self.assertEqual(result.agent_model(self.d), 'claude-sonnet-5-5')
        # an earlier result.json of this folder wins over the environment
        self.write('result.json', {'processing': {'model': 'claude-fable-5-2'}})
        self.assertEqual(result.agent_model(self.d), 'claude-fable-5-2')
        # the build's sweep.json (written anew by every build) wins over an older result.json: a rebuild by another model
        self.write('sweep.json', {'processing': {'model': 'claude-opus-5-5'}})
        self.assertEqual(result.agent_model(self.d), 'claude-opus-5-5')
        # a build without a model leaves the earlier result's
        self.write('sweep.json', {'processing': {'model': None}})
        self.assertEqual(result.agent_model(self.d), 'claude-fable-5-2')
        # the one given wins over all; blank counts as none
        self.assertEqual(result.agent_model(self.d, 'claude-haiku-5-5'), 'claude-haiku-5-5')
        self.assertEqual(result.agent_model(self.d, '  '), 'claude-fable-5-2')
        self.assertEqual(len(result.agent_model(self.d, 'x' * 200)), 80)

    def test_command_line_and_read_by(self):
        self.assertEqual(result.model_arg(['build.py', 'w', 'o', '--model', 'claude-opus-5-5']), 'claude-opus-5-5')
        self.assertIsNone(result.model_arg(['build.py', 'w', 'o']))
        self.assertIsNone(result.model_arg(['build.py', '--model']))
        self.assertEqual(result.read_by('claude-opus-5-5'), 'claude-opus-5-5 (vision), from the photos in this folder')
        self.assertEqual(result.read_by(None), 'vision model, from the photos in this folder')

    def test_upload_metadata_names_the_model(self):
        z = os.path.join(self.d, 'r.zip')
        with zipfile.ZipFile(z, 'w') as f:
            f.writestr('ride/result.json', json.dumps({'processing': {'model': 'claude-opus-5-5', 'tool': result.TOOL},
                                                       'session': {'id': 's1', 'kind': 'sweep'}, 'places': []}))
        meta = cloud.decode_metadata(cloud.encode_metadata(
            cloud.push_metadata(cloud.read_session(z), 'r.zip', 'processed-result', None, None)))
        self.assertEqual(meta['model'], 'claude-opus-5-5')
        bare = cloud.decode_metadata(cloud.encode_metadata(cloud.push_metadata({}, 'r.zip', 'processed-result', 'x', None)))
        self.assertNotIn('model', bare)


if __name__ == '__main__':
    unittest.main()
