import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / '.github/workflows'
PACKAGES = (WORKFLOWS / 'linux-packages.yml').read_text()
SIGN = (WORKFLOWS / 'release-sign.yml').read_text()
NAMES = [
    'mouthtype-linux_1.2.3-1_amd64.deb',
    'mouthtype-linux-desktop_1.2.3-1_all.deb',
    'mouthtype-linux-1.2.3-1.fc44.x86_64.rpm',
    'mouthtype-linux-desktop-1.2.3-1.fc44.noarch.rpm',
]
NEEDED = ['.github/workflows/linux-packages.yml',
          'packaging/debian/build-deb.sh', 'packaging/debian/test-install.sh',
          'packaging/rpm/build-rpm.sh', 'packaging/rpm/test-install.sh']
# Stands in for gh: answers `api` from a release fixture through the real jq, serves asset downloads by
# id and records uploads.
FAKE_GH = '''#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = api ] && [ "$3" = --jq ]; then
  exec jq -r "$4" "$FAKE_RELEASE"
fi
if [ "$1 $2 $3" = "api -H Accept: application/octet-stream" ]; then
  exec cat "$FAKE_ASSETS/${4##*/}"
fi
if [ "$1 $2" = "release upload" ]; then
  printf '%s\\n' "$@" > "$FAKE_UPLOAD"
  exit 0
fi
echo "unexpected gh $*" >&2
exit 9
'''


def job_block(text, job):
    match = re.search(rf'^  {re.escape(job)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)', text, re.S | re.M)
    if match is None:
        raise AssertionError(f'job {job} not found')
    return match.group(1)


def run_script(job, step, workflow=PACKAGES):
    block = job_block(workflow, job)
    match = re.search(rf'^      - name: {re.escape(step)}\n.*?^        run: \|\n((?:(?:          [^\n]*)?\n)+)',
                      block + '\n', re.S | re.M)
    if match is None:
        raise AssertionError(f'step {step} not found')
    return textwrap.dedent(match.group(1))


def digest(data):
    return 'sha256:' + hashlib.sha256(data).hexdigest()


class FakeGitHub(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='mouthtype-linux-packages-')
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        fake = self.directory / 'bin/gh'
        fake.parent.mkdir()
        fake.write_text(FAKE_GH)
        fake.chmod(0o755)
        self.release = self.directory / 'release.json'
        self.uploaded = self.directory / 'uploaded.txt'
        self.environment = {
            **os.environ, 'PATH': f"{fake.parent}{os.pathsep}{os.environ['PATH']}",
            'FAKE_RELEASE': str(self.release), 'FAKE_UPLOAD': str(self.uploaded),
            'GITHUB_REPOSITORY': 'CodesWhat/mouthtype',
        }

    def bash(self, script, cwd, **extra):
        return subprocess.run(['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c', script], cwd=cwd,
                              env={**self.environment, **extra}, capture_output=True, text=True, timeout=60)

    def publish(self, assets):
        self.release.write_text(json.dumps({'assets': assets}))


