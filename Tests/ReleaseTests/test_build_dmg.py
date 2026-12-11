import importlib.util
import pathlib
import subprocess
import tempfile
import unittest
import unittest.mock

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / 'scripts/build-dmg.py'
spec = importlib.util.spec_from_file_location('build_dmg', SCRIPT)
build_dmg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_dmg)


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
            unittest.mock.patch.object(build_dmg.background, 'main'),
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
            'Mouthtype.app': (build_dmg.background.APP_X, build_dmg.background.ICON_Y),
            'Applications': (build_dmg.background.APPS_X, build_dmg.background.ICON_Y)})
        self.assertEqual(settings['icon'], '/tmp/Volume.icns')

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


if __name__ == '__main__':
    unittest.main()
