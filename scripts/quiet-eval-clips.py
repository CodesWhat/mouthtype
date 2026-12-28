#!/usr/bin/env python3
"""Builds the soft-speech evaluation clips for `mouthtype-bench quiet-eval` and writes manifest.json.

Usage: python3 -I scripts/quiet-eval-clips.py [--out DIR] [--source DIR ...] [--seed N] [--no-say]

Speech comes from `--source` folders (audio with a same-name .txt, default bench-cache/corpus) and from macOS `say`
(Samantha, and Whisper when installed). Only files named real-* count as real recordings. Everything else is labeled
synthetic. Levels are dBFS of the 90th percentile 10 ms frame RMS of the speech. SNR is the speech RMS over the span
that holds speech, against the noise RMS. All noise is seeded, so a rerun writes the same files. `say` itself can
change between macOS versions.

The clips are 16 kHz mono 16-bit WAV. Scaled and synthetic audio is not real whispering.
"""
import argparse
import array
import json
import math
import operator
import random
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RATE = 16_000
FRAME = 160
FULL = 32768.0
SILENCE_DB = -120.0

LEVELS = (-30, -40, -46, -49, -53, -58)
SNRS = (20, 10, 3)
BEDS = ("hiss", "hum")
CLICK_LEVELS = (-30, -46, -53)
TAIL_LEVELS = (-30, -46)
BACKGROUND_LEVELS = (-50, -56, -62, -68)
# Speech is the frames within this much of the clip's 90th percentile frame, in runs of at least SPEECH_RUN frames.
SPEECH_RANGE_DB = 25.0
SPEECH_RUN = 3
PAD = RATE // 2
CLICK_AT = int(0.3 * RATE)
# Well past the trimmer's 0.35 s trailing margin.
CLICK_PAUSE = int(1.5 * RATE)
TAIL = 40 * RATE
MAX_BYTES = 1_000_000_000

SENTENCES = (
    "Sounds good, I'll send it over now.",
    "Hey, can you check the staging deploy before the meeting? The health check looks off.",
    "Please move the design review to Thursday afternoon and tell the whole team.",
    "I finished the first draft last night, so you can read it whenever you like.",
    "Remind me to call the landlord about the lease renewal tomorrow morning.",
    "The package should arrive on Friday, but nobody will be home before six.",
)
VOICES = ("Samantha", "Whisper")


def dbfs(amplitude):
    return max(SILENCE_DB, 20 * math.log10(amplitude)) if amplitude > 0 else SILENCE_DB


def amplitude(db):
    return 10 ** (db / 20)


def rms(samples):
    return math.sqrt(sum(map(operator.mul, samples, samples)) / len(samples)) if len(samples) else 0.0


def frame_levels(samples):
    """RMS of each whole 10 ms frame."""
    return [rms(samples[start:start + FRAME]) for start in range(0, len(samples) - FRAME + 1, FRAME)]


def p90(levels):
    ordered = sorted(levels)
    return ordered[min(len(ordered) - 1, len(ordered) * 9 // 10)] if ordered else 0.0


def speech_range(samples):
    """First to last sample of speech in a clean source, or None when it has none."""
    levels = frame_levels(samples)
    floor = p90(levels) * amplitude(-SPEECH_RANGE_DB)
    first = last = None
    run = 0
    for index, level in enumerate(levels):
        run = run + 1 if level > floor else 0
        if run >= SPEECH_RUN:
            if first is None:
                first = index - SPEECH_RUN + 1
            last = index
    return None if first is None else (first * FRAME, (last + 1) * FRAME)


def read_wav(path):
    """Samples in -1...1 of a 16 kHz mono 16-bit WAV, or None for any other format."""
    try:
        with wave.open(str(path), "rb") as audio:
            if (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) != (RATE, 1, 2):
                return None
            data = array.array("h", audio.readframes(audio.getnframes()))
    except (wave.Error, EOFError):
        return None
    if sys.byteorder == "big":
        data.byteswap()
    return [value / FULL for value in data]


def load_audio(path, scratch):
    samples = read_wav(path) if path.suffix.lower() == ".wav" else None
    if samples is None:
        converted = scratch / (path.stem + "-16k.wav")
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(path), str(converted)], check=True)
        samples = read_wav(converted)
    if samples is None:
        raise SystemExit(f"Could not read {path}")
    return samples


def installed_voices():
    out = subprocess.run(["say", "-v", "?"], check=True, capture_output=True, text=True).stdout
    names = set()
    for line in out.splitlines():
        fields = line.partition("#")[0].rsplit(None, 1)
        if len(fields) == 2:
            names.add(fields[0].partition(" (")[0].strip())
    return names


