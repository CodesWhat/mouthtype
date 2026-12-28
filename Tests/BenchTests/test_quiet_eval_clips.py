import importlib.util
import json
import math
import operator
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("quiet_eval_clips", ROOT / "scripts/quiet-eval-clips.py")
clips = importlib.util.module_from_spec(spec)
spec.loader.exec_module(clips)

RATE = clips.RATE
CUE = [0.1 * math.sin(i / 3) for i in range(1600)]


def speechlike(seconds=2.0):
    """Tone bursts of uneven loudness with 0.2 s of silence on each side."""
    body = [0.3 * (0.2 + 0.8 * abs(math.sin(math.pi * 3 * i / RATE))) * math.sin(2 * math.pi * 220 * i / RATE)
            for i in range(int(seconds * RATE))]
    quiet = [0.0] * (RATE // 5)
    return quiet + body + quiet


class QuietEvalClipTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        root = Path(cls.folder.name)
        source = root / "source"
        source.mkdir()
        clips.write(source / "real-one.wav", speechlike())
        (source / "real-one.txt").write_text("one two three", encoding="utf-8")
        cls.sources = clips.folder_sources(source, root, max_seconds=30)
        cls.out = root / "out"
        cls.manifest = clips.build(cls.out, cls.sources, 7, CUE)
        cls.by_file = {clip["file"]: clip for clip in cls.manifest["clips"]}
        cls.root = root

    @classmethod
    def tearDownClass(cls):
        cls.folder.cleanup()

    def samples(self, name):
        return clips.read_wav(self.out / name)

    def clip(self, name):
        return self.by_file[name]

    def test_clean_levels_match_the_manifest(self):
        for level in clips.LEVELS:
            name = f"real-one-l{-level}-clean.wav"
            meta = self.clip(name)
            placed = self.samples(name)[meta["source_start"]:meta["source_end"]]
            measured = clips.dbfs(clips.p90(clips.frame_levels(placed)))
            self.assertAlmostEqual(measured, level, delta=0.1, msg=name)
            self.assertEqual(meta["level_dbfs"], level)

    def test_snr_matches_the_manifest(self):
        for level in clips.LEVELS:
            clean = self.samples(f"real-one-l{-level}-clean.wav")
            for bed in clips.BEDS:
                for snr in clips.SNRS:
                    name = f"real-one-l{-level}-{bed}{snr}.wav"
                    meta = self.clip(name)
                    noisy = self.samples(name)
                    noise = list(map(operator.sub, noisy, clean))
                    first, last = meta["speech_start"], meta["speech_end"]
                    measured = 20 * math.log10(clips.rms(clean[first:last]) / clips.rms(noise))
                    self.assertAlmostEqual(measured, snr, delta=0.3, msg=name)
                    self.assertAlmostEqual(clips.dbfs(clips.rms(noise)), meta["noise_rms_dbfs"], delta=0.3, msg=name)

    def test_peaks_and_loudest_frame_are_those_of_the_file(self):
        for name in ("real-one-l46-hiss10.wav", "noise-clicks-0.wav"):
            samples = self.samples(name)
            meta = self.clip(name)
            self.assertAlmostEqual(clips.dbfs(max(map(abs, samples))), meta["peak_dbfs"], delta=0.01)
            self.assertAlmostEqual(clips.dbfs(max(clips.frame_levels(samples))), meta["loudest_frame_dbfs"], delta=0.01)
        self.assertGreater(self.clip("noise-clicks-0.wav")["peak_dbfs"],
                           self.clip("noise-clicks-0.wav")["loudest_frame_dbfs"])

    def test_speech_range_is_the_sound_in_the_source(self):
        first, last = self.sources[0]["speech"]
        self.assertAlmostEqual(first, RATE // 5, delta=2 * clips.FRAME)
        self.assertAlmostEqual(last, len(self.sources[0]["samples"]) - RATE // 5, delta=2 * clips.FRAME)

    def test_normal_speech_is_unchanged(self):
        self.assertEqual(self.samples("real-one-normal.wav"), self.sources[0]["samples"])
        self.assertFalse(self.clip("real-one-normal.wav")["synthetic"])

    def test_click_comes_first_and_the_pause_is_longer_than_the_trail_margin(self):
        meta = self.clip("real-one-click-l53-clean.wav")
        samples = self.samples("real-one-click-l53-clean.wav")
        clicked = samples[clips.CLICK_AT:clips.CLICK_AT + clips.FRAME]
        self.assertGreater(max(map(abs, clicked)), 0.5)
        between = samples[clips.CLICK_AT + clips.FRAME:meta["source_start"]]
        self.assertEqual(max(map(abs, between)), 0)
        self.assertGreater(len(between), int(0.35 * RATE))
        self.assertLess(max(map(abs, samples[meta["source_start"]:])), 0.02)

    def test_long_tail_is_forty_seconds_after_the_speech(self):
        for kind in ("silence", "hiss"):
            name = f"real-one-tail-l46-{kind}.wav"
            meta = self.clip(name)
            self.assertEqual(len(self.samples(name)) - meta["source_end"], 40 * RATE)

    def test_background_and_noise_are_marked_not_to_type(self):
        for clip in self.manifest["clips"]:
            self.assertEqual(clip["should_type"], clip["case"] not in ("noise", "background"), clip["file"])
        kinds = {clip["noise"] for clip in self.manifest["clips"] if clip["case"] == "noise"}
        self.assertEqual(kinds, {"silence", "hiss", "hum", "clicks", "cough", "typing", "cue"})
        levels = {clip["level_dbfs"] for clip in self.manifest["clips"] if clip["case"] == "background"}
        self.assertEqual(levels, set(clips.BACKGROUND_LEVELS))

    def test_the_same_seed_writes_the_same_files(self):
        again = self.root / "again"
        clips.build(again, self.sources, 7, CUE)
        self.assertEqual(json.loads((again / "manifest.json").read_text()), self.manifest)
        for clip in self.manifest["clips"]:
            self.assertEqual((again / clip["file"]).read_bytes(), (self.out / clip["file"]).read_bytes(), clip["file"])

    def test_another_seed_changes_the_noise(self):
        other = self.root / "other"
        clips.build(other, self.sources, 8, CUE)
        name = "real-one-l46-hiss10.wav"
        self.assertNotEqual((other / name).read_bytes(), (self.out / name).read_bytes())

    def test_the_size_limit_stops_before_anything_is_written(self):
        out = self.root / "too-big"
        with self.assertRaises(SystemExit):
            clips.build(out, self.sources, 7, CUE, max_bytes=1_000)
        self.assertFalse(out.exists())


if __name__ == "__main__":
    unittest.main()
