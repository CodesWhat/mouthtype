#!/usr/bin/env python3
"""Assembles the ASR bake-off corpus: one directory of audio files with same-basename .txt references.

Usage: python3 -I scripts/bakeoff-corpus.py [--librispeech] OUT_DIR LIBRISPEECH_AND_SYNTH_DIR
       python3 -I scripts/bakeoff-corpus.py --write-librispeech-manifest [COUNT]
       python3 -I scripts/bakeoff-corpus.py --ami OUT_DIR
       python3 -I scripts/bakeoff-corpus.py --fleurs OUT_DIR
       python3 -I scripts/bakeoff-corpus.py --silence OUT_DIR

Default build is the 119-clip set. --librispeech builds the 409-clip set instead: the real-* clips come
from the pinned manifest scripts/bakeoff-librispeech-manifest.json (first 300 rows of LibriSpeech
test-clean, dataset revision pinned, every download checked against its SHA-256, any mismatch aborts)
rather than from the bench corpus directory. --write-librispeech-manifest re-pins the manifest from the
live dataset, and is only for deliberately changing the corpus.

Pulls together three sets, each prefixed so the bench report can group them:
  real-*       LibriSpeech test-clean utterances (copied from the bench corpus, usually bench-cache/corpus)
  synthetic-*  the bench corpus `say` clips, plus the daily-use fixture clips (clean, two noise levels, long)
  custom-*     the vocabulary clips from scripts/boost-eval-clips.py (tricky names and ordinary sentences)

Three further sets, each in its own directory:
  --ami      150 AMI headset-mic utterances (CC BY 4.0), real-ami-*, from the pinned manifest
             scripts/bakeoff-ami-manifest.json (--write-ami-manifest re-pins it)
  --fleurs   30 FLEURS test clips each in German, French and Spanish (CC BY 4.0), de-* fr-* es-*, from a pinned commit
  --silence  generated silence and noise with empty references, custom-silence-* and custom-noise-*

Run with: mouthtype-bench run --engines parakeet-tdt-v3,parakeet-ultra,nemotron-unified --corpus OUT_DIR --english-hint
"""
import array
import csv
import hashlib
import io
import json
import math
import random
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = ROOT / "scripts/bakeoff-librispeech-manifest.json"
ROWS_URL = "https://datasets-server.huggingface.co/rows"
PAGE = 100  # the rows endpoint caps length at 100
DEFAULT_COUNT = 300
AMI_MANIFEST_PATH = ROOT / "scripts/bakeoff-ami-manifest.json"
AMI_PAGES, AMI_PER_PAGE = 30, 5
FLEURS_REVISION = "70bb2e84b976b7e960aa89f1c648e09c59f894dd"
FLEURS_LANGUAGES = {"de": "de_de", "fr": "fr_fr", "es": "es_419"}
FLEURS_COUNT = 30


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
    request = urllib.request.Request(url, headers={"User-Agent": "speech-bench-corpus"})
    for wait in (5, 15, 30, 60, 120, None):
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                if response.status != 200:
                    raise CorpusError(f"{url} returned HTTP {response.status}")
                return response.read()
        except urllib.error.HTTPError as error:
            # The rows endpoint rate limits a corpus this size.
            if error.code != 429 or wait is None:
                raise
            time.sleep(wait)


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


def ami_page(offset: int, length: int) -> list[dict]:
    query = urllib.parse.urlencode(
        {"dataset": "edinburghcstr/ami", "config": "ihm", "split": "test", "offset": offset, "length": length}
    )
    return json.loads(http_get(f"{ROWS_URL}?{query}"))["rows"]


