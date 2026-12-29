import contextlib
import io
import json
import math
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import types

import consent_atspi
from acceptance import consent_dialog, fixture_transcript, activated_snapshot, wait_for, wait_for_target_focus, tone_metrics, verify_recognized_paste


class FocusTests(unittest.TestCase):
    def test_waits_for_shell_to_map_the_gtk_window(self):
        portal = Mock()
        portal.call.side_effect = [(True, '"none"'), (True, '"activated"')]
        read_snapshot = Mock(return_value={'class': 'editor'})
        with patch('acceptance.time.sleep'):
            target = wait_for(lambda: activated_snapshot(portal, read_snapshot))
        self.assertEqual(target, {'class': 'editor'})
        read_snapshot.assert_called_once_with()
        self.assertEqual(portal.call.call_count, 2)


    def test_gnome_focus_requires_the_initial_target_process(self):
        portal = Mock()
        portal.call.return_value = (True, '"activated"')
        read_snapshot = Mock(side_effect=[
            {'class': 'settings', 'pid': 119},
            {'class': 'editor', 'pid': 431},
        ])
        self.assertIsNone(activated_snapshot(portal, read_snapshot, expected_pid=431))
        self.assertEqual(activated_snapshot(portal, read_snapshot, expected_pid=431),
                         {'class': 'editor', 'pid': 431})

    def test_gnome_clipboard_probe_reacquires_focus_only_on_missing_selection(self):
        from acceptance import gnome_clipboard_probe

        keyboard = Mock()
        clipboard = Mock()
        refocus = Mock()
        clipboard.read_current.side_effect = [{}, {'text/plain;charset=utf-8': b'sentinel'}]
        with patch('acceptance.time.sleep'):
            self.assertIsNone(gnome_clipboard_probe(keyboard, clipboard, refocus))
            refocus.assert_called_once_with()
            self.assertEqual(gnome_clipboard_probe(keyboard, clipboard, refocus), b'sentinel')
        refocus.assert_called_once_with()
        self.assertEqual(keyboard.tap.call_count, 2)
        keyboard.tap.assert_called_with(0xffe1)


class FocusRecoveryTests(unittest.TestCase):
    TARGET = {'class': 'editor', 'pid': 431}

    def setUp(self):
        self.now = 0.0
        clock = types.SimpleNamespace(monotonic=lambda: self.now, sleep=self.sleep)
        patcher = patch('acceptance.time', clock)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.portal = Mock()
        self.portal.call.return_value = (True, json.dumps(json.dumps([240, 198, 800, 437, True, 4, 1])))
        self.clicks = []

    def sleep(self, seconds):
        self.now += seconds

    def wait(self, attempt):
        output = io.StringIO()
        with contextlib.redirect_stderr(output):
            try:
                return wait_for_target_focus(self.portal, attempt, self.clicks), output.getvalue()
            finally:
                self.log = output.getvalue()

    def test_focus_that_arrives_at_once_needs_no_recovery(self):
        target, log = self.wait(lambda: self.TARGET)
        self.assertEqual(target, self.TARGET)
        self.portal.call.assert_not_called()
        self.assertEqual((self.clicks, log), ([], ''))

    def test_focus_the_client_never_got_is_dropped_and_clicked_inside_the_frame(self):
        # The client only gets the keyboard from the recovery click.
        target, log = self.wait(lambda: self.TARGET if self.clicks == [(640, 416)] else None)
        self.assertEqual(target, self.TARGET)
        self.portal.call.assert_called_once()
        script = self.portal.call.call_args.args[3][0]
        self.assertIn('unset_input_focus', script)
        self.assertIn('Main.overview.hide()', script)
        self.assertIn('focus recovery: overview=True', log)

    def test_focus_that_never_arrives_still_times_out_within_the_same_bound(self):
        with self.assertRaises(TimeoutError):
            self.wait(lambda: None)
        self.assertLess(self.now, 20.1)
        self.assertEqual(self.portal.call.call_count, 4)

    def test_a_window_the_shell_does_not_focus_is_left_alone(self):
        self.portal.call.return_value = (True, '')
        with self.assertRaises(TimeoutError):
            self.wait(lambda: None)
        self.assertEqual(self.clicks, [])
        self.assertIn('focus recovery skipped', self.log)


