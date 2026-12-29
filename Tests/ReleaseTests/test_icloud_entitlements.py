import contextlib
from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import io
import os
import pathlib
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import unittest.mock

ROOT = pathlib.Path(__file__).resolve().parents[2]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'scripts' / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


icloud = load('icloud_entitlements', 'icloud-entitlements.py')
release = load('package_release_icloud', 'package-release.py')

NOW = datetime(2030, 1, 1)
# Stand-ins for DER certificates; only their SHA-1 matters.
CERTIFICATE = b'made-up certificate'
SHA1 = hashlib.sha1(CERTIFICATE, usedforsecurity=False).hexdigest().upper()
NAME = 'Developer ID Application: Example (3524374A2S)'
LISTING = f'  1) {SHA1} "{NAME}"\n     1 valid identities found\n'
CONTAINERS = 'com.apple.developer.icloud-container-identifiers'
SERVICES = 'com.apple.developer.icloud-services'
ENVIRONMENT = 'com.apple.developer.icloud-container-environment'


def profile(entitlements=None, **changes):
    made = {
        'ExpirationDate': NOW + timedelta(days=365),
        'TeamIdentifier': ['3524374A2S'],
        'ProvisionsAllDevices': True,
        'DeveloperCertificates': [b'another certificate', CERTIFICATE],
        'Entitlements': {
            'com.apple.application-identifier': '3524374A2S.com.codeswhat.mouthtype',
            'com.apple.developer.team-identifier': '3524374A2S',
            CONTAINERS: ['iCloud.com.codeswhat.mouthtype'],
            SERVICES: '*',
            ENVIRONMENT: ['Development', 'Production'],
            **(entitlements or {}),
        },
    }
    made.update(changes)
    return made


class CheckProfileTests(unittest.TestCase):
    def check(self, made, environment='Production', certificate=SHA1):
        return icloud.check_profile(made, environment, certificate, now=NOW)

    def refused(self, made, reason, **options):
        with self.assertRaisesRegex(icloud.ProfileError, reason):
            self.check(made, **options)

    def test_a_matching_profile_passes_without_a_warning(self):
        self.assertIsNone(self.check(profile()))
        self.assertIsNone(self.check(profile(), certificate=SHA1.lower()))
        self.assertIsNone(self.check(profile(), certificate=None))

    def test_expiry(self):
        self.refused(profile(ExpirationDate=NOW), 'expired')
        self.refused(profile(ExpirationDate=NOW - timedelta(days=1)), 'expired')
        self.refused(profile(ExpirationDate=None), 'no expiry')
        self.assertIn('expires on', self.check(profile(ExpirationDate=NOW + timedelta(days=59))))
        self.assertIsNone(self.check(profile(ExpirationDate=NOW + timedelta(days=60))))

    def test_wrong_team_or_app_id(self):
        self.refused(profile(TeamIdentifier=['OTHERTEAM0']), 'not for team')
        self.refused(profile({'com.apple.developer.team-identifier': 'OTHERTEAM0'}), 'not for team')
        for app_id in ('3524374A2S.com.codeswhat.other', '3524374A2S.*', None):
            with self.subTest(app_id=app_id):
                self.refused(profile({'com.apple.application-identifier': app_id}), 'app ID')
        self.refused(profile(Entitlements=None), 'no entitlements')

    def test_container_services_and_environment_must_be_allowed(self):
        for key, value in [(CONTAINERS, ['iCloud.com.codeswhat.other']), (CONTAINERS, None),
                           (SERVICES, ['CloudDocuments']), (SERVICES, None),
                           (ENVIRONMENT, 'Development'), (ENVIRONMENT, None)]:
            with self.subTest(key=key, value=value):
                self.refused(profile({key: value}), f'does not allow .* in {key}')

    def test_string_list_and_wildcard_forms_are_allowed(self):
        forms = {CONTAINERS: 'iCloud.com.codeswhat.mouthtype', SERVICES: 'CloudKit', ENVIRONMENT: 'Production'}
        for key, value in forms.items():
            for form in (value, ['other', value], '*', ['*']):
                with self.subTest(key=key, form=form):
                    self.assertIsNone(self.check(profile({key: form})))

    def test_only_development_accepts_a_profile_that_is_not_developer_id(self):
        for value in (False, None):
            with self.subTest(value=value):
                self.refused(profile(ProvisionsAllDevices=value), 'not a Developer ID')
                self.assertIsNone(self.check(profile(ProvisionsAllDevices=value), environment='Development'))

    def test_unknown_environment(self):
        self.refused(profile({ENVIRONMENT: '*'}), 'must be Production or Development', environment='Staging')

    def test_signing_certificate_must_be_listed(self):
        self.refused(profile(DeveloperCertificates=[b'another certificate']), 'signing certificate')
        self.refused(profile(DeveloperCertificates=[]), 'signing certificate')


class IdentityAndOutputTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mouthtype-icloud-')
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)

    def test_a_name_or_sha1_resolves_to_the_sha1(self):
        for identity in (SHA1, SHA1.lower(), NAME, 'Developer ID Application: Example'):
            with self.subTest(identity=identity):
                self.assertEqual(icloud.resolve_identity(identity, LISTING), SHA1)

    def test_an_unknown_ambiguous_or_non_developer_id_identity_is_refused(self):
        with self.assertRaisesRegex(icloud.ProfileError, 'not one in the keychain'):
            icloud.resolve_identity('Apple Development', LISTING)
        with self.assertRaisesRegex(icloud.ProfileError, 'not one in the keychain'):
            icloud.resolve_identity('-', '')
        twice = LISTING + f'  2) {"A" * 40} "{NAME}"\n'
        with self.assertRaisesRegex(icloud.ProfileError, 'several'):
            icloud.resolve_identity(NAME, twice)

    def test_the_latest_expiring_listed_identity_is_chosen(self):
        other = hashlib.sha1(b'another certificate', usedforsecurity=False).hexdigest().upper()
        listing = f'  1) {other} "{NAME}"\n  2) {SHA1} "{NAME}"\n'
        sign_identity = icloud.load_sign_identity()
        for latest in (other, SHA1):
            expiries = {other: 1, SHA1: 1, latest: 2}
            with unittest.mock.patch.object(sign_identity, 'certificate_expiries', return_value=expiries), \
                    unittest.mock.patch.object(icloud, 'load_sign_identity', return_value=sign_identity):
                self.assertEqual(icloud.listed_identity(listing, profile()), latest)
        with self.assertRaisesRegex(icloud.ProfileError, 'lists none'):
            icloud.listed_identity(listing, profile(DeveloperCertificates=[]))
        with self.assertRaisesRegex(icloud.ProfileError, 'No Developer ID'):
            icloud.listed_identity('', profile())

    def test_an_unreadable_profile_is_refused(self):
        failures = [subprocess.CalledProcessError(1, 'security'), FileNotFoundError('security')]
        for failure in failures:
            with unittest.mock.patch.object(icloud.subprocess, 'run', side_effect=failure):
                with self.assertRaisesRegex(icloud.ProfileError, 'Cannot read'):
                    icloud.decode_profile('x')
        for output in (b'', b'not a plist', b'<?xml version="1.0"?><plist><dict>',
                       plistlib.dumps(['a list'])):
            with self.subTest(output=output):
                completed = subprocess.CompletedProcess([], 0, stdout=output)
                with unittest.mock.patch.object(icloud.subprocess, 'run', return_value=completed):
                    with self.assertRaisesRegex(icloud.ProfileError, 'Cannot read'):
                        icloud.decode_profile('x')

    def test_the_output_is_the_base_plus_the_five_cloudkit_entitlements(self):
        made = profile(ExpirationDate=datetime.now(timezone.utc).replace(tzinfo=None) + timedelta(days=365))
        for environment in ('Production', 'Development'):
            output = self.root / environment
            keychain = subprocess.CompletedProcess([], 0, stdout=LISTING)
            printed = io.StringIO()
            with unittest.mock.patch.object(icloud, 'decode_profile', return_value=made), \
                    unittest.mock.patch.object(icloud.subprocess, 'run', return_value=keychain), \
                    contextlib.redirect_stdout(printed):
                icloud.main(['profile', str(ROOT / 'packaging/Mouthtype.entitlements'), str(output),
                             '--environment', environment])
            self.assertEqual(printed.getvalue(), SHA1 + '\n')
            self.assertEqual(plistlib.loads(output.read_bytes()), {
                'com.apple.security.device.audio-input': True,
                'com.apple.application-identifier': '3524374A2S.com.codeswhat.mouthtype',
                'com.apple.developer.team-identifier': '3524374A2S',
                CONTAINERS: ['iCloud.com.codeswhat.mouthtype'],
                SERVICES: ['CloudKit'],
                ENVIRONMENT: environment,
            })

    def test_a_refusal_is_one_line_and_writes_nothing(self):
        output = self.root / 'output'
        with unittest.mock.patch.object(icloud, 'decode_profile', return_value=profile(TeamIdentifier=[])):
            with self.assertRaises(SystemExit) as refused:
                icloud.main(['profile', str(ROOT / 'packaging/Mouthtype.entitlements'), str(output)])
        self.assertEqual(str(refused.exception), 'icloud-entitlements: The profile is not for team 3524374A2S')
        self.assertFalse(output.exists())


class PackagedAppTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mouthtype-icloud-app-')
        self.addCleanup(self.temp.cleanup)
        self.app = pathlib.Path(self.temp.name) / 'Mouthtype.app'
        (self.app / 'Contents').mkdir(parents=True)
        self.audio = {'com.apple.security.device.audio-input': True}

    def verify(self, entitlements, embedded, made=None):
        path = self.app / 'Contents/embedded.provisionprofile'
        path.write_bytes(b'profile') if embedded else path.unlink(missing_ok=True)
        current = datetime.now(timezone.utc).replace(tzinfo=None)
        made = made or profile(ExpirationDate=current + timedelta(days=365))
        module = load('icloud_for_release', 'icloud-entitlements.py')
        shown = entitlements if isinstance(entitlements, str) else plistlib.dumps(entitlements).decode()
        with unittest.mock.patch.object(release, 'run', return_value=shown), \
                unittest.mock.patch.object(release, 'app_certificate_sha1', return_value=SHA1), \
                unittest.mock.patch.object(release, 'icloud_module', return_value=module), \
                unittest.mock.patch.object(module, 'decode_profile', return_value=made), \
                contextlib.redirect_stdout(io.StringIO()):
            release.verify_icloud(self.app)

    def test_neither_or_a_matching_pair_passes(self):
        self.verify(self.audio, embedded=False)
        self.verify(icloud.merged_entitlements(self.audio), embedded=True)

    def test_a_successful_read_without_the_apps_own_entitlements_is_refused(self):
        for shown in ('', 'not a plist', '<?xml version="1.0"?><plist><dict>', plistlib.dumps(['x']).decode(), {}):
            for embedded in (False, True):
                with self.subTest(shown=shown, embedded=embedded):
                    with self.assertRaisesRegex(RuntimeError, "Could not read the app's entitlements"):
                        self.verify(shown, embedded=embedded)

    def test_one_without_the_other_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, 'no embedded'):
            self.verify(icloud.merged_entitlements(self.audio), embedded=False)
        with self.assertRaisesRegex(RuntimeError, 'no iCloud entitlements'):
            self.verify(self.audio, embedded=True)

    def test_wrong_entitlements_or_profile_are_refused(self):
        good = icloud.merged_entitlements(self.audio)
        for entitlements in (icloud.merged_entitlements(self.audio, 'Development'),
                             {**good, CONTAINERS: ['iCloud.other']},
                             {**good, 'com.apple.developer.ubiquity-kvstore-identifier': 'x'},
                             {key: value for key, value in good.items() if key != SERVICES}):
            with self.subTest(entitlements=entitlements):
                with self.assertRaisesRegex(RuntimeError, 'wrong iCloud entitlements'):
                    self.verify(entitlements, embedded=True)
        with self.assertRaisesRegex(RuntimeError, 'expired'):
            self.verify(good, embedded=True, made=profile(ExpirationDate=datetime(2000, 1, 1)))


