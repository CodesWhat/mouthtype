"""Capture the bundled speech fixture in the isolated testbed and print its real transcript."""
import json
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from desktop import PipeWireCapture, SpeechEngine


def recognize():
    config = Path('/var/lib/testbed/speech-candidate')
    settings = json.loads((config / 'engines.json').read_text())['engines']['speech']
    engine = SpeechEngine(settings, python=str(config / 'venv/bin/python'), request_seconds=90)
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / 'sample.wav'
        capture = PipeWireCapture(target='mouthtype_virtual_mic', present=lambda _: True)
        try:
            capture.start(wav)
            time.sleep(.5)
            subprocess.run(['pw-play', '--target', 'mouthtype_mic_input', str(HERE / 'sample.wav')],
                           check=True, timeout=15, stdout=subprocess.DEVNULL)
            time.sleep(1)
            capture.stop()
            return engine.transcribe(wav, threading.Event())
        finally:
            capture.cancel()
            engine.stop()


if __name__ == '__main__':
    print(recognize())