def source(name, voice, group, text, samples):
    spoken = speech_range(samples)
    if spoken is None:
        raise SystemExit(f"{name} holds no speech")
    return {"name": name, "voice": voice, "group": group, "synthetic": group != "real", "text": text,
            "samples": samples, "speech": spoken}


def folder_sources(directory, scratch, max_seconds):
    found = []
    for path in sorted(directory.iterdir()):
        text = path.with_suffix(".txt")
        if path.suffix.lower() not in (".wav", ".flac", ".aiff", ".aif", ".caf", ".m4a") or not text.is_file():
            continue
        # The bench corpus's own `say` clips. The voices below replace them.
        if path.name.startswith("synthetic-"):
            continue
        samples = load_audio(path, scratch)
        if len(samples) > max_seconds * RATE:
            continue
        group = "real" if path.name.startswith("real-") else "folder"
        found.append(source(path.stem, None, group, text.read_text(encoding="utf-8").strip(), samples))
    return found


def say_sources(scratch):
    voices = installed_voices()
    found = []
    for voice in VOICES:
        if voice not in voices:
            print(f"say voice {voice} is not installed, skipped", file=sys.stderr)
            continue
        for index, text in enumerate(SENTENCES):
            name = f"say-{voice.lower()}-{index}"
            path = scratch / f"{name}.wav"
            subprocess.run(["say", "-v", voice, "-o", str(path), "--data-format=LEI16@16000", text], check=True)
            found.append(source(name, voice, voice.lower(), text, load_audio(path, scratch)))
    return found


class Noise:
    """Seeded noise, cut from one bed per kind so that building hundreds of clips stays fast."""

    def __init__(self, seed):
        self.seed = seed
        rng = random.Random(f"{seed}:hiss")
        self.hiss = [rng.gauss(0, 1) for _ in range(90 * RATE)]
        # 60 Hz mains hum with two harmonics. One second holds whole periods of all three.
        self.hum = [sum(gain * math.sin(2 * math.pi * hz * i / RATE) for hz, gain in ((60, 1.0), (120, 0.5), (180, 0.25)))
                    for i in range(RATE)]

    def bed(self, kind, count, key, level_db):
        """`count` samples of noise at `level_db` RMS. "silence" is digital zeros."""
        if kind == "silence":
            return [0.0] * count
        data = self.hiss if kind == "hiss" else self.hum
        offset = random.Random(f"{self.seed}:{key}").randrange(len(data))
        repeats = (offset + count) // len(data) + 1
        cut = (data * repeats)[offset:offset + count]
        gain = amplitude(level_db) / rms(cut)
        return [value * gain for value in cut]


def burst(rng, seconds, peak):
    """Noise that starts loud and dies away."""
    count = int(seconds * RATE)
    values = [rng.uniform(-1, 1) * math.exp(-5 * i / count) for i in range(count)]
    top = max(map(abs, values))
    return [value * peak / top for value in values]


def add(into, piece, at):
    end = min(len(into), at + len(piece))
    into[at:end] = map(operator.add, into[at:end], piece[:end - at])


def click(rng):
    return burst(rng, 0.008, 0.7)


def spec(name, case, length, build, *, text="", origin=None, level=None, noise="none", snr=None, should_type=True,
         speech=None, placed=None, noise_db=None):
    """One clip to write. `build` makes its samples, so the size is known before any audio is made."""
    meta = {
        "file": f"{name}.wav", "case": case, "source": origin["name"] if origin else None,
        "voice": origin["voice"] if origin else None, "group": origin["group"] if origin else None,
        "synthetic": origin["synthetic"] if origin else True, "level_dbfs": level, "noise": noise, "snr_db": snr,
        "text": text, "should_type": should_type,
        "speech_start": speech[0] if speech else None, "speech_end": speech[1] if speech else None,
        "source_start": placed[0] if placed else None, "source_end": placed[1] if placed else None,
        "noise_rms_dbfs": noise_db,
    }
    return meta, length, build


def gain_for(origin, level):
    return amplitude(level) / p90(frame_levels(origin["samples"]))


def placed_speech(origin, start):
    first, last = origin["speech"]
    return (start + first, start + last), (start, start + len(origin["samples"]))


def speech_rms_db(origin, gain):
    first, last = origin["speech"]
    return dbfs(rms(origin["samples"][first:last]) * gain)