class UploadTests(FakeGitHub):
    def setUp(self):
        super().setUp()
        self.packages = self.directory / 'packages'
        self.packages.mkdir()
        self.files = {}
        for name in NAMES:
            data = f'contents of {name}'.encode()
            (self.packages / name).write_bytes(data)
            checksum = f'{hashlib.sha256(data).hexdigest()}  {name}\n'.encode()
            self.files[name] = data
            self.files[name + '.sha256'] = checksum

    def asset(self, name, data=None, state='uploaded'):
        return {'name': name, 'state': state, 'digest': digest(self.files[name] if data is None else data)}

    def upload(self):
        script = run_script('upload', 'Attach the packages and checksums, never overwriting')
        return self.bash(script, self.directory, RELEASE_TAG='v1.2.3', PACKAGE_DIR=str(self.packages))

    def uploaded_names(self):
        if not self.uploaded.exists():
            return []
        arguments = self.uploaded.read_text().split('\n')[:-1]
        self.assertEqual(arguments[:5], ['release', 'upload', 'v1.2.3', '--repo', 'CodesWhat/mouthtype'])
        self.assertNotIn('--clobber', arguments)
        return arguments[5:]

    def test_missing_assets_are_uploaded_with_checksums(self):
        self.publish([{'name': 'Mouthtype-1.2.3-macos-arm64.zip', 'state': 'uploaded', 'digest': None}])
        result = self.upload()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(self.uploaded_names()), sorted(self.files))
        for name, data in self.files.items():
            self.assertEqual((self.packages / name).read_bytes(), data)

    def test_same_digest_passes_and_only_the_missing_files_are_uploaded(self):
        present = [NAMES[0], NAMES[0] + '.sha256', NAMES[2]]
        self.publish([self.asset(name) for name in present])
        result = self.upload()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(self.uploaded_names()), sorted(set(self.files) - set(present)))

    def test_everything_already_there_uploads_nothing(self):
        self.publish([self.asset(name) for name in self.files])
        result = self.upload()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.uploaded.exists())

    def test_different_or_unfinished_asset_fails_and_nothing_is_uploaded(self):
        cases = {
            'different package': self.asset(NAMES[3], b'someone else'),
            'different checksum': self.asset(NAMES[3] + '.sha256', b'someone else'),
            'unfinished upload': self.asset(NAMES[3], state='starter'),
            'no digest': {'name': NAMES[3], 'state': 'uploaded', 'digest': None},
        }
        for label, asset in cases.items():
            with self.subTest(label):
                self.publish([asset])
                result = self.upload()
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('not overwritten', result.stdout)
                self.assertFalse(self.uploaded.exists())

    def test_a_missing_package_uploads_nothing(self):
        (self.packages / NAMES[1]).unlink()
        self.publish([])
        self.assertEqual(self.upload().returncode, 1)
        self.assertFalse(self.uploaded.exists())


class PlanTests(FakeGitHub):
    def setUp(self):
        super().setUp()
        self.source = self.directory / 'source'
        (self.source / 'packaging').mkdir(parents=True)
        for name in NEEDED:
            path = self.source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('')
        self.publish([])
        self.version('1.2.3')

    def version(self, display):
        (self.source / 'packaging/Version.plist').write_text(
            '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
            f'<key>MouthtypeDisplayVersion</key><string>{display}</string></dict></plist>')
        git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'commit.gpgsign=false',
               '-c', 'core.hooksPath=/dev/null']
        for command in (['init', '-q'], ['add', '-A'], ['commit', '-q', '--allow-empty', '-m', 'release']):
            subprocess.run(git + command, cwd=self.source, check=True, timeout=30)

    def plan(self, tag):
        output = self.directory / 'output.txt'
        output.write_text('')
        result = self.bash(run_script('plan', 'Decide what to build'), self.source,
                           RELEASE_TAG=tag, GITHUB_OUTPUT=str(output))
        return result, dict(line.split('=', 1) for line in output.read_text().splitlines())

    def test_release_and_prerelease_versions(self):
        for tag, version in (('v1.2.3', '1.2.3-1'), ('v1.2.3-alpha.4', '1.2.3~alpha.4-1'),
                             ('v1.2.3-rc-2', '1.2.3~rc.2-1')):
            with self.subTest(tag):
                self.version(tag[1:])
                result, output = self.plan(tag)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual((output['build'], output['version']), ('true', version))
                self.assertRegex(output['commit'], '^[0-9a-f]{40}$')
                self.assertRegex(output['epoch'], '^[0-9]+$')

    def test_tag_must_match_version_plist(self):
        result, output = self.plan('v1.2.4')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('says 1.2.3', result.stderr)
        self.assertEqual(output, {})

    def test_unexpected_tag_stops(self):
        result, _ = self.plan('v1.2.3; echo injected')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('\ninjected', result.stdout)

    def test_tag_without_packaging_is_skipped_with_a_message(self):
        # The workflow is missing from releases made before packages were published.
        for name in NEEDED:
            with self.subTest(name):
                (self.source / name).unlink()
                result, output = self.plan('v1.2.3')
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, {'build': 'false'})
                self.assertIn(f'has no Linux packaging ({name} is missing)', result.stdout)
                (self.source / name).write_text('')

    def test_complete_release_is_not_rebuilt_but_a_partial_one_is(self):
        assets = [{'name': name + suffix, 'state': 'uploaded'} for name in NAMES for suffix in ('', '.sha256')]
        self.publish(assets)
        self.assertEqual(self.plan('v1.2.3')[1]['build'], 'false')
        self.publish(assets[:-1])
        self.assertEqual(self.plan('v1.2.3')[1]['build'], 'true')

    def test_complete_prerelease_is_found_under_its_published_names(self):
        self.version('1.2.3-rc.1')
        self.publish([{'name': name.replace('1.2.3', '1.2.3.rc.1') + suffix, 'state': 'uploaded'}
                      for name in NAMES for suffix in ('', '.sha256')])
        self.assertEqual(self.plan('v1.2.3-rc.1')[1]['build'], 'false')


