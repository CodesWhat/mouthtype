"""Capture or transcribe the bundled speech fixture in the isolated testbed."""
import argparse
import json
import math
import os
import struct
import subprocess
import sys
import tempfile
import threading
import time
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODEL_CONFIG = Path('/var/lib/testbed/speech-candidate')
sys.path.insert(0, str(HERE.parent))
from desktop import PipeWireCapture, SpeechEngine


def validate_recording(path):
    try:
        with wave.open(str(path), 'rb') as audio:
            frame_count = audio.getnframes()
            if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate(), audio.getcomptype()) != (1, 2, 16000, 'NONE'):
                raise ValueError('Expected mono 16 kHz PCM')
            if not 8000 <= frame_count <= 16000 * 15:
                raise ValueError('Unexpected fixture recording duration')
            frames = audio.readframes(frame_count)
    except (wave.Error, EOFError) as error:
        raise ValueError('Invalid fixture recording') from error
    if len(frames) != frame_count * 2:
        raise ValueError('Truncated fixture recording')
    rms = math.sqrt(sum(sample * sample for sample, in struct.iter_unpack('<h', frames)) / frame_count)
    if rms < 32:
        raise ValueError('Fixture recording is silent')


def record_fixture(path):
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        recording = Path(tmp) / 'sample.wav'
        capture = PipeWireCapture(target='mouthtype_virtual_mic', present=lambda _: True)
        try:
            capture.start(recording)
            time.sleep(.5)
            subprocess.run(['pw-play', '--target', 'mouthtype_mic_input', str(HERE / 'sample.wav')],
                           check=True, timeout=15, stdout=subprocess.DEVNULL)
            time.sleep(1)
            capture.stop()
        finally:
            capture.cancel()
        validate_recording(recording)
        os.link(recording, path)


def transcribe_recording(path):
    validate_recording(path)
    settings = json.loads((MODEL_CONFIG / 'engines.json').read_text())['engines']['speech']
    engine = SpeechEngine(settings, python=str(MODEL_CONFIG / 'venv/bin/python'), request_seconds=90)
    try:
        return engine.transcribe(path, threading.Event())
    finally:
        engine.stop()


def recognize():
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / 'sample.wav'
        record_fixture(wav)
        return transcribe_recording(wav)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--capture', type=Path, metavar='PATH', help='record the bundled fixture to PATH')
    modes.add_argument('--transcribe', type=Path, metavar='PATH', help='transcribe a recording from PATH')
    args = parser.parse_args(argv)
    if args.capture is not None:
        record_fixture(args.capture)
    elif args.transcribe is not None:
        print(transcribe_recording(args.transcribe))
    else:
        print(recognize())


if __name__ == '__main__':
    main()
