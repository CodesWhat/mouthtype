import contextlib
import datetime
import io
import importlib.util
import pathlib
import struct
import subprocess
import tempfile
import unittest
import unittest.mock

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / 'scripts/build-dmg.py'
spec = importlib.util.spec_from_file_location('build_dmg', SCRIPT)
build_dmg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_dmg)


def tiff_sizes(path):
    """The (width, height) of each image in a TIFF."""
    data = path.read_bytes()
    order = '<' if data[:2] == b'II' else '>'
    offset, sizes = struct.unpack(order + 'I', data[4:8])[0], []
    while offset:
        count = struct.unpack_from(order + 'H', data, offset)[0]
        fields = {}
        for index in range(count):
            tag, kind = struct.unpack_from(order + 'HH', data, offset + 2 + index * 12)
            if tag in (256, 257):
                fields[tag] = struct.unpack_from(order + ('H' if kind == 3 else 'I'), data, offset + 10 + index * 12)[0]
        sizes.append((fields[256], fields[257]))
        offset = struct.unpack_from(order + 'I', data, offset + 2 + count * 12)[0]
    return sizes


class BuildDmgTests(unittest.TestCase):
    def setUp(self):
        self._temp = tempfile.TemporaryDirectory()
        self.addCleanup(self._temp.cleanup)
        self.directory = pathlib.Path(self._temp.name)
        self.app = self.directory / 'Mouthtype.app'
        self.app.mkdir()
        self.output = self.directory / 'out/Mouthtype.dmg'
        self.dmgbuild = unittest.mock.Mock()
        self.run = unittest.mock.Mock(return_value=subprocess.CompletedProcess([], 0))
        for patcher in (
            unittest.mock.patch.object(build_dmg, 'ensure_dmgbuild', return_value=self.dmgbuild),
            unittest.mock.patch.object(build_dmg, 'render_volume_icon', return_value=pathlib.Path('/tmp/Volume.icns')),
            unittest.mock.patch.object(build_dmg.subprocess, 'run', self.run),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)

    def settings(self):
        self.dmgbuild.build_dmg.assert_called_once()
        call = self.dmgbuild.build_dmg.call_args
        return call.args, call.kwargs['settings']

    def test_layout_settings(self):
        result = build_dmg.build_dmg(self.app, self.output)
        args, settings = self.settings()
        self.assertEqual(result, self.output.resolve())
        self.assertEqual(args, (str(self.output.resolve()), 'Mouthtype'))
        self.assertEqual(settings['format'], 'UDZO')
        self.assertEqual(settings['files'], [str(self.app.resolve())])
        self.assertEqual(settings['symlinks'], {'Applications': '/Applications'})
        self.assertEqual(settings['icon_locations'], {
            'Mouthtype.app': (170, 232), 'Applications': (490, 232),
            '.background.tiff': (170, 700), '.VolumeIcon.icns': (490, 700)})
        self.assertEqual(settings['background'], str(build_dmg.BACKGROUND))
        self.assertEqual(settings['icon'], '/tmp/Volume.icns')

    def test_picture_fills_the_window(self):
        build_dmg.build_dmg(self.app, self.output)
        _, settings = self.settings()
        width, height = settings['window_rect'][1]
        picture = (width, height - build_dmg.TITLE_BAR)
        for name, scale in (('background.png', 1), ('background@2x.png', 2)):
            header = (build_dmg.BACKGROUND.parent / name).read_bytes()[16:24]
            self.assertEqual(struct.unpack('>II', header), (picture[0] * scale, picture[1] * scale), name)
        self.assertEqual(tiff_sizes(build_dmg.BACKGROUND), [(picture[0], picture[1]), (picture[0] * 2, picture[1] * 2)])

    def test_icons_are_inside_the_picture_and_hidden_files_below_it(self):
        build_dmg.build_dmg(self.app, self.output)
        _, settings = self.settings()
        width, height = build_dmg.PICTURE
        half = settings['icon_size'] / 2
        for name, (x, y) in settings['icon_locations'].items():
            if name.startswith('.'):
                self.assertGreater(y - half, height, name)
            else:
                self.assertTrue(half <= x <= width - half and half <= y <= height - half, name)

    def test_no_identity_does_not_call_codesign(self):
        build_dmg.build_dmg(self.app, self.output)
        self.run.assert_not_called()

    def test_identity_signs_with_timestamp_then_verifies(self):
        output = build_dmg.build_dmg(self.app, self.output, identity='Developer ID Application: Test')
        self.assertEqual([call.args[0] for call in self.run.call_args_list], [
            ['codesign', '--force', '--timestamp', '--sign', 'Developer ID Application: Test', str(output)],
            ['codesign', '--verify', '--strict', str(output)]])
        for call in self.run.call_args_list:
            self.assertTrue(call.kwargs['check'])

    def test_timestamp_none_mode(self):
        build_dmg.build_dmg(self.app, self.output, identity='ID', timestamp=False)
        self.assertIn('--timestamp=none', self.run.call_args_list[0].args[0])

    def test_verify_failure_propagates(self):
        def fail_on_verify(command, **kwargs):
            if '--verify' in command:
                raise subprocess.CalledProcessError(1, command)
            return subprocess.CompletedProcess(command, 0)
        self.run.side_effect = fail_on_verify
        with self.assertRaises(subprocess.CalledProcessError):
            build_dmg.build_dmg(self.app, self.output, identity='ID')
        self.assertEqual(len(self.run.call_args_list), 2)