# Stands in for cosign: a bundle records the digest it signed and who signed it, and every call is logged.
FAKE_COSIGN = '''#!/usr/bin/env python3
import hashlib, json, os, re, sys
command, *arguments = sys.argv[1:]
with open(os.environ['FAKE_COSIGN_LOG'], 'a') as log:
    log.write(json.dumps(sys.argv[1:]) + '\\n')
options = dict(zip(arguments, arguments[1:]))
with open(arguments[-1], 'rb') as file:
    signed = hashlib.sha256(file.read()).hexdigest()
if command == 'sign-blob':
    with open(options['--bundle'], 'w') as bundle:
        json.dump({'sha256': signed, 'identity': os.environ['FAKE_IDENTITY'],
                   'issuer': 'https://token.actions.githubusercontent.com'}, bundle)
elif command == 'verify-blob':
    with open(options['--bundle']) as file:
        bundle = json.load(file)
    valid = (bundle['sha256'] == signed and bundle['issuer'] == options['--certificate-oidc-issuer']
             and re.search(options['--certificate-identity-regexp'], bundle['identity']))
    sys.exit(0 if valid else 1)
else:
    sys.exit(9)
'''
IDENTITY = 'https://github.com/CodesWhat/mouthtype/.github/workflows/release-sign.yml@refs/tags/v1.2.3'
ISSUER = 'https://token.actions.githubusercontent.com'