class BuildScriptTests(unittest.TestCase):
    """Runs scripts/build-app.sh in a fixture tree with every build and signing tool stubbed."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='mouthtype-build-app-')
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name).resolve()
        for directory in ('bin', 'scripts', 'packaging', 'docs', 'products/Fixture.bundle',
                          '.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework'):
            (self.root / directory).mkdir(parents=True)
        for name in ('icloud-entitlements.py', 'sign-identity.py'):
            shutil.copy(ROOT / 'scripts' / name, self.root / 'scripts' / name)
        (self.root / 'scripts/normalize-macho-uuid.py').write_text('')
        # PlistBuddy is called by absolute path and only exists on macOS.
        script = (ROOT / 'scripts/build-app.sh').read_text().replace('/usr/libexec/PlistBuddy', 'PlistBuddy')
        (self.root / 'scripts/build-app.sh').write_text(script)
        shutil.copy(ROOT / 'packaging/Mouthtype.entitlements', self.root / 'packaging')
        for name in ('packaging/Info.plist', 'packaging/AppIcon.icns', 'LICENSE', 'docs/READ-ME.md',
                     'products/Mouthtype', 'products/mouthtype-fn-guard'):
            (self.root / name).write_text('fixture')
        self.log = self.root / 'calls.log'
        (self.root / 'tmp').mkdir()
        self.stub('PlistBuddy', 'echo 7')
        self.stub('swift', 'if [ -n "${REPLACE_PROFILE:-}" ]; then echo replaced > "$REPLACE_PROFILE"; fi\n'
                           'case "$*" in *--show-bin-path*) echo "$FIXTURE/products" ;; esac')
        self.stub('security', 'if [ "$1" = cms ]; then cat "$4"; else cat "$FIXTURE/identities"; fi')
        self.stub('ditto', 'cp -R "$1" "$2"')
        self.stub('xcrun', 'exit 1')
        self.stub('codesign', 'if [ -n "${FAIL_SIGNING:-}" ]; then case "$*" in *--sign\\ *) exit 3 ;; esac; fi')
        for name in ('strip', 'plutil', 'git'):
            self.stub(name, ':')
        (self.root / 'identities').write_text(LISTING)
        (self.root / 'made up profiles').mkdir()
        self.profile = self.root / 'made up profiles/My Profile.provisionprofile'
        self.write_profile()

    def write_profile(self, **changes):
        current = datetime.now(timezone.utc).replace(tzinfo=None, microsecond=0)
        self.profile.write_bytes(plistlib.dumps(profile(ExpirationDate=current + timedelta(days=365), **changes)))

    def stub(self, name, body):
        path = self.root / 'bin' / name
        # One line per call, arguments split by a unit separator so spaces stay inside their argument.
        path.write_text(f'#!/bin/sh\n{{ printf %s {name}; for a in "$@"; do printf \'\\037%s\' "$a"; done; echo; }} '
                        f'>> "$FIXTURE/calls.log"\n{body}\n')
        path.chmod(0o755)

    def build(self, **variables):
        env = {key: value for key, value in os.environ.items() if not key.startswith('MOUTHTYPE_')}
        env.update({'PATH': f'{self.root / "bin"}{os.pathsep}{env["PATH"]}', 'FIXTURE': str(self.root),
                    'TMPDIR': str(self.root / 'tmp'), 'MOUTHTYPE_SIGN_IDENTITY': NAME,
                    'MOUTHTYPE_TIMESTAMP': 'none', **variables})
        return subprocess.run(['bash', 'scripts/build-app.sh', '1.2.3'], cwd=self.root, env=env,
                              capture_output=True, text=True, timeout=60)

    def calls(self, name):
        lines = self.log.read_text().splitlines() if self.log.exists() else []
        return [arguments[1:] for arguments in (line.split('\x1f') for line in lines) if arguments[0] == name]

    def signing(self):
        return [call for call in self.calls('codesign') if '--sign' in call]

    def app_signing(self):
        return [call for call in self.signing() if call[-1] == 'build/Mouthtype.app']

    def signed_with(self, entitlements, identity):
        return ['--force', '--options', 'runtime', '--timestamp=none', '--entitlements', entitlements,
                '--sign', identity, 'build/Mouthtype.app']

    def assert_nothing_left(self):
        self.assertEqual(list((self.root / 'tmp').glob('mouthtype-profile.*')), [])

    def test_without_a_profile_the_app_is_signed_as_before_and_nothing_is_embedded(self):
        for variables in ({}, {'MOUTHTYPE_PROVISION_PROFILE': '', 'MOUTHTYPE_ICLOUD_ENVIRONMENT': 'Development'}):
            with self.subTest(variables=variables):
                self.log.unlink(missing_ok=True)
                result = self.build(**variables)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.app_signing(), [self.signed_with('packaging/Mouthtype.entitlements', NAME)])
                self.assertFalse((self.root / 'build/Mouthtype.app/Contents/embedded.provisionprofile').exists())
                self.assertEqual(sorted(path.name for path in (self.root / 'build').iterdir()), ['Mouthtype.app'])
                self.assertEqual(self.calls('security'), [])

    def test_with_a_profile_every_step_signs_with_the_checked_sha1(self):
        original = self.profile.read_bytes()
        result = self.build(MOUTHTYPE_PROVISION_PROFILE=str(self.profile))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({call[call.index('--sign') + 1] for call in self.signing()}, {SHA1})
        [app] = self.app_signing()
        entitlements = app[app.index('--entitlements') + 1]
        self.assertEqual(app, self.signed_with(entitlements, SHA1))
        self.assertTrue(entitlements.startswith(str(self.root / 'tmp/mouthtype-profile.')), entitlements)
        self.assertEqual([call for call in self.signing() if entitlements in call], [app])
        embedded = self.root / 'build/Mouthtype.app/Contents/embedded.provisionprofile'
        self.assertEqual(embedded.read_bytes(), original)
        self.assertEqual(sorted(path.name for path in (self.root / 'build').iterdir()), ['Mouthtype.app'])
        self.assert_nothing_left()

    def test_without_a_named_identity_the_one_the_profile_lists_signs(self):
        newer = hashlib.sha1(b'newer certificate', usedforsecurity=False).hexdigest().upper()
        (self.root / 'identities').write_text(f'  1) {SHA1} "{NAME}"\n  2) {newer} "{NAME}"\n')
        self.write_profile(DeveloperCertificates=[CERTIFICATE])
        result = self.build(MOUTHTYPE_PROVISION_PROFILE=str(self.profile), MOUTHTYPE_SIGN_IDENTITY='')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual({call[call.index('--sign') + 1] for call in self.signing()}, {SHA1})

    def test_a_profile_replaced_during_the_build_is_not_what_gets_embedded(self):
        original = self.profile.read_bytes()
        result = self.build(MOUTHTYPE_PROVISION_PROFILE=str(self.profile), REPLACE_PROFILE=str(self.profile))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotEqual(self.profile.read_bytes(), original)
        embedded = self.root / 'build/Mouthtype.app/Contents/embedded.provisionprofile'
        self.assertEqual(embedded.read_bytes(), original)

    def test_a_failed_signing_step_keeps_its_status_and_removes_the_copy(self):
        result = self.build(MOUTHTYPE_PROVISION_PROFILE=str(self.profile), FAIL_SIGNING='1')
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assert_nothing_left()

    def test_a_profile_that_cannot_be_used_stops_before_compiling(self):
        given = {'MOUTHTYPE_PROVISION_PROFILE': str(self.profile)}
        cases = [
            ({**given, 'MOUTHTYPE_UNSIGNED': '1'}, 'MOUTHTYPE_UNSIGNED=1', LISTING),
            ({**given, 'MOUTHTYPE_SIGN_IDENTITY': ''}, 'No Developer ID', ''),
            ({**given, 'MOUTHTYPE_ICLOUD_ENVIRONMENT': 'Staging'}, 'must be Production or Development', LISTING),
            ({'MOUTHTYPE_PROVISION_PROFILE': str(self.root / 'no such file')}, 'Cannot read', LISTING),
        ]
        for variables, reason, identities in cases:
            with self.subTest(reason=reason):
                (self.root / 'identities').write_text(identities)
                self.log.unlink(missing_ok=True)
                result = self.build(**variables)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(reason, result.stderr)
                self.assertEqual(self.calls('swift'), [])
                self.assert_nothing_left()


if __name__ == '__main__':
    unittest.main()
