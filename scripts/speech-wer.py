"""Run the same synthetic speech through two builds and reject an increase in word errors."""
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ENGINES = ("parakeet-tdt-v3", "whisper-large-v3-turbo")


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def scores(directory, version):
    wer = runpy.run_path(str(ROOT / "scripts/boost-eval-report.py"))["wer"]
    boost = read(directory / f"{version}-boost.json")
    clips = read(directory / "boost/manifest.json")["clips"]
    if boost["manifest"]["clips"] != clips:
        raise ValueError("Boost results do not match the generated clips")
    runs = {row["label"]: row["texts"] for row in boost["runs"]}
    result = {}
    for label in ("baseline", "names-targets", "names-targets-plus-distractors-50",
                  "plain-distractors-10", "plain-distractors-50", "plain-distractors-200"):
        subset = [c for c in clips if label == "baseline" or label.startswith(c["group"] + "-")]
        if not subset or set(runs[label]) != {c["file"] for c in subset}:
            raise ValueError(f"Incomplete boost pass: {label}")
        result[label] = wer(subset, runs[label])

    manifest = read(directory / "all/manifest.json")
    expected = {row["id"]: row["raw"] for path in (ROOT / "Tests/Fixtures/multilingual").glob("*.json")
                for row in read(path)}
    if not expected or len(manifest) != len(expected) or {row["id"]: row["text"] for row in manifest} != expected:
        raise ValueError("Incomplete multilingual corpus. Check the installed say voices.")
    for engine in ENGINES:
        output = read(directory / f"{version}-{engine}-all.json")
        clips = output["clips"]
        if output.get("error") or output["engineID"] != engine:
            raise ValueError(f"{engine} failed: {output.get('error')}")
        if len(clips) != len(expected) or {c["name"]: c["reference"] for c in clips} != expected:
            raise ValueError(f"{engine} did not transcribe the complete corpus")
        result[engine] = 100 * sum(c["edits"] for c in clips) / sum(c["referenceWords"] for c in clips)
    return result


def compare(before, after):
    regressions = []
    for label, value in before.items():
        print(f"{label} WER: {value:.3f}% -> {after[label]:.3f}%")
        if after[label] > value:
            regressions.append(label)
    if regressions:
        raise ValueError("Word error rate increased for " + ", ".join(regressions))


def measure(directory, version, executable):
    subprocess.run([executable, "boost-eval", "--clips", directory / "boost", "--passes", "1",
                    "--out", directory / f"{version}-boost.json"], check=True)
    for engine in ENGINES:
        subprocess.run([executable, "engine-worker", engine, "--mode", "full", "--fixture-languages",
                        "--corpus", directory / "all", "--runs", "1", "--warmups", "0",
                        "--result", directory / f"{version}-{engine}-all.json"], check=True)
    return scores(directory, version)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        for script, folder in (("boost-eval-clips.py", "boost"), ("multilingual-clips.py", "all")):
            subprocess.run([sys.executable, "-I", ROOT / "scripts" / script, work / folder], check=True)
        compare(measure(work, "base", sys.argv[1]), measure(work, "new", sys.argv[2]))