class SignTests(FakeGitHub):
    def setUp(self):
        super().setUp()
        cosign = self.directory / 'bin/cosign'
        cosign.write_text(FAKE_COSIGN)
        cosign.chmod(0o755)
        self.served = self.directory / 'served'
        self.served.mkdir()
        self.runner = self.directory / 'runner'
        self.log = self.directory / 'cosign.log'
        self.assets = []
        self.environment.update(FAKE_ASSETS=str(self.served), FAKE_COSIGN_LOG=str(self.log),
                                FAKE_IDENTITY=IDENTITY, RUNNER_TEMP=str(self.runner), RELEASE_TAG='v1.2.3')

    def add(self, name, data=None, state='uploaded'):
        identifier = 100 + len(self.assets)
        self.assets.append({'id': identifier, 'name': name, 'state': state})
        # An unfinished asset has no bytes to serve, so downloading it fails.
        if state == 'uploaded':
            (self.served / str(identifier)).write_bytes(f'contents of {name}'.encode() if data is None else data)

    def add_bundle(self, name, signed=None, identity=IDENTITY, issuer=ISSUER, state='uploaded'):
        signed = f'contents of {name}'.encode() if signed is None else signed
        bundle = {'sha256': hashlib.sha256(signed).hexdigest(), 'identity': identity, 'issuer': issuer}
        self.add(name + '.sigstore.json', json.dumps(bundle).encode(), state)

    def sign(self):
        self.publish(self.assets)
        output = ''
        for step in ('Download release assets', 'Sign assets', 'Upload signature bundles'):
            result = self.bash(run_script('sign', step, SIGN), self.directory)
            output += result.stdout + result.stderr
            if result.returncode != 0:
                break
        return result.returncode, output

    def calls(self, command):
        if not self.log.exists():
            return []
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        return [call for call in calls if call[0] == command]

    def signed(self):
        return sorted(Path(call[-1]).name for call in self.calls('sign-blob'))

    def uploaded_bundles(self):
        if not self.uploaded.exists():
            return []
        arguments = self.uploaded.read_text().split('\n')[:-1]
        self.assertEqual(arguments[:6], ['release', 'upload', 'v1.2.3', '--repo', 'CodesWhat/mouthtype', '--clobber'])
        return sorted(Path(argument).name for argument in arguments[6:])

    def test_an_unfinished_asset_is_skipped_with_a_warning_and_the_rest_are_signed(self):
        self.add('Mouthtype.dmg')
        self.add('half [1] *.deb', state='starter')
        self.add('notes [1].txt')
        code, output = self.sign()
        self.assertEqual(code, 0, output)
        self.assertIn('::warning::Skipping unfinished asset half [1] *.deb (state starter)', output)
        self.assertEqual(self.signed(), ['Mouthtype.dmg', 'notes [1].txt'])
        self.assertEqual(self.uploaded_bundles(), ['Mouthtype.dmg.sigstore.json', 'notes [1].txt.sigstore.json'])
        self.assertEqual((self.runner / 'assets/notes [1].txt').read_bytes(), b'contents of notes [1].txt')

    def test_bundles_that_verify_are_kept_and_nothing_is_uploaded(self):
        for name in ('Mouthtype.dmg', 'Mouthtype.zip'):
            self.add(name)
            self.add_bundle(name)
        code, output = self.sign()
        self.assertEqual(code, 0, output)
        self.assertIn('nothing is signed', output)
        self.assertIn('No new signature bundles to upload', output)
        self.assertEqual(self.signed(), [])
        self.assertEqual(len(self.calls('verify-blob')), 2)
        self.assertFalse(self.uploaded.exists())

    def test_only_an_asset_without_a_good_bundle_is_signed_and_uploaded(self):
        cases = {
            'missing': None,
            'other bytes': {'signed': b'an earlier build'},
            'other workflow': {'identity': IDENTITY.replace('release-sign', 'other')},
            'other repository': {'identity': IDENTITY.replace('CodesWhat', 'someone')},
            'other issuer': {'issuer': 'https://oauth2.sigstore.dev/auth'},
            'unfinished bundle': {'state': 'starter'},
        }
        for label, bundle in cases.items():
            with self.subTest(label):
                self.assets = []
                shutil.rmtree(self.runner, ignore_errors=True)
                self.log.unlink(missing_ok=True)
                self.uploaded.unlink(missing_ok=True)
                self.add('good.dmg')
                self.add_bundle('good.dmg')
                self.add('bad.deb')
                if bundle is not None:
                    self.add_bundle('bad.deb', **bundle)
                code, output = self.sign()
                self.assertEqual(code, 0, output)
                self.assertEqual(self.signed(), ['bad.deb'])
                self.assertEqual(self.uploaded_bundles(), ['bad.deb.sigstore.json'])

    def test_signing_runs_from_main_or_a_release_tag_only(self):
        script = run_script('sign', 'Validate tag', SIGN)
        for ref, allowed in (('refs/heads/main', True), ('refs/tags/v1.2.3', True), ('refs/heads/dev/v0.8.0', False),
                             ('refs/heads/main-2', False), ('refs/heads/refs/heads/main', False)):
            with self.subTest(ref):
                result = self.bash(script, self.directory, GITHUB_REF=ref)
                self.assertEqual(result.returncode == 0, allowed, result.stdout)

    def test_a_dispatched_signature_from_main_is_kept(self):
        self.add('a.dmg')
        self.add_bundle('a.dmg', identity=IDENTITY.replace('tags/v1.2.3', 'heads/main'))
        code, output = self.sign()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.signed(), [])

    def test_nothing_uploaded_to_sign_fails(self):
        cases = {'no assets': [], 'only unfinished': [('a.dmg', 'starter')],
                 'only a bundle': [('a.dmg.sigstore.json', 'uploaded')]}
        for label, assets in cases.items():
            with self.subTest(label):
                self.assets = []
                shutil.rmtree(self.runner, ignore_errors=True)
                for name, state in assets:
                    self.add(name, state=state)
                code, output = self.sign()
                self.assertEqual(code, 1, output)
                self.assertIn('has no assets to sign', output)
                self.assertEqual(self.signed(), [])
                self.assertFalse(self.uploaded.exists())

    def test_a_bundle_is_never_signed_or_attested(self):
        self.add('a.dmg')
        self.add_bundle('a.dmg', signed=b'stale')
        self.add_bundle('removed.zip')
        code, output = self.sign()
        self.assertEqual(code, 0, output)
        self.assertEqual(self.signed(), ['a.dmg'])
        self.assertEqual(sorted(path.name for path in (self.runner / 'assets').iterdir()), ['a.dmg'])
        self.assertIn('subject-path: ${{ runner.temp }}/assets/*\n', job_block(SIGN, 'sign'))

    def test_a_kept_bundle_is_checked_the_way_the_docs_say(self):
        self.add('a.dmg')
        self.add_bundle('a.dmg')
        self.sign()
        options = self.calls('verify-blob')[0]
        identity = options[options.index('--certificate-identity-regexp') + 1]
        issuer = options[options.index('--certificate-oidc-issuer') + 1]
        for name in ('docs/SECURITY.md', 'docs/RELEASING.md'):
            text = (ROOT / name).read_text()
            self.assertIn(f"--certificate-identity-regexp '{identity}'", text)
            self.assertIn(f'--certificate-oidc-issuer {issuer}', text)