def speech_spec(noise, name, case, origin, level, *, bed="none", snr=None, lead=PAD, tail=PAD, noise_db=None,
                with_click=False, should_type=True):
    """The source scaled to `level`, after `lead` samples and before `tail` samples, over a bed."""
    count = len(origin["samples"])
    start = lead + (CLICK_AT + CLICK_PAUSE if with_click else 0)
    length = start + count + tail
    gain = gain_for(origin, level)
    if snr is not None:
        noise_db = speech_rms_db(origin, gain) - snr
    speech, placed = placed_speech(origin, start)

    def build():
        samples = [0.0] * length
        if bed != "none":
            samples = noise.bed(bed, length, name, noise_db if noise_db is not None else SILENCE_DB)
        add(samples, [value * gain for value in origin["samples"]], start)
        if with_click:
            add(samples, click(random.Random(f"{noise.seed}:{name}:click")), CLICK_AT)
        return samples

    return spec(name, case, length, build, text=origin["text"], origin=origin, level=level, noise=bed, snr=snr,
                should_type=should_type, speech=speech, placed=placed, noise_db=noise_db)


def speech_specs(noise, sources, special):
    specs = []
    for origin in sources:
        name = origin["name"]
        spoken, placed = placed_speech(origin, 0)
        specs.append(spec(f"{name}-normal", "normal", len(origin["samples"]), lambda o=origin: list(o["samples"]),
                          text=origin["text"], origin=origin, speech=spoken, placed=placed))
        for level in LEVELS:
            specs.append(speech_spec(noise, f"{name}-l{-level}-clean", "level", origin, level))
            for bed in BEDS:
                for snr in SNRS:
                    specs.append(speech_spec(noise, f"{name}-l{-level}-{bed}{snr}", "level", origin, level,
                                             bed=bed, snr=snr))
    for origin in special:
        name = origin["name"]
        for level in CLICK_LEVELS:
            specs.append(speech_spec(noise, f"{name}-click-l{-level}-clean", "click", origin, level,
                                     lead=0, with_click=True))
            specs.append(speech_spec(noise, f"{name}-click-l{-level}-hiss20", "click", origin, level,
                                     lead=0, with_click=True, bed="hiss", snr=20))
        for level in TAIL_LEVELS:
            specs.append(speech_spec(noise, f"{name}-tail-l{-level}-silence", "long-tail", origin, level,
                                     tail=TAIL, bed="silence"))
            specs.append(speech_spec(noise, f"{name}-tail-l{-level}-hiss", "long-tail", origin, level,
                                     tail=TAIL, bed="hiss", noise_db=-60.0))
        for level in BACKGROUND_LEVELS:
            specs.append(speech_spec(noise, f"{name}-background-l{-level}", "background", origin, level,
                                     bed="hiss", noise_db=-70.0, should_type=False))
    return specs


def noise_specs(noise, cue):
    """Clips with nothing to type."""
    specs = []

    def only(name, kind, seconds, build, level=None):
        specs.append(spec(f"noise-{name}", "noise", int(seconds * RATE), build, noise=kind, level=level,
                          should_type=False))

    def bed(name, kind, seconds, level):
        only(name, kind, seconds, lambda: noise.bed(kind, int(seconds * RATE), name, level), level=level)

    bed("silence-5s", "silence", 5, None)
    bed("silence-40s", "silence", 40, None)
    bed("hiss-40s", "hiss", 40, -60)
    for level in (-45, -55, -65):
        for index in range(2):
            bed(f"hiss-{-level}-{index}", "hiss", 5, level)
    for level in (-40, -50, -60):
        bed(f"hum-{-level}", "hum", 5, level)

    def events(name, kind, peak, times, piece):
        def build():
            rng = random.Random(f"{noise.seed}:{name}")
            samples = noise.bed("hiss", 5 * RATE, name, -70)
            for at in times(rng):
                add(samples, piece(rng, peak), int(at * RATE))
            return samples

        only(name, kind, 5, build)

    for index in range(3):
        events(f"clicks-{index}", "clicks", 0.7, lambda rng: [rng.uniform(0.2, 4.5) for _ in range(3)],
               lambda rng, peak: burst(rng, 0.008, peak))
        events(f"typing-{index}", "typing", 0.15, lambda rng: [i * 0.16 + rng.uniform(0, 0.08) for i in range(28)],
               lambda rng, peak: burst(rng, 0.004, peak * rng.uniform(0.4, 1.0)))
    for label, peak in (("loud", 0.3), ("soft", 0.02)):
        for index in range(2):
            events(f"cough-{label}-{index}", "cough", peak, lambda rng: (1.2, 1.55),
                   lambda rng, peak: burst(rng, rng.uniform(0.15, 0.3), peak))

    # At the app's 0.5 playback volume, which is the most the mic could hear, and 20 dB under that.
    for name, level, gain in (("cue-full", None, 0.5), ("cue-leak", None, 0.05), ("cue-leak-hiss", -55, 0.05)):
        def build(name=name, level=level, gain=gain):
            samples = noise.bed("silence" if level is None else "hiss", 4 * RATE, name, level)
            add(samples, [value * gain for value in cue], int(0.02 * RATE))
            return samples

        only(name, "cue", 4, build, level=level)
    return specs


