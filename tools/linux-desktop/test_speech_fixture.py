from contextlib import redirect_stdout
import io
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import wave

from testbed import recognize


def write_recording(path, sample=2000, count=16000, rate=16000):
    with wave.open(str(path), 'wb') as output:
        output.setparams((1, 2, rate, 0, 'NONE', ''))
        output.writeframes(struct.pack('<h', sample) * count)


class SpeechFixtureTests(unittest.TestCase):
    def test_dispatch(self):
        with patch.object(recognize, 'record_fixture') as record, patch.object(
                recognize, 'transcribe_recording', return_value='sample text') as transcribe:
            output = io.StringIO()
            with redirect_stdout(output):
                recognize.main(['--capture', 'recording.wav'])
                transcribe.assert_not_called()
                record.assert_called_once_with(Path('recording.wav'))
                record.reset_mock()

                recognize.main(['--transcribe', 'recording.wav'])
                record.assert_not_called()
                transcribe.assert_called_once_with(Path('recording.wav'))
                transcribe.reset_mock()

                recognize.main([])
                path = record.call_args.args[0]
                transcribe.assert_called_once_with(path)
                self.assertFalse(path.parent.exists())
            self.assertEqual(output.getvalue(), 'sample text\nsample text\n')

    def test_rejects_unusable_recordings(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'recording.wav'
            for parameters, message in (({'sample': 0}, 'silent'), ({'count': 1}, 'duration'),
                                        ({'rate': 48000}, 'PCM')):
                with self.subTest(parameters=parameters):
                    write_recording(path, **parameters)
                    with self.assertRaisesRegex(ValueError, message):
                        recognize.validate_recording(path)
            write_recording(path)
            path.write_bytes(path.read_bytes()[:-2])
            with self.assertRaisesRegex(ValueError, 'Truncated'):
                recognize.validate_recording(path)

    def test_capture_validates_before_publishing_and_reaps(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(recognize, 'PipeWireCapture') as capture_type, patch(
                'testbed.recognize.subprocess.run') as run, patch('testbed.recognize.time.sleep'):
            path = Path(tmp) / 'recording.wav'
            capture = capture_type.return_value
            capture.start.side_effect = write_recording
            recognize.record_fixture(path)
            record_path = capture.start.call_args.args[0]
            self.assertEqual(list(path.parent.iterdir()), [path])
            self.assertNotEqual(record_path, path)
            recognize.validate_recording(path)
            self.assertEqual(run.call_args.args[0][-1], str(recognize.HERE / 'sample.wav'))
            capture.stop.assert_called_once_with()
            capture.cancel.assert_called_once_with()

            path.write_bytes(b'previous recording')
            with self.assertRaises(FileExistsError):
                recognize.record_fixture(path)
            self.assertEqual(path.read_bytes(), b'previous recording')
            self.assertEqual(list(path.parent.iterdir()), [path])

            path.unlink()
            capture.reset_mock()
            capture.start.side_effect = lambda temporary: write_recording(temporary, sample=0)
            with self.assertRaisesRegex(ValueError, 'silent'):
                recognize.record_fixture(path)
            capture.cancel.assert_called_once_with()
            self.assertEqual(list(path.parent.iterdir()), [])

    def test_transcription_stops_engine_after_failure(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(recognize, 'SpeechEngine') as engine_type, patch(
                'testbed.recognize.MODEL_CONFIG', Path(tmp)), patch.object(recognize, 'PipeWireCapture') as capture:
            path = Path(tmp) / 'recording.wav'
            write_recording(path)
            (Path(tmp) / 'engines.json').write_text('{"engines":{"speech":{}}}')
            engine = engine_type.return_value
            engine.transcribe.side_effect = RuntimeError('engine failed')
            with self.assertRaisesRegex(RuntimeError, 'engine failed'):
                recognize.transcribe_recording(path)
            engine.stop.assert_called_once_with()
            capture.assert_not_called()
