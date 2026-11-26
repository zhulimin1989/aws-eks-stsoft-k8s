import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('provision', Path(__file__).with_name('provision-studio-plaza-secret.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class CredentialsTest(unittest.TestCase):
    def test_distinct_keys_and_environment_isolation(self):
        first = module.build_data({}, {}, None)
        second = module.build_data({}, {}, None)
        self.assertNotEqual(first['partner-key'], first['workspace-key'])
        self.assertNotEqual(first['partner-key'], second['partner-key'])
        self.assertIn((first['partner-key'], module.LABEL), module.partner_entries(first['partner-api-keys']))

    def test_preserves_existing_consumers_and_workspace_key(self):
        result = module.build_data({'PARTNER_API_KEYS': 'a:other,b:raytone-studio', 'WORKSPACE_API_KEY': 'existing'}, {}, None)
        self.assertEqual(result, {'partner-key': 'b', 'partner-api-keys': 'a:other,b:raytone-studio', 'workspace-key': 'existing'})

    def test_reuses_studio_key(self):
        result = module.build_data({}, {'PLAZA_PARTNER_KEY': 'partner', 'PLAZA_WORKSPACE_KEY': 'workspace'}, None)
        self.assertEqual(result['partner-key'], 'partner')
        self.assertEqual(result['workspace-key'], 'workspace')

    def test_idempotent(self):
        existing = module.build_data({}, {}, None)
        self.assertEqual(module.build_data({}, {}, existing), existing)

    def test_refuses_conflicting_existing_keys(self):
        for plaza, studio in [
            ({'WORKSPACE_API_KEY': 'a'}, {'PLAZA_WORKSPACE_KEY': 'b'}),
            ({'PARTNER_API_KEYS': 'a:raytone-studio'}, {'PLAZA_PARTNER_KEY': 'b'}),
            ({'PARTNER_API_KEYS': 'a:other'}, {'PLAZA_PARTNER_KEY': 'a'}),
        ]:
            with self.assertRaises(ValueError):
                module.build_data(plaza, studio, None)

    def test_refuses_incomplete_or_mismatched_shared_secret(self):
        for existing in [{}, {'partner-key': 'a', 'workspace-key': 'b', 'partner-api-keys': 'c:raytone-studio'}]:
            with self.assertRaises(ValueError):
                module.build_data({}, {}, existing)


if __name__ == '__main__':
    unittest.main()