# Stands in for sha256sum -c: every named checksum file has to exist and match.
FAKE_SHA256SUM = '''#!/usr/bin/env python3
import hashlib, sys
failed = False
for name in sys.argv[2:]:
    try:
        with open(name) as file:
            expected, target = file.read().split()
        with open(target, 'rb') as file:
            failed |= hashlib.sha256(file.read()).hexdigest() != expected
    except OSError:
        failed = True
sys.exit(1 if failed else 0)
'''


class GuideInstallTests(FakeGitHub):
    def setUp(self):
        super().setUp()
        for name, script in (('sha256sum', FAKE_SHA256SUM),
                             ('sudo', '#!/usr/bin/env bash\necho "$*" >> "$FAKE_UPLOAD"\n'),
                             ('mouthtype-linux-setup', '#!/usr/bin/env bash\necho setup >> "$FAKE_UPLOAD"\n')):
            path = self.directory / 'bin' / name
            path.write_text(script)
            path.chmod(0o755)

    def test_nothing_is_installed_or_set_up_unless_every_package_has_a_good_checksum(self):
        for guide in ('docs/guides/linux.md', 'docs/guides/linux-gnome-kde.md'):
            blocks = [block for block in re.findall(r'^```bash\n(.*?)^```', (ROOT / guide).read_text(), re.S | re.M)
                      if 'sha256sum' in block]
            self.assertEqual(len(blocks), 3, guide)
            for block in blocks:
                self.assertTrue(block.endswith(' &&\n  mouthtype-linux-setup\n'), block)
                install = next(line for line in block.splitlines() if 'sudo ' in line)
                packages = [name for name in NAMES
                            if any(Path(name).match(word[2:]) for word in install.split() if word.startswith('./'))]
                self.assertEqual(len(packages), install.count('./'), install)
                for missing in [None, *packages]:
                    with self.subTest(guide=guide, install=install, missing=missing):
                        directory = Path(tempfile.mkdtemp(dir=self.directory))
                        for name in packages:
                            data = name.encode()
                            (directory / name).write_bytes(data)
                            if name != missing:
                                (directory / (name + '.sha256')).write_text(
                                    f'{hashlib.sha256(data).hexdigest()}  {name}\n')
                        self.uploaded.unlink(missing_ok=True)
                        # Without -e, as when the lines are pasted into a terminal.
                        subprocess.run(['bash', '--noprofile', '--norc', '-c', block], cwd=directory,
                                       env=self.environment, capture_output=True, timeout=60)
                        ran = self.uploaded.read_text().splitlines() if self.uploaded.exists() else []
                        self.assertEqual([line.split()[0] for line in ran],
                                         [] if missing else [install.split()[1], 'setup'])


