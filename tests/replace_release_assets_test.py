import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('replace_release_assets', ROOT / 'scripts/replace-release-assets.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class FakeRelease:
    def __init__(self, files, body='Original release notes\n'):
        self.body = self.current_body = body
        self.current = {
            index: {'id': index, 'name': name, 'digest': 'original', 'size': 1, 'state': 'uploaded'}
            for index, name in enumerate(files, 1)
        }
        self.uploads = 0
        self.fail_upload_at = None
        self.corrupt_upload = False
        self.fail_when_promoting = None
        self.fail_when_updating_body = False
        self.tag_checks = 0
        self.moved_tag_at = None
        self.expected_commit = self.tag_sha = 'new-sha'
        self.tag_moves = []
        self.fail_when_moving_tag = False

    def verify_tag(self, expected_ref=None, *, previous_ref=None):
        self.tag_checks += 1
        if self.tag_checks == self.moved_tag_at or self.tag_sha != (expected_ref or self.expected_commit):
            raise RuntimeError('tag moved away from expected build')

    def tag_references(self):
        return self.tag_sha, self.tag_sha

    def move_tag(self, previous, target):
        if self.tag_sha != previous:
            raise RuntimeError('tag lease lost')
        self.tag_moves.append((previous, target))
        self.tag_sha = target
        if self.fail_when_moving_tag:
            self.fail_when_moving_tag = False
            raise RuntimeError('tag push response lost')

    def assets(self):
        return {record['name']: dict(record) for record in self.current.values()}

    def upload(self, path):
        self.uploads += 1
        index = max(self.current) + 1
        self.current[index] = {
            'name': path.name, 'digest': 'corrupt' if self.corrupt_upload else module.digest(path),
            'size': path.stat().st_size, 'state': 'uploaded', 'id': index,
        }
        if self.uploads == self.fail_upload_at:
            raise RuntimeError('upload response lost')

    def rename(self, asset_id, name):
        if any(record['id'] != asset_id and record['name'] == name for record in self.current.values()):
            raise RuntimeError('name already exists')
        self.current[asset_id]['name'] = name
        if name == self.fail_when_promoting:
            self.fail_when_promoting = None
            raise RuntimeError('rename response lost')

    def delete(self, asset_id):
        del self.current[asset_id]

    def update_body(self, body):
        self.current_body = body
        if self.fail_when_updating_body:
            self.fail_when_updating_body = False
            raise RuntimeError('notes response lost')


class ReplaceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.files = {}
        for name in ['TokMac-1.0.0.dmg', 'TokMac-Setup-1.0.0.exe', 'TokMac-Windows-Portable.zip']:
            path = Path(directory.name) / name
            path.write_text(name)
            self.files[name] = path
        self.release = FakeRelease(self.files)
        self.original = self.release.assets()

    def test_upload_failure_preserves_all_original_assets(self):
        self.release.fail_upload_at = 2
        with self.assertRaisesRegex(RuntimeError, 'upload response lost'):
            module.replace(self.release, self.files, notarized=False)
        self.assertEqual(self.release.assets(), self.original)
        self.assertEqual(self.release.current_body, self.release.body)

    def test_bad_staged_digest_preserves_all_original_assets(self):
        self.release.corrupt_upload = True
        with self.assertRaisesRegex(RuntimeError, 'Asset verification failed'):
            module.replace(self.release, self.files, notarized=False)
        self.assertEqual(self.release.assets(), self.original)

    def test_rename_failure_after_remote_change_restores_original_assets(self):
        self.release.fail_when_promoting = list(self.files)[1]
        with self.assertRaisesRegex(RuntimeError, 'rename response lost'):
            module.replace(self.release, self.files, notarized=False)
        self.assertEqual(self.release.assets(), self.original)

    def test_notes_failure_restores_original_assets_and_notes(self):
        self.release.fail_when_updating_body = True
        with self.assertRaisesRegex(RuntimeError, 'notes response lost'):
            module.replace(self.release, self.files, notarized=False)
        self.assertEqual(self.release.assets(), self.original)
        self.assertEqual(self.release.current_body, self.release.body)

    def test_success_keeps_canonical_names_and_removes_backups(self):
        module.replace(self.release, self.files, notarized=False)
        assets = self.release.assets()
        self.assertEqual(set(assets), set(self.files))
        self.assertEqual(self.release.current_body, module.NOTICE + self.release.body)
        for name, path in self.files.items():
            self.assertEqual(assets[name]['digest'], module.digest(path))
            self.assertNotEqual(assets[name]['id'], self.original[name]['id'])

    def test_notarized_package_removes_previous_development_notice(self):
        release = FakeRelease(self.files, '# Notes\n\n' + module.NOTICE + 'Original release notes\n')
        module.replace(release, self.files, notarized=True)
        self.assertEqual(release.current_body, '# Notes\n\nOriginal release notes\n')

    def test_tag_move_during_upload_leaves_previous_assets_in_place(self):
        self.release.moved_tag_at = 2
        with self.assertRaisesRegex(RuntimeError, 'tag moved'):
            module.replace(self.release, self.files, notarized=False)
        self.assertEqual(self.release.assets(), self.original)

    def test_tag_move_during_swap_rolls_back_assets_and_notes(self):
        self.release.moved_tag_at = 3
        with self.assertRaisesRegex(RuntimeError, 'tag moved'):
            module.replace(self.release, self.files, notarized=False)
        self.assertEqual(self.release.assets(), self.original)
        self.assertEqual(self.release.current_body, self.release.body)

    def test_republish_can_move_the_tag_after_verifying_new_assets(self):
        self.release.tag_sha = 'old-sha'
        module.replace(self.release, self.files, notarized=False, previous_tag_sha='old-sha')
        self.assertEqual(self.release.tag_moves, [('old-sha', 'new-sha')])
        self.assertEqual(set(self.release.assets()), set(self.files))

    def test_bad_upload_does_not_move_the_tag(self):
        self.release.tag_sha = 'old-sha'
        self.release.corrupt_upload = True
        with self.assertRaisesRegex(RuntimeError, 'Asset verification failed'):
            module.replace(self.release, self.files, notarized=False, previous_tag_sha='old-sha')
        self.assertEqual(self.release.tag_moves, [])
        self.assertEqual(self.release.assets(), self.original)

    def test_lost_tag_push_response_restores_the_tag_and_original_attachments(self):
        self.release.tag_sha = 'old-sha'
        self.release.fail_when_moving_tag = True
        with self.assertRaisesRegex(RuntimeError, 'tag push response lost'):
            module.replace(self.release, self.files, notarized=False, previous_tag_sha='old-sha')
        self.assertEqual(self.release.tag_moves, [('old-sha', 'new-sha'), ('new-sha', 'old-sha')])
        self.assertEqual(self.release.assets(), self.original)
        self.assertEqual(self.release.current_body, self.release.body)

    def test_preflight_rejects_an_unexpected_tag_before_uploading(self):
        self.release.tag_sha = 'changed-sha'
        with self.assertRaisesRegex(RuntimeError, 'tag moved'):
            module.replace(self.release, self.files, notarized=False, previous_tag_sha='old-sha')
        self.assertEqual(self.release.uploads, 0)
        self.assertEqual(self.release.tag_sha, 'changed-sha')

    def test_remote_annotated_tag_resolves_to_build_commit(self):
        release = object.__new__(module.Release)
        release.tag = 'v1.0.0'
        release.expected_commit = 'build-sha'
        output = 'tag-sha\trefs/tags/v1.0.0\nbuild-sha\trefs/tags/v1.0.0^{}\n'
        with patch.object(module.subprocess, 'check_output', return_value=output):
            release.verify_tag(expected_ref='tag-sha')
            release.verify_tag()
            release.expected_commit = 'different-sha'
            with self.assertRaisesRegex(RuntimeError, 'no longer points'):
                release.verify_tag()

    def test_existing_tag_value_is_rechecked_after_push(self):
        release = object.__new__(module.Release)
        release.tag = 'v1.0.0'
        release.expected_commit = 'new-sha'
        output = ['old-sha\trefs/tags/v1.0.0\n', 'new-sha\trefs/tags/v1.0.0\n']
        with patch.object(module.subprocess, 'check_output', side_effect=output) as git, \
                patch.object(module.time, 'sleep') as sleep:
            release.verify_tag(previous_ref='old-sha')
            self.assertEqual(git.call_count, 2)
            sleep.assert_called_once_with(1)


if __name__ == '__main__':
    unittest.main()