def load_cue(path, scratch):
    """The app's start cue, which the mic hears at the start of a take. A short tone when the file isn't there."""
    if path.is_file():
        return load_audio(path, scratch)
    print(f"no start cue at {path}, using a tone", file=sys.stderr)
    count = RATE // 8
    return [0.2 * math.sin(2 * math.pi * 1000 * i / RATE) * math.exp(-4 * i / count) for i in range(count)]


def write(path, samples):
    """Writes the clip and returns what the file holds, as -1...1 samples."""
    data = array.array("h", (max(-32768, min(32767, round(value * FULL))) for value in samples))
    ordered = data[:]
    if sys.byteorder == "big":
        ordered.byteswap()
    with wave.open(str(path), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(RATE)
        audio.writeframes(ordered.tobytes())
    return [value / FULL for value in data]


def rounded(value):
    return None if value is None else round(value, 2)


def build(out, sources, seed, cue, special_count=3, max_bytes=MAX_BYTES):
    """Writes every clip and the manifest. Stops before writing anything when the clips would pass `max_bytes`."""
    noise = Noise(seed)
    taken = {}
    special = []
    for origin in sources:
        taken[origin["group"]] = taken.get(origin["group"], 0) + 1
        if taken[origin["group"]] <= special_count:
            special.append(origin)
    specs = speech_specs(noise, sources, special) + noise_specs(noise, cue)
    size = sum(44 + 2 * length for _, length, _ in specs)
    if size > max_bytes:
        raise SystemExit(f"{len(specs)} clips would take {size / 1e6:.0f} MB, over the {max_bytes / 1e6:.0f} MB limit")
    out.mkdir(parents=True, exist_ok=True)
    clips = []
    for meta, length, make in specs:
        samples = write(out / meta["file"], make())
        assert len(samples) == length, meta["file"]
        levels = frame_levels(samples)
        meta.update(
            seconds=round(length / RATE, 3),
            peak_dbfs=rounded(dbfs(max(map(abs, samples)))),
            loudest_frame_dbfs=rounded(dbfs(max(levels))),
            p90_frame_dbfs=rounded(dbfs(p90(levels))),
            noise_rms_dbfs=rounded(meta["noise_rms_dbfs"]),
        )
        clips.append(meta)
    manifest = {"version": 1, "seed": seed, "sample_rate": RATE, "clips": clips}
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1), encoding="utf-8")
    return manifest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", type=Path, default=ROOT / "bench-cache" / "quiet-eval")
    parser.add_argument("--source", type=Path, action="append", help="folder of clips with .txt files")
    parser.add_argument("--seed", type=int, default=7)
    parser.add_argument("--no-say", action="store_true")
    parser.add_argument("--max-seconds", type=float, default=30, help="skip longer source clips")
    parser.add_argument("--special-sources", type=int, default=3,
                        help="sources per group used for the click, long tail and background clips")
    parser.add_argument("--cue", type=Path,
                        default=ROOT / "Sources/MouthtypeMac/Resources/Sounds/Click/start.wav")
    args = parser.parse_args(argv)

    folders = args.source
    if folders is None:
        default = ROOT / "bench-cache" / "corpus"
        folders = [default] if default.is_dir() else []
    with tempfile.TemporaryDirectory() as tmp:
        scratch = Path(tmp)
        sources = [item for folder in folders for item in folder_sources(folder, scratch, args.max_seconds)]
        if not any(item["group"] == "real" for item in sources):
            print("WARNING: no real recordings (real-*) found, every speech clip is synthetic", file=sys.stderr)
        if not args.no_say:
            sources += say_sources(scratch)
        if not sources:
            raise SystemExit("No speech sources")
        cue = load_cue(args.cue, scratch)
        manifest = build(args.out, sources, args.seed, cue, special_count=args.special_sources)
    counts = {}
    for clip in manifest["clips"]:
        counts[clip["case"]] = counts.get(clip["case"], 0) + 1
    real = sum(1 for item in sources if item["group"] == "real")
    total = sum((args.out / clip["file"]).stat().st_size for clip in manifest["clips"])
    print(f"{len(manifest['clips'])} clips from {len(sources)} sources ({real} real), {total / 1e6:.0f} MB in {args.out}")
    print(", ".join(f"{case} {count}" for case, count in sorted(counts.items())))


if __name__ == "__main__":
    main()
