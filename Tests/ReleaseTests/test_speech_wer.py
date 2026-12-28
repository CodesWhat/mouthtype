import runpy
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
compare = runpy.run_path(str(SCRIPTS / "speech-wer.py"))["compare"]
voices = runpy.run_path(str(SCRIPTS / "multilingual-clips.py"))["installed_voices"]


class SpeechWERTests(unittest.TestCase):
    @patch("subprocess.run")
    def test_voice_names_with_and_without_localized_descriptions(self, run):
        run.return_value.stdout = (
            "Anna (German (Germany)) de_DE    # Hallo!\n"
            "Mónica (Spanish (Spain)) es_ES    # Hola!\n"
            "Thomas              fr_FR    # Bonjour!\n"
        )
        self.assertEqual(voices(), {"Anna", "Mónica", "Thomas"})

    def test_an_improvement_cannot_hide_a_regression_in_another_pass(self):
        base = {"names-targets": 4, "whisper": 10}
        compare(base, {"names-targets": 4, "whisper": 9})
        with self.assertRaisesRegex(ValueError, "names-targets"):
            compare(base, {"names-targets": 5, "whisper": 2})
