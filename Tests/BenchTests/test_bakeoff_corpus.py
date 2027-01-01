import hashlib
import importlib.util
import json
from pathlib import Path
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("bakeoff_corpus", ROOT / "scripts/bakeoff-corpus.py")
corpus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(corpus)

REVISION = "71cacbfb7e2354c4226d01e70d77d5fca3d04ba1"


def make_manifest(count=3):
    return {
        "dataset": "openslr/librispeech_asr",
        "config": "clean",
        "split": "test",
        "revision": REVISION,
        "clips": [
            {"id": f"1-2-{index:04d}", "sha256": hashlib.sha256(f"audio{index}".encode()).hexdigest(), "text": f"WORDS {index}"}
            for index in range(count)
        ],
    }


class CommittedManifestTests(unittest.TestCase):
    def setUp(self):
        self.manifest = json.loads(corpus.MANIFEST_PATH.read_text())

    def test_has_the_300_clip_selection_at_a_pinned_revision(self):
        clips = corpus.select_clips(self.manifest)
        self.assertEqual(len(clips), corpus.DEFAULT_COUNT)
        self.assertEqual(len(self.manifest["revision"]), 40)
        self.assertEqual(clips[0]["id"], "6930-75918-0000")

    def test_selection_is_deterministic_row_order(self):
        self.assertEqual(corpus.select_clips(self.manifest), corpus.select_clips(self.manifest))
        self.assertEqual(corpus.select_clips(self.manifest, 10), self.manifest["clips"][:10])


class ValidationTests(unittest.TestCase):
    def test_rejects_malformed_manifests(self):
        manifest = make_manifest()
        del manifest["revision"]
        with self.assertRaises(corpus.CorpusError):
            corpus.validate_manifest(manifest)
        for mutate in (
            lambda m: m["clips"].clear(),
            lambda m: m["clips"][0].update(sha256="abc"),
            lambda m: m["clips"][0].update(sha256="G" * 64),
            lambda m: m["clips"][1].update(id=m["clips"][0]["id"]),
            lambda m: m["clips"][0].update(text=""),
        ):
            manifest = make_manifest()
            mutate(manifest)
            with self.assertRaises(corpus.CorpusError):
                corpus.validate_manifest(manifest)

    def test_count_must_fit_the_manifest(self):
        for count in (0, 4):
            with self.assertRaises(corpus.CorpusError):
                corpus.select_clips(make_manifest(), count)

    def test_sha256_mismatch_fails_closed(self):
        digest = hashlib.sha256(b"audio0").hexdigest()
        corpus.verify_sha256(b"audio0", digest, "x")
        with self.assertRaises(corpus.CorpusError):
            corpus.verify_sha256(b"tampered", digest, "x")

    def test_revision_comes_from_the_cached_assets_path(self):
        src = f"https://datasets-server.huggingface.co/cached-assets/openslr/librispeech_asr/--/{REVISION}/--/clean/test/0/audio/audio.flac?Expires=1"
        self.assertEqual(corpus.revision_from_audio_url(src), REVISION)
        self.assertIsNone(corpus.revision_from_audio_url("https://example.com/a.flac"))


class FetchTests(unittest.TestCase):
    def rows(self, manifest, revision=REVISION):
        return [
            {"id": clip["id"], "text": clip["text"], "audio": [{"src": f"https://h/cached-assets/d/--/{revision}/--/{clip['id']}.flac"}]}
            for clip in manifest["clips"]
        ]

    def run_fetch(self, manifest, rows, audio_for):
        import tempfile

        with tempfile.TemporaryDirectory() as scratch:
            out = Path(scratch)
            with mock.patch.object(corpus, "fetch_rows", return_value=rows), mock.patch.object(
                corpus, "http_get", side_effect=lambda src: audio_for(src)
            ):
                try:
                    corpus.fetch_pinned_librispeech(manifest, out)
                finally:
                    files = sorted(path.name for path in out.iterdir())
        return files

    def audio_for(self, src):
        index = int(src.rsplit("-", 1)[1].split(".")[0])
        return f"audio{index}".encode()

    def test_writes_audio_and_reference_pairs(self):
        manifest = make_manifest()
        files = self.run_fetch(manifest, self.rows(manifest), self.audio_for)
        self.assertEqual(len(files), 6)
        self.assertIn("real-1-2-0000.flac", files)
        self.assertIn("real-1-2-0002.txt", files)

    def test_hash_mismatch_aborts(self):
        manifest = make_manifest()
        with self.assertRaises(corpus.CorpusError):
            self.run_fetch(manifest, self.rows(manifest), lambda src: b"wrong")

    def test_revision_drift_aborts_before_download(self):
        manifest = make_manifest()
        with self.assertRaises(corpus.CorpusError):
            self.run_fetch(manifest, self.rows(manifest, revision="0" * 40), self.audio_for)

    def test_row_order_or_text_drift_aborts(self):
        manifest = make_manifest()
        rows = self.rows(manifest)
        rows[0], rows[1] = rows[1], rows[0]
        with self.assertRaises(corpus.CorpusError):
            self.run_fetch(manifest, rows, self.audio_for)
        rows = self.rows(manifest)
        rows[0]["text"] = "CHANGED"
        with self.assertRaises(corpus.CorpusError):
            self.run_fetch(manifest, rows, self.audio_for)

class ExtraSetTests(unittest.TestCase):
    def test_committed_ami_manifest_is_pinned(self):
        manifest = json.loads(corpus.AMI_MANIFEST_PATH.read_text())
        clips = corpus.validate_manifest(manifest)
        self.assertEqual(len(clips), corpus.AMI_PAGES * corpus.AMI_PER_PAGE)
        self.assertEqual(len(manifest["revision"]), 40)
        self.assertTrue(all(isinstance(clip["row"], int) for clip in clips))

    def test_silence_set_is_deterministic_with_empty_references(self):
        import tempfile

        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            corpus.make_silence(Path(first))
            corpus.make_silence(Path(second))
            names = sorted(path.name for path in Path(first).iterdir())
            self.assertEqual(len(names), 38)
            for name in names:
                data = (Path(first) / name).read_bytes()
                self.assertEqual(data, (Path(second) / name).read_bytes())
                if name.endswith(".txt"):
                    self.assertEqual(data.strip(), b"")


if __name__ == "__main__":
    unittest.main()
