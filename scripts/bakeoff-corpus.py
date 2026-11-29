#!/usr/bin/env python3
"""Assembles the ASR bake-off corpus: one directory of audio files with same-basename .txt references.

Usage: python3 -I scripts/bakeoff-corpus.py [--librispeech] OUT_DIR LIBRISPEECH_AND_SYNTH_DIR
       python3 -I scripts/bakeoff-corpus.py --write-librispeech-manifest [COUNT]

Default build is the 119-clip set. --librispeech builds the 409-clip set instead: the real-* clips come
from the pinned manifest scripts/bakeoff-librispeech-manifest.json (first 300 rows of LibriSpeech
test-clean, dataset revision pinned, every download checked against its SHA-256, any mismatch aborts)
rather than from the bench corpus directory. --write-librispeech-manifest re-pins the manifest from the
live dataset, and is only for deliberately changing the corpus.

Pulls together three sets, each prefixed so the bench report can group them:
  real-*       LibriSpeech test-clean utterances (copied from the bench corpus, usually bench-cache/corpus)
  synthetic-*  the bench corpus `say` clips, plus the daily-use fixture clips (clean, two noise levels, long)
  custom-*     the vocabulary clips from scripts/boost-eval-clips.py (tricky names and ordinary sentences)

Run with: mouthtype-bench run --engines parakeet-tdt-v3,parakeet-ultra,nemotron-unified --corpus OUT_DIR --english-hint
"""
import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = ROOT / "scripts/bakeoff-librispeech-manifest.json"
ROWS_URL = "https://datasets-server.huggingface.co/rows"
PAGE = 100  # the rows endpoint caps length at 100
DEFAULT_COUNT = 300


class CorpusError(Exception):
    pass


def validate_manifest(manifest: dict) -> list[dict]:
    """Returns the clip entries after checking the manifest is well formed. Raises CorpusError otherwise."""
    for key in ("dataset", "config", "split", "revision", "clips"):
        if key not in manifest:
            raise CorpusError(f"manifest is missing '{key}'")
    clips = manifest["clips"]
    if not clips:
        raise CorpusError("manifest has no clips")
    seen = set()
    for clip in clips:
        for key in ("id", "sha256", "text"):
            if not isinstance(clip.get(key), str) or not clip[key]:
                raise CorpusError(f"manifest clip is missing '{key}': {clip}")
        digest = clip["sha256"]
        if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
            raise CorpusError(f"manifest clip {clip['id']} has a malformed sha256")
        if clip["id"] in seen:
            raise CorpusError(f"manifest lists {clip['id']} twice")
        seen.add(clip["id"])
    return clips


def select_clips(manifest: dict, count: int | None = None) -> list[dict]:
    """The deterministic selection: the manifest's clips in row order, optionally only the first `count`."""
    clips = validate_manifest(manifest)
    if count is None:
        return clips
    if count < 1 or count > len(clips):
        raise CorpusError(f"count {count} is outside the manifest's 1...{len(clips)} clips")
    return clips[:count]


def verify_sha256(audio: bytes, expected: str, clip_id: str) -> None:
    actual = hashlib.sha256(audio).hexdigest()
    if actual != expected:
        raise CorpusError(f"{clip_id}: SHA-256 mismatch (expected {expected}, got {actual})")


def revision_from_audio_url(src: str) -> str | None:
    """The cached-assets URL path is /cached-assets/<dataset>/--/<revision>/--/..., so the revision is readable from it."""
    parts = urllib.parse.urlparse(src).path.split("/")
    for index, part in enumerate(parts):
        if part == "--" and index + 1 < len(parts):
            return parts[index + 1]
    return None


def http_get(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "mouthtype-bakeoff-corpus"})
    with urllib.request.urlopen(request, timeout=60) as response:
        if response.status != 200:
            raise CorpusError(f"{url} returned HTTP {response.status}")
        return response.read()


def fetch_rows(dataset: str, config: str, split: str, count: int) -> list[dict]:
    rows: list[dict] = []
    while len(rows) < count:
        query = urllib.parse.urlencode(
            {"dataset": dataset, "config": config, "split": split, "offset": len(rows), "length": min(PAGE, count - len(rows))}
        )
        page = json.loads(http_get(f"{ROWS_URL}?{query}"))["rows"]
        if not page:
            raise CorpusError(f"rows endpoint returned no rows at offset {len(rows)}")
        rows.extend(entry["row"] for entry in page)
    return rows