class ToneTests(unittest.TestCase):
    def test_real_capture_comparison_requires_signal_not_just_a_wav_header(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'tone.wav'
            frames = [round(math.sin(2 * math.pi * 440 * n / 16000) * 3276) for n in range(8000)]
            with wave.open(str(path), 'wb') as output:
                output.setparams((1, 2, 16000, 0, 'NONE', ''))
                output.writeframes(struct.pack('<' + 'h' * len(frames), *frames))
            self.assertEqual(tone_metrics(path).get('frames'), 8000)
            self.assertAlmostEqual(tone_metrics(path)['frequency_hz'], 440, delta=3)
            self.assertGreater(tone_metrics(path)['rms'], .05)
            with wave.open(str(path), 'wb') as output:
                output.setparams((1, 2, 16000, 0, 'NONE', ''))
                output.writeframes(b'\0\0' * 8000)
            with self.assertRaises(ValueError):
                tone_metrics(path)

class RecognizedTranscriptTests(unittest.TestCase):
    phrase = 'The quick brown fox jumps over the lazy dog.'

    def test_fixture_is_optional_and_keeps_recognized_text(self):
        self.assertIsNone(fixture_transcript({}))
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'recognized.txt'
            env = {'MOUTHTYPE_ACCEPTANCE_TRANSCRIPT_FILE': str(path)}
            with self.assertRaises(FileNotFoundError):
                fixture_transcript(env)
            path.write_text(self.phrase + '\n')
            self.assertEqual(fixture_transcript(env), self.phrase)
            for text in ('', 'Incorrect speech', self.phrase + ' ' * 1025 + 'extra speech'):
                with self.subTest(text=text[:80]), self.assertRaises(ValueError):
                    path.write_text(text)
                    fixture_transcript(env)

    def verify_paste(self, transcript, delivery, contents):
        return verify_recognized_paste(transcript, delivery, 'synthetic-editor', 'earlier text', contents,
                                      lambda: b'clipboard', lambda: b'clipboard', 'clipboard')

    def test_paste_delivers_recognizer_output_verbatim(self):
        delivery = Mock()
        snapshot = {'class': 'synthetic-editor'}
        delivery.snapshot.return_value = snapshot
        delivery.paste.return_value = 'unknown'
        restored = Mock()
        def paste(*_):
            delivery.restore_thread = restored
            return 'unknown'
        delivery.paste.side_effect = paste
        contents = Mock(side_effect=[{'text': 'earlier text'}, {'text': 'earlier text' + self.phrase},
                                     {'text': 'earlier text' + self.phrase}])
        with patch('acceptance.time.sleep'):
            self.assertTrue(self.verify_paste(self.phrase, delivery, contents))
        delivery.paste.assert_called_once_with(self.phrase, snapshot)
        restored.join.assert_called_once_with(5)

    def test_paste_is_optional_and_rejects_changed_focus(self):
        delivery = Mock()
        contents = Mock(return_value={'text': 'earlier text'})
        self.assertFalse(self.verify_paste(None, delivery, contents))
        contents.assert_not_called()
        delivery.snapshot.return_value = {'class': 'other-editor'}
        with self.assertRaisesRegex(ValueError, 'lost focus'):
            self.verify_paste(self.phrase, delivery, contents)
        delivery.paste.assert_not_called()

    def test_paste_rejects_wrong_readback(self):
        delivery = Mock()
        delivery.snapshot.return_value = {'class': 'synthetic-editor'}
        delivery.paste.return_value = 'unknown'
        contents = Mock(side_effect=[{'text': 'earlier text'}, {'text': 'wrong'}, {'text': 'wrong'}])
        with patch('acceptance.time.sleep'), self.assertRaisesRegex(ValueError, 'differs from the text delivered'):
            self.verify_paste(self.phrase, delivery, contents)


class DiagnosticTests(unittest.TestCase):
    def test_synthetic_failed_command_keeps_bounded_stderr_for_investigation(self):
        import contextlib
        import io
        import os
        import subprocess
        import sys
        from acceptance import run
        output = io.StringIO()
        with contextlib.redirect_stderr(output), self.assertRaises(subprocess.CalledProcessError):
            run([sys.executable, '-c', 'import sys;sys.stderr.write("synthetic helper failure");sys.exit(3)'], dict(os.environ))
        self.assertIn('synthetic helper failure', output.getvalue())

class MappingTests(unittest.TestCase):
    def test_target_file_readiness_does_not_substitute_for_a_mapped_native_node(self):
        from acceptance import mapped_target
        self.assertIsNone(mapped_target({'nodes': []}, 'app.mouthtype.Acceptance'))
        tree = {'nodes': [{'nodes': [{'id': 17, 'app_id': 'app.mouthtype.Acceptance'}]}]}
        self.assertEqual(mapped_target(tree, 'app.mouthtype.Acceptance'),
                         {'id': 17, 'app_id': 'app.mouthtype.Acceptance'})

class ClipboardTests(unittest.TestCase):
    def test_empty_selection_is_pending_without_relaxing_exact_clipboard_check(self):
        import subprocess
        from unittest.mock import patch
        from acceptance import clipboard_ready
        empty = subprocess.CalledProcessError(1, ['wl-paste'], stderr=b'Nothing is copied')
        with patch('acceptance.run', side_effect=empty):
            self.assertFalse(clipboard_ready({}, b'original'))
        with patch('acceptance.run', return_value=subprocess.CompletedProcess([], 0, stdout=b'original')):
            self.assertTrue(clipboard_ready({}, b'original'))
        with patch('acceptance.run', return_value=subprocess.CompletedProcess([], 0, stdout=b'changed')):
            self.assertFalse(clipboard_ready({}, b'original'))
        with patch('acceptance.run', side_effect=subprocess.CalledProcessError(2, ['wl-paste'])):
            with self.assertRaises(subprocess.CalledProcessError):
                clipboard_ready({}, b'original')

class NativeTargetTests(unittest.TestCase):
    def test_existing_gtk_program_name_is_replaced_before_creating_surface(self):
        import runpy
        import sys
        import types
        from unittest.mock import patch
        name = ['wayland_target.py']
        observed = []
        class SurfaceCreated(Exception):
            pass
        class Application:
            def __init__(self, **kwargs):
                pass
            def connect(self, event, callback):
                self.activate = callback
            def run(self, args):
                self.activate(self)
        def window(**kwargs):
            observed.append(name[0])
            raise SurfaceCreated()
        gi = types.ModuleType('gi')
        gi.require_version = lambda *args: None
        repository = types.ModuleType('gi.repository')
        repository.Gdk = types.SimpleNamespace(KEY_Shift_L=0xffe1, SELECTION_CLIPBOARD=None)
        repository.Gtk = types.SimpleNamespace(Application=Application, ApplicationWindow=window)
        repository.GLib = types.SimpleNamespace(set_prgname=lambda value: name.__setitem__(0, value))
        with patch.dict(sys.modules, {'gi': gi, 'gi.repository': repository}):
            with self.assertRaises(SurfaceCreated):
                runpy.run_path(str(Path(__file__).with_name('wayland_target.py')))
        self.assertEqual(observed, ['app.mouthtype.Acceptance'])

class FakeNode:
    def __init__(self, role='', name='', children=(), checked=False, clickable=False):
        self.role, self.name, self.children, self.checked, self.clickable = role, name, list(children), checked, clickable
        self.actions = 0

    def get_role_name(self):
        return self.role

    def get_name(self):
        return self.name

    def get_child_count(self):
        return len(self.children)

    def get_child_at_index(self, index):
        return self.children[index]

    def get_action_iface(self):
        return self if self.clickable else None

    def get_n_actions(self):
        return 1

    def do_action(self, index):
        self.actions += 1
        if self.role in ('switch', 'check box'):
            self.checked = True

    def get_state_set(self):
        return self


class FakeAtspi:
    StateType = types.SimpleNamespace(CHECKED='checked')

    def __init__(self, apps):
        self.apps = FakeNode(children=apps)

    def get_desktop(self, index):
        return self.apps


FakeNode.contains = lambda self, state: self.checked


class GnomeConsentTests(unittest.TestCase):
    def dialog(self, **switches):
        return FakeNode('frame', 'Remote Desktop', [
            FakeNode('switch', 'Allow Remote Interaction', clickable=True, checked=switches.get('keyboard', False)),
            FakeNode('switch', 'Allow Clipboard Access', clickable=True),
            FakeNode('check box', 'Remember This Selection', clickable=True),
            FakeNode('button', 'Share', clickable=True)])

    def test_consent_dialog_is_found_only_under_the_portal_application(self):
        window = self.dialog()
        other = FakeNode('application', 'other', [self.dialog()])
        portal = FakeNode('application', 'xdg-desktop-portal-gnome', [FakeNode('frame', 'Settings'), window])
        self.assertIs(consent_dialog(FakeAtspi([other, portal])), window)
        self.assertIsNone(consent_dialog(FakeAtspi([other])))

    def test_answer_switches_on_the_controls_and_presses_share(self):
        window = self.dialog(keyboard=True)
        result = consent_atspi.answer(window, FakeAtspi([]))
        self.assertEqual(result['switched_on'], ['Allow Clipboard Access', 'Remember This Selection'])
        self.assertEqual(result['pressed'], 'Share')
        self.assertEqual(window.children[3].actions, 1)

    def test_answer_without_an_affirmative_button_fails_loudly(self):
        window = FakeNode('frame', 'Remote Desktop', [FakeNode('switch', 'Allow Remote Interaction', clickable=True)])
        with self.assertRaises(ValueError):
            consent_atspi.answer(window, FakeAtspi([]))


if __name__ == '__main__':
    unittest.main()


class KdeHelperTests(unittest.TestCase):
    def test_fixed_capture_writes_a_real_wav_and_engine_returns_the_fixed_take(self):
        from acceptance import FixedCapture, FixedEngine, KDE_TAKE_TEXT
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'take.wav'
            FixedCapture().start(path)
            with wave.open(str(path), 'rb') as audio:
                self.assertEqual((audio.getnchannels(), audio.getframerate(), audio.getnframes()), (1, 16000, 1600))
            self.assertEqual(FixedEngine().transcribe(path, None), KDE_TAKE_TEXT)

    def test_wayland_display_prefers_the_named_socket_then_falls_back_to_a_glob(self):
        from acceptance import wayland_display
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.assertIsNone(wayland_display({}, root))
            (root / 'wayland-0').touch()
            (root / 'wayland-0.lock').touch()
            (root / 'wayland-mouthtype').touch()
            self.assertEqual(wayland_display({'WAYLAND_DISPLAY': 'wayland-mouthtype'}, root), 'wayland-mouthtype')
            self.assertEqual(wayland_display({'WAYLAND_DISPLAY': 'gone'}, root), 'wayland-0')

    def test_enable_accessibility_sets_the_a11y_bus_flag(self):
        from acceptance import enable_accessibility
        calls = []
        argv = enable_accessibility(calls.append)
        self.assertEqual(calls, [argv])
        self.assertEqual(argv[-3:], ['org.a11y.Status', 'IsEnabled', '<true>'])

    def test_toggle_take_starts_stops_and_waits_for_idle(self):
        from acceptance import toggle_take
        replies = iter([{'state': 'recording'}, {'state': 'transcribing'}, {'state': 'transcribing'},
                        {'state': 'idle', 'delivery': 'unknown'}])
        seen = []
        def request(_path, action, *_args):
            seen.append(action)
            return next(replies)
        final = toggle_take('sock', request=request, sleep=lambda _s: None)
        self.assertEqual(final['delivery'], 'unknown')
        self.assertEqual(seen, ['toggle', 'toggle', 'status', 'status'])

    def test_toggle_take_rejects_a_toggle_that_does_not_start_recording(self):
        from acceptance import toggle_take
        with self.assertRaises(ValueError):
            toggle_take('sock', request=lambda *_a: {'state': 'idle', 'error': 'capture_unavailable'}, sleep=lambda _s: None)

    def test_toggle_take_times_out_when_the_session_never_goes_idle(self):
        from acceptance import toggle_take
        ticks = iter(range(0, 1000))
        replies = iter([{'state': 'recording'}, {'state': 'transcribing'}] + [{'state': 'transcribing'}] * 50)
        with self.assertRaises(TimeoutError):
            toggle_take('sock', seconds=3, request=lambda *_a: next(replies), sleep=lambda _s: None,
                        clock=lambda: float(next(ticks)))

    def test_secure_field_result_reports_missing_focus_without_failing(self):
        from acceptance import secure_field_result
        self.assertEqual(secure_field_result({'class': 'unknown'}, None, ''),
                         {'checked': False, 'reason': 'atspi_reported_no_focus'})
        self.assertEqual(secure_field_result({'class': 'app', 'secure': False}, None, '')['reason'],
                         'atspi_focus_without_password_role')

    def test_secure_field_result_requires_refusal_and_no_text(self):
        from acceptance import secure_field_result
        snapshot = {'class': 'app.mouthtype.Acceptance', 'secure': True}
        self.assertEqual(secure_field_result(snapshot, 'recover_only', '')['refused'], True)
        with self.assertRaises(ValueError):
            secure_field_result(snapshot, 'recover_only', 'leaked')
        with self.assertRaises(ValueError):
            secure_field_result(snapshot, 'unknown', '')