def write_ami_manifest() -> int:
    """Pins 150 utterances spread across the test split: from each of 30 evenly spaced pages of 100 rows,
    the first 5 that last 2 to 30 seconds and have at least 4 words."""
    info = json.loads(http_get("https://datasets-server.huggingface.co/size?dataset=edinburghcstr/ami"))
    total = next(s["num_rows"] for s in info["size"]["splits"] if s["config"] == "ihm" and s["split"] == "test")
    clips, revisions = [], set()
    for page in range(AMI_PAGES):
        picked = 0
        for entry in ami_page(page * total // AMI_PAGES, PAGE):
            row = entry["row"]
            if not 2 <= row["end_time"] - row["begin_time"] <= 30 or len(row["text"].split()) < 4:
                continue
            src = row["audio"][0]["src"]
            revisions.add(revision_from_audio_url(src))
            clips.append(
                {"row": entry["row_idx"], "id": row["audio_id"], "sha256": hashlib.sha256(http_get(src)).hexdigest(), "text": row["text"]}
            )
            picked += 1
            if picked == AMI_PER_PAGE:
                break
    if len(revisions) != 1 or None in revisions:
        raise CorpusError(f"rows span revisions {revisions}")
    manifest = {"dataset": "edinburghcstr/ami", "config": "ihm", "split": "test", "revision": revisions.pop(), "clips": clips}
    validate_manifest(manifest)
    AMI_MANIFEST_PATH.write_text(json.dumps(manifest, indent=1) + "\n")
    print(f"pinned {len(clips)} clips at revision {manifest['revision']} in {AMI_MANIFEST_PATH}")
    return 0


def fetch_ami(out: Path) -> None:
    manifest = json.loads(AMI_MANIFEST_PATH.read_text())
    pages: dict[int, dict] = {}
    for clip in validate_manifest(manifest):
        if clip["row"] not in pages:
            pages = {entry["row_idx"]: entry["row"] for entry in ami_page(clip["row"], PAGE)}
        row = pages[clip["row"]]
        src = row["audio"][0]["src"]
        if row["audio_id"] != clip["id"] or revision_from_audio_url(src) != manifest["revision"]:
            raise CorpusError(f"{clip['id']}: the dataset moved from the pinned revision")
        audio = http_get(src)
        verify_sha256(audio, clip["sha256"], clip["id"])
        (out / f"real-ami-{clip['id']}.wav").write_bytes(audio)
        (out / f"real-ami-{clip['id']}.txt").write_text(clip["text"] + "\n")


def fetch_fleurs(out: Path) -> None:
    """The first 30 recordings in each pinned test archive, one per sentence. The archive is read as a stream
    and dropped once the 30 are out, so most of it is never downloaded."""
    base = f"https://huggingface.co/datasets/google/fleurs/resolve/{FLEURS_REVISION}/data"
    for prefix, config in FLEURS_LANGUAGES.items():
        table = io.StringIO(http_get(f"{base}/{config}/test.tsv").decode())
        rows = {r[1]: (r[0], r[2]) for r in csv.reader(table, delimiter="\t", quoting=csv.QUOTE_NONE)}
        seen: set[str] = set()
        request = urllib.request.Request(f"{base}/{config}/audio/test.tar.gz", headers={"User-Agent": "speech-bench-corpus"})
        with urllib.request.urlopen(request, timeout=120) as response, tarfile.open(fileobj=response, mode="r|gz") as archive:
            for member in archive:
                name = Path(member.name).name
                if not member.isfile() or name not in rows or rows[name][0] in seen:
                    continue
                sentence, text = rows[name]
                seen.add(sentence)
                stem = f"{prefix}-fleurs-{sentence}-{Path(name).stem}"
                (out / f"{stem}.wav").write_bytes(archive.extractfile(member).read())
                (out / f"{stem}.txt").write_text(text + "\n")
                if len(seen) == FLEURS_COUNT:
                    break
        if len(seen) != FLEURS_COUNT:
            raise CorpusError(f"{config}: found {len(seen)} of {FLEURS_COUNT} clips")


def write_wav(path: Path, samples: list[float]) -> None:
    pcm = array.array("h", (max(-32768, min(32767, round(v * 32767))) for v in samples))
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(16000)
        wav.writeframes(pcm.tobytes())
    path.with_suffix(".txt").write_text("\n")


def scaled(samples: list[float], dbfs: float) -> list[float]:
    rms = math.sqrt(sum(v * v for v in samples) / len(samples)) or 1
    return [v * 10 ** (dbfs / 20) / rms for v in samples]


def make_silence(out: Path) -> None:
    """Deterministic clips with nobody speaking: digital silence, white, brown and mains-hum noise, and key clicks."""
    for seconds in (2, 5, 20):
        write_wav(out / f"custom-silence-{seconds:02d}s.wav", [0.0] * (16000 * seconds))
    rng = random.Random(20261227)
    for seconds in (3, 10):
        count = 16000 * seconds
        white = [rng.uniform(-1, 1) for _ in range(count)]
        brown, level = [], 0.0
        for value in white:
            level = 0.98 * level + value
            brown.append(level)
        hum = [math.sin(2 * math.pi * 60 * i / 16000) + 0.4 * math.sin(2 * math.pi * 180 * i / 16000) for i in range(count)]
        clicks = [0.0] * count
        for start in range(2000, count - 400, 3100):
            for i in range(400):
                clicks[start + i] = rng.uniform(-1, 1) * math.exp(-i / 60)
        for kind, samples in (("white", white), ("brown", brown), ("hum", hum), ("clicks", clicks)):
            for dbfs in (-50, -30):
                write_wav(out / f"custom-noise-{kind}-{-dbfs}db-{seconds:02d}s.wav", scaled(samples, dbfs))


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
    builders = {"--ami": fetch_ami, "--fleurs": fetch_fleurs, "--silence": make_silence}
    try:
        if args == ["--write-ami-manifest"]:
            return write_ami_manifest()
        if len(args) == 2 and args[0] in builders:
            out = Path(args[1]).expanduser().resolve()
            out.mkdir(parents=True, exist_ok=False)
            builders[args[0]](out)
            print(f"{len(list(out.glob('*.txt')))} clips in {out}")
            return 0
    except (CorpusError, OSError, ValueError, KeyError, tarfile.TarError) as error:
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