class ChooseIdentityTests(unittest.TestCase):
    A = 'A' * 40
    B = 'B' * 40

    def listing(self, *shas):
        lines = [f'  {i}) {sha} "Developer ID Application: Scott Benson (3524374A2S)"' for i, sha in enumerate(shas, 1)]
        lines.append('  9) ' + 'C' * 40 + ' "Apple Development: Someone (XYZ)"')
        lines.append(f'     {len(shas) + 1} valid identities found')
        return '\n'.join(lines) + '\n'

    def choose(self, listing, expiries):
        return build_dmg.sign_identity.choose_identity(listing, expiries)

    def test_later_expiring_of_two_same_named_identities_wins(self):
        for first, second in ((self.A, self.B), (self.B, self.A)):
            with self.subTest(first=first):
                expiries = {self.A: datetime.datetime(2031, 1, 1), self.B: datetime.datetime(2027, 1, 1)}
                self.assertEqual(self.choose(self.listing(first, second), expiries), self.A)

    def test_single_identity_is_returned_by_sha1(self):
        self.assertEqual(self.choose(self.listing(self.A), {}), self.A)

    def test_unknown_expiry_falls_back_to_the_last_listed(self):
        self.assertEqual(self.choose(self.listing(self.A, self.B), {}), self.B)

    def test_partial_expiry_data_does_not_rank_and_reports_on_stderr(self):
        expiries = {self.A: datetime.datetime(2031, 1, 1)}
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            result = self.choose(self.listing(self.A, self.B), expiries)
        self.assertEqual(result, self.B)
        self.assertIn('expiry', stderr.getvalue())
        self.assertIn(self.B, stderr.getvalue())

    def test_other_teams_certificate_is_never_chosen(self):
        other = 'D' * 40
        listing = (f'  1) {self.A} "Developer ID Application: Scott Benson (3524374A2S)"\n'
                   f'  2) {other} "Developer ID Application: Someone Else (ZZZZZZZZZZ)"\n')
        expiries = {self.A: datetime.datetime(2027, 1, 1), other: datetime.datetime(2035, 1, 1)}
        self.assertEqual(self.choose(listing, expiries), self.A)
        self.assertIsNone(self.choose(listing.splitlines()[1] + '\n', expiries))

    def test_certificate_expiries_parses_hashes_and_enddates(self):
        dump = ''.join(
            f'SHA-256 hash: {"0" * 64}\nSHA-1 hash: {sha}\nkeychain: "/Users/x/login.keychain-db"\n'
            f'version: 256\nclass: 0x80001000\n-----BEGIN CERTIFICATE-----\n{body}\n-----END CERTIFICATE-----\n'
            for sha, body in ((self.A, 'AAAA'), (self.B, 'BBBB')))
        ends = {'AAAA': 'notAfter=Feb  1 12:00:00 2031 GMT\n', 'BBBB': 'notAfter=Dec 15 09:30:00 2027 GMT\n'}

        def fake_run(args, **kwargs):
            if args[0] == 'security':
                return subprocess.CompletedProcess(args, 0, stdout=dump)
            body = kwargs['input'].splitlines()[1]
            return subprocess.CompletedProcess(args, 0, stdout=ends[body])

        with unittest.mock.patch.object(build_dmg.sign_identity.subprocess, 'run', side_effect=fake_run):
            result = build_dmg.sign_identity.certificate_expiries('Developer ID Application: Scott Benson (3524374A2S)')
        self.assertEqual(result, {self.A: datetime.datetime(2031, 2, 1, 12, 0, 0),
                                  self.B: datetime.datetime(2027, 12, 15, 9, 30, 0)})

    def test_no_developer_id_identity_returns_none(self):
        listing = '  1) ' + 'C' * 40 + ' "Apple Development: Someone (XYZ)"\n     1 valid identities found\n'
        self.assertIsNone(self.choose(listing, {}))
        self.assertIsNone(self.choose('', {}))

    def test_default_identity_reads_expiry_for_duplicates(self):
        listing = self.listing(self.A, self.B)
        with unittest.mock.patch.object(build_dmg.sign_identity.subprocess, 'run',
                                        return_value=subprocess.CompletedProcess([], 0, stdout=listing)), \
                unittest.mock.patch.object(build_dmg.sign_identity, 'certificate_expiries',
                                           return_value={self.A: 2, self.B: 1}):
            self.assertEqual(build_dmg.default_identity(), self.A)


if __name__ == '__main__':
    unittest.main()