def fetch_pinned_librispeech(manifest: dict, out: Path, count: int | None = None) -> int:
    """Downloads the manifest's clips into `out` as real-<id>.flac plus a same-basename .txt reference.
    Every file is checked against its pinned SHA-256 and the dataset revision before anything is written."""
    clips = select_clips(manifest, count)
    rows = fetch_rows(manifest["dataset"], manifest["config"], manifest["split"], len(clips))
    for clip, row in zip(clips, rows):
        if row["id"] != clip["id"]:
            raise CorpusError(f"row order drifted: expected {clip['id']}, got {row['id']}")
        src = row["audio"][0]["src"]
        if revision_from_audio_url(src) != manifest["revision"]:
            raise CorpusError(f"{clip['id']}: dataset revision is not the pinned {manifest['revision']}")
        audio = http_get(src)
        verify_sha256(audio, clip["sha256"], clip["id"])
        if row["text"] != clip["text"]:
            raise CorpusError(f"{clip['id']}: reference text differs from the manifest")
        (out / f"real-{clip['id']}.flac").write_bytes(audio)
        (out / f"real-{clip['id']}.txt").write_text(clip["text"] + "\n")
    return len(clips)


def write_manifest(count: int) -> int:
    dataset, config, split = "openslr/librispeech_asr", "clean", "test"
    rows = fetch_rows(dataset, config, split, count)
    revisions = {revision_from_audio_url(row["audio"][0]["src"]) for row in rows}
    if len(revisions) != 1 or None in revisions:
        raise CorpusError(f"rows span revisions {revisions}")
    clips = [
        {"id": row["id"], "sha256": hashlib.sha256(http_get(row["audio"][0]["src"])).hexdigest(), "text": row["text"]}
        for row in rows
    ]
    manifest = {"dataset": dataset, "config": config, "split": split, "revision": revisions.pop(), "clips": clips}
    validate_manifest(manifest)
    MANIFEST_PATH.write_text(json.dumps(manifest, indent=1) + "\n")
    print(f"pinned {len(clips)} clips at revision {manifest['revision']} in {MANIFEST_PATH}")
    return 0


def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--write-librispeech-manifest" and len(args) <= 2:
        try:
            return write_manifest(int(args[1]) if len(args) == 2 else DEFAULT_COUNT)
        except (CorpusError, OSError, ValueError) as error:
            print(f"error: {error}", file=sys.stderr)
            return 1
    pinned = "--librispeech" in args
    args = [arg for arg in args if arg != "--librispeech"]
    if len(args) != 2:
        print(__doc__)
        return 2
    out = Path(args[0]).expanduser().resolve()
    bench_corpus = Path(args[1]).expanduser().resolve()
    manifest = None
    if pinned:
        try:
            manifest = json.loads(MANIFEST_PATH.read_text())
            validate_manifest(manifest)
        except (CorpusError, OSError, ValueError) as error:
            print(f"error: {error}", file=sys.stderr)
            return 1
    out.mkdir(parents=True, exist_ok=False)
    for audio in bench_corpus.iterdir():
        if pinned and audio.name.startswith("real-"):
            continue
        if audio.suffix in {".flac", ".aiff", ".wav", ".txt"}:
            shutil.copy2(audio, out / audio.name)
    if manifest is not None:
        try:
            fetch_pinned_librispeech(manifest, out)
        except (CorpusError, OSError, ValueError, KeyError) as error:
            shutil.rmtree(out)
            print(f"error: {error}; removed {out}", file=sys.stderr)
            return 1
    with tempfile.TemporaryDirectory(prefix="bakeoff-") as scratch:
        daily = Path(scratch) / "daily"
        subprocess.run([sys.executable, "-I", str(ROOT / "scripts/evaluate-mac-daily-use.py"), "--output-dir", str(daily), "--prepare-only"], check=True)
        for path in (daily / "corpus").glob("synthetic-*"):
            if path.suffix in {".wav", ".txt"}:
                shutil.copy2(path, out / path.name)
        names = Path(scratch) / "names"
        subprocess.run([sys.executable, "-I", str(ROOT / "scripts/boost-eval-clips.py"), str(names)], check=True)
        manifest = json.loads((names / "manifest.json").read_text())
        for clip in manifest["clips"]:
            stem = "custom-" + Path(clip["file"]).stem
            shutil.copy2(names / clip["file"], out / (stem + ".wav"))
            (out / (stem + ".txt")).write_text(clip["text"] + "\n")
    print(f"{len(list(out.glob('*.txt')))} clips in {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