class WorkflowShapeTests(unittest.TestCase):
    def test_the_rpm_build_host_is_fixed(self):
        script = (ROOT / 'packaging/rpm/build-rpm.sh').read_text()
        self.assertIn('--define "_buildhost mouthtype.invalid"', script)

    def test_a_linux_failure_cannot_stop_the_mac_files_being_signed(self):
        block = job_block(SIGN, 'sign')
        self.assertIn('    needs: linux-packages\n', block)
        self.assertIn('    if: ${{ !cancelled() }}\n', block)
        self.assertNotIn('continue-on-error', SIGN + PACKAGES)
        caller = job_block(SIGN, 'linux-packages')
        self.assertIn('uses: ./.github/workflows/linux-packages.yml', caller)
        self.assertIn('tag: ${{ github.event.release.tag_name || inputs.tag }}', caller)

    def test_only_the_upload_job_can_write_and_it_runs_no_repo_code(self):
        self.assertIn('\npermissions: {}\n', PACKAGES)
        self.assertEqual(PACKAGES.count(': write'), 1)
        upload = job_block(PACKAGES, 'upload')
        self.assertIn('contents: write', upload)
        self.assertNotIn('actions/checkout', upload)
        self.assertNotIn('packaging/', upload)
        self.assertIn('needs: [debian, debian-desktop, fedora]', upload)

    def test_values_reach_scripts_through_env(self):
        for job, step in (('plan', 'Decide what to build'),
                          ('upload', 'Attach the packages and checksums, never overwriting')):
            self.assertNotIn('${{', run_script(job, step))
        for line in re.findall(r'^ +run: (?!\|)(.*)$', PACKAGES, re.M):
            self.assertNotIn('${{', line)
        for block in re.findall(r'^        run: \|\n((?:(?:          .*)?\n)+)', PACKAGES, re.M):
            self.assertNotIn('${{', block)

    def test_images_and_actions_match_the_linux_desktop_workflow(self):
        desktop = (WORKFLOWS / 'linux-desktop.yml').read_text()
        images = re.findall(r'[a-z]+:[0-9.]+@sha256:[0-9a-f]{64}', PACKAGES)
        self.assertEqual(len(images), 4)
        for image in images:
            self.assertIn(image, desktop)
        for action in re.findall(r'uses: (\S+@\S+)', PACKAGES):
            self.assertRegex(action, '@[0-9a-f]{40}$')
            self.assertIn(action, desktop)

    def test_the_files_the_plan_looks_for_exist(self):
        for name in NEEDED:
            self.assertTrue((ROOT / name).is_file(), name)
            self.assertIn(name, run_script('plan', 'Decide what to build'))


if __name__ == '__main__':
    unittest.main()
