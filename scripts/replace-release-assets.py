#!/usr/bin/env python3
"""Stage, verify, and swap the three assets of an existing GitHub release."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

NOTICE = '> macOS 提示：本次安装包使用 ad-hoc 开发签名，尚未经过 Apple 公证；首次启动可能被 Gatekeeper 阻止。\n\n'


class Release:
    def __init__(self, repo, tag, expected_commit):
        self.repo = repo
        self.tag = tag
        self.base = f'repos/{repo}/releases'
        self.expected_commit = expected_commit
        release = self.api(f'{self.base}/tags/{tag}')
        self.id = release['id']
        self.body = release.get('body') or ''
        if release.get('immutable') or release['tag_name'] != tag:
            raise ValueError('The requested release cannot be replaced')

    def tag_references(self):
        ref = f'refs/tags/{self.tag}'
        peeled_ref = ref + '^{}'
        # Read from the same Git remote used for the push. The REST response
        # can still contain the old ref immediately after a successful push.
        output = subprocess.check_output(
            ['git', 'ls-remote', '--exit-code', 'origin', ref, peeled_ref], text=True, timeout=60
        )
        refs = {name: sha for sha, name in (line.split() for line in output.splitlines())}
        return refs[ref], refs.get(peeled_ref, refs[ref])

    def verify_tag(self, expected_ref=None, *, previous_ref=None):
        raw_sha, commit_sha = self.tag_references()
        if expected_ref is not None:
            if raw_sha != expected_ref:
                raise RuntimeError(f'{self.tag} changed before the verified build could be promoted')
            return
        for delay in (1, 2, 4, 8):
            if commit_sha == self.expected_commit or raw_sha != previous_ref:
                break
            time.sleep(delay)
            raw_sha, commit_sha = self.tag_references()
        if commit_sha != self.expected_commit:
            raise RuntimeError(f'{self.tag} no longer points to build commit {self.expected_commit}')

    def move_tag(self, previous, target):
        ref = f'refs/tags/{self.tag}'
        # The workflow checkout supplies GITHUB_TOKEN so this push does not start another build.
        subprocess.run(['git', 'push', f'--force-with-lease={ref}:{previous}', 'origin', f'{target}:{ref}'],
                       check=True, timeout=60)

    @staticmethod
    def gh(*args, timeout=60):
        result = subprocess.run(['gh', *args], text=True, capture_output=True, timeout=timeout)
        if result.returncode:
            raise RuntimeError(result.stderr.strip() or f'gh exited with {result.returncode}')
        return result.stdout

    def api(self, endpoint, *args):
        output = self.gh('api', endpoint, *args)
        return json.loads(output) if output else None

    def assets(self):
        pages = self.api(f'{self.base}/{self.id}/assets?per_page=100', '--paginate', '--slurp')
        return {asset['name']: asset for page in pages for asset in page}

    def upload(self, path):
        self.gh('release', 'upload', self.tag, str(path), '--repo', self.repo, timeout=600)

    def rename(self, asset_id, name):
        self.api(f'{self.base}/assets/{asset_id}', '--method', 'PATCH', '-f', f'name={name}')

    def delete(self, asset_id):
        self.api(f'{self.base}/assets/{asset_id}', '--method', 'DELETE')

    def update_body(self, body):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'notes.md'
            path.write_text(body, encoding='utf-8')
            self.api(f'{self.base}/{self.id}', '--method', 'PATCH', '-F', f'body=@{path}')


def digest(path):
    with path.open('rb') as stream:
        return 'sha256:' + hashlib.file_digest(stream, 'sha256').hexdigest()


def verify(assets, names, expected):
    for final_name, remote_name in names.items():
        asset = assets.get(remote_name)
        checksum, size = expected[final_name]
        if not asset or asset['state'] != 'uploaded' or asset.get('digest') != checksum or asset['size'] != size:
            raise RuntimeError(f'Asset verification failed: {remote_name}')


def cleanup(release, names):
    try:
        assets = release.assets()
    except Exception as error:
        print(f'Could not list temporary assets for cleanup: {error}', file=sys.stderr)
        return
    for name in names:
        if name not in assets:
            continue
        try:
            release.delete(assets[name]['id'])
        except Exception as error:
            print(f'Could not clean up {name}: {error}', file=sys.stderr)


def replace(release, files, notarized, previous_tag_sha=None):
    if previous_tag_sha == release.expected_commit:
        previous_tag_sha = None
    release.verify_tag(previous_tag_sha)
    suffix = uuid4().hex
    staged = {name: f'tokmac-stage-{suffix}-{name}' for name in files}
    backups = {name: f'tokmac-backup-{suffix}-{name}' for name in files}
    expected = {name: (digest(path), path.stat().st_size) for name, path in files.items()}
    original = release.assets()
    touched = []
    notes_attempted = False
    tag_move_attempted = False
    try:
        # Upload and verify every new file before making any canonical URL unavailable.
        with tempfile.TemporaryDirectory() as directory:
            for name, path in files.items():
                staging_path = Path(directory) / staged[name]
                shutil.copyfile(path, staging_path)
                release.upload(staging_path)
        assets = release.assets()
        verify(assets, staged, expected)
        release.verify_tag(previous_tag_sha)

        for name in files:
            # Track the attempt before the PATCH, in case it takes effect but the response is lost.
            touched.append(name)
            if name in original:
                release.rename(original[name]['id'], backups[name])
            release.rename(assets[staged[name]]['id'], name)
        verify(release.assets(), {name: name for name in files}, expected)

        notes = release.body.replace(NOTICE, '')
        if not notarized:
            notes = NOTICE + notes
        if notes != release.body:
            notes_attempted = True
            release.update_body(notes)
        if previous_tag_sha:
            tag_move_attempted = True
            release.move_tag(previous_tag_sha, release.expected_commit)
        # Retain backups until the remote tag still matches after the swap.
        release.verify_tag(previous_ref=previous_tag_sha)
    except (Exception, KeyboardInterrupt):
        restored = True
        for name in reversed(touched):
            try:
                current = release.assets().get(name)
                if current and current['id'] == assets[staged[name]]['id']:
                    release.rename(current['id'], staged[name])
                if name in original:
                    release.rename(original[name]['id'], name)
            except Exception as error:
                restored = False
                print(f'Rollback failed for {name}. Recover using {backups[name]}: {error}', file=sys.stderr)
        if notes_attempted:
            try:
                release.update_body(release.body)
            except Exception as error:
                print(f'Could not restore original release notes: {error}', file=sys.stderr)
        if restored and tag_move_attempted:
            try:
                # The push may have succeeded even if the runner lost the response.
                if release.tag_references()[0] == release.expected_commit:
                    release.move_tag(release.expected_commit, previous_tag_sha)
            except Exception as error:
                restored = False
                print(f'Could not restore the original tag {previous_tag_sha}: {error}', file=sys.stderr)
        if restored:
            cleanup(release, staged.values())
        raise
    cleanup(release, backups.values())


def interrupted(_signum, _frame):
    raise KeyboardInterrupt()


def main():
    directory, tag, commit = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
    previous_tag_sha = (sys.argv[4] or None) if len(sys.argv) > 4 else None
    if not re.fullmatch(r'v\d+\.\d+\.\d+', tag) or not re.fullmatch(r'[0-9a-f]{40}', commit):
        raise ValueError('Invalid release tag or build SHA')
    if previous_tag_sha and not re.fullmatch(r'[0-9a-f]{40}', previous_tag_sha):
        raise ValueError('Invalid current tag SHA')
    version = tag.removeprefix('v')
    names = (f'TokMac-{version}.dmg', f'TokMac-Setup-{version}.exe', 'TokMac-Windows-Portable.zip')
    status = json.loads((directory / 'macos-release-status.json').read_text())
    signal.signal(signal.SIGTERM, interrupted)
    release = Release(os.environ['GITHUB_REPOSITORY'], tag, commit)
    replace(release, {name: directory / name for name in names}, status['notarized'], previous_tag_sha)
    print('Release assets swapped and verified.')


if __name__ == '__main__':
    try:
        main()
    except (Exception, KeyboardInterrupt) as error:
        raise SystemExit(f'Release assets could not be replaced: {error or "interrupted"}')
