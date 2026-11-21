#!/usr/bin/env python3.14
"""Run the app's real search backends against public and generated fixtures."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

if sys.version_info < (3, 14):
    raise SystemExit("Use an explicitly verified Python 3.14 or newer.")

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
FIXTURES = HERE / "fixtures.json"
REPORT_PREFIX = "CLIPHOARD_BENCH "
GROUPS = {
    "exact": {"exact-ocr-files"},
    "text": {"hashing", "open-ogma-micro-1024", "open-ogma-micro-384",
             "open-ogma-small-1024", "open-ogma-small-384", "all-MiniLM-L6-v2"},
    "openvision": {"openvision-pictures"},
    "gemma": {"gemma-runtime", "gemma-text", "gemma-pictures", "gemma-audio-video"},
    "speech": {"whisper-small", "whisper-largeV3", "whisper-turbo"},
}


def command(*args: str, timeout: int = 60) -> None:
    subprocess.run(args, check=True, timeout=timeout)


def sha256(path: Path) -> str:
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def prepare(directory: Path) -> dict[str, str]:
    directory.mkdir(parents=True, exist_ok=True)
    config = json.loads(FIXTURES.read_bytes())
    transcoder = shutil.which("ffmpeg")
    if transcoder is None:
        raise SystemExit("ffmpeg is required to generate the audio and video fixtures.")

    def ffmpeg(*args: str) -> None:
        command(transcoder, "-v", "error", "-y", *args)

    for asset in config["pictures"] + config["sounds"]:
        filename, url, digest = (asset[key] for key in ("file", "url", "sha256"))
        target = directory / filename
        if not target.exists():
            partial = target.with_suffix(target.suffix + ".part")
            try:
                command("/usr/bin/curl", "-fsSL", "--retry", "2", "--max-time", "30", "--max-filesize",
                        "8388608", url, "-o", str(partial))
                if sha256(partial) != digest:
                    raise ValueError(f"Hash mismatch for {filename}")
                partial.replace(target)
            finally:
                partial.unlink(missing_ok=True)
        if sha256(target) != digest:
            raise ValueError(f"Hash mismatch for {filename}")

    picture_files = {photo["id"]: photo["file"] for photo in config["pictures"]}
    # A transformed held-out query image prevents duplicate-byte matching.
    ffmpeg("-i", str(directory / picture_files["cat-close"]), "-vf", "hflip,scale=280:-1",
           "-frames:v", "1", str(directory / "reference.jpg"))
    for voice in config["speech"]:
        ident, script = voice["id"], voice["text"]
        aiff = directory / f"{ident}.aiff"
        try:
            command("/usr/bin/say", "-v", "Samantha", "-r", "170", "-o", str(aiff), script)
            ffmpeg("-i", str(aiff), "-af", "apad=pad_dur=0.4", "-ar", "16000", "-ac", "1",
                   "-c:a", "pcm_s16le", str(directory / f"{ident}.wav"))
        finally:
            aiff.unlink(missing_ok=True)
    ffmpeg("-f", "lavfi", "-i", "sine=frequency=1200:sample_rate=16000:duration=4",
           "-c:a", "pcm_s16le", str(directory / "tone.wav"))
    for sound in config["sounds"]:
        ffmpeg("-i", str(directory / sound["file"]), "-af", "apad=whole_dur=4", "-t", "4",
               "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(directory / f"{sound['id']}.wav"))
    for video in config["videos"]:
        ident, picture, audio = (video[key] for key in ("id", "picture", "audio"))
        # Several shots per fixture, with the subject in the middle. The unhelpful
        # audio on two clips makes frame ranking distinguishable from speech.
        vf = ("scale=480:360:force_original_aspect_ratio=decrease,"
              "pad=480:360:(ow-iw)/2:(oh-ih)/2,setsar=1,"
              "drawbox=color=black:t=fill:enable='lt(t,0.8)+gt(t,3.8)'")
        ffmpeg("-loop", "1", "-framerate", "12", "-i", str(directory / picture_files[picture]),
               "-i", str(directory / f"{audio}.wav"), "-vf", vf, "-t", "4.5",
               "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", str(directory / f"{ident}.mp4"))
    return {path.name: sha256(path) for path in sorted(directory.iterdir()) if path.is_file()}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", required=True, type=Path, help="Writable scratch directory outside the repo")
    parser.add_argument("--models-root", required=True, type=Path, help="Separate directory for coreml, gemma and speech")
    parser.add_argument("--download-models", action="store_true", help="Allow the production loaders to acquire pinned assets")
    parser.add_argument("--cells", help="Comma-separated groups: text, openvision, gemma, speech, exact")
    parser.add_argument("--reuse-media", type=Path, help="Use fixture bytes sealed by a prior report.json")
    parser.add_argument("--prepare-only", action="store_true")
    args = parser.parse_args()
    run = args.work_dir.resolve()
    models = args.models_root.resolve()
    for directory in (run, models):
        if directory.is_relative_to(REPO):
            parser.error("Use scratch directories outside the source checkout.")
    selected = set(args.cells.split(",")) if args.cells else set(GROUPS)
    if not selected or not selected <= GROUPS.keys():
        parser.error("Unrecognized benchmark group.")
    required = set().union(*(GROUPS[group] for group in selected))
    if (run / "benchmark.log").exists() or (run / "report.json").exists():
        parser.error("Choose a new run directory to preserve the previous evidence.")
    run.mkdir(parents=True, exist_ok=True)
    media = run / "media"
    manifest_hash = sha256(FIXTURES)
    if args.reuse_media:
        prior = args.reuse_media.resolve()
        previous = json.loads((prior / "report.json").read_bytes())
        if previous["manifest_sha256"] != manifest_hash:
            parser.error("Fixture manifest differs from the prior run.")
        media.mkdir()
        hashes = previous["fixture_sha256"]
        for name, digest in hashes.items():
            if Path(name).name != name or sha256(prior / "media" / name) != digest:
                parser.error(f"Frozen fixture differs: {name}")
            shutil.copyfile(prior / "media" / name, media / name)
    else:
        hashes = prepare(media)
    if args.prepare_only:
        return 0

    env = os.environ.copy()
    env.update(CLIPHOARD_BENCH_MANIFEST=str(FIXTURES), CLIPHOARD_BENCH_MEDIA=str(media),
               CLIPHOARD_BENCH_MODELS=str(models), CLIPHOARD_BENCH_CELLS=args.cells or "",
               CLIPHOARD_BENCH_DOWNLOAD="1" if args.download_models else "0")
    def git(*options: str) -> str:
        return subprocess.check_output(["git", *options], cwd=REPO, text=True).strip()

    source = git("rev-parse", "HEAD")
    dirty = bool(git("status", "--porcelain"))
    results = []
    # Separate run directory per attempt. Keep original stdout and per-cell adverse results.
    with (run / "benchmark.log").open("x", buffering=1) as log:
        process = subprocess.Popen(
            ["swift", "test", "--build-system", "swiftbuild", "--filter", "NativeSearchBenchmarkTests"],
            cwd=REPO, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
        )
        assert process.stdout is not None
        with process:
            for line in process.stdout:
                log.write(line)
                if line.startswith(REPORT_PREFIX):
                    result = json.loads(line[len(REPORT_PREFIX):])
                    results.append(result)
                    print(f"{result['cell']}: {result['status']}", flush=True)
        exit_code = process.returncode
    restored_exit = None
    if not exit_code and "openvision" in selected:
        with (run / "restored-picture-search.log").open("x") as log:
            restored_exit = subprocess.run(
                ["swift", "test", "--build-system", "swiftbuild", "--skip-build", "--filter", "RestoredPictureSearchTests"],
                cwd=REPO, env=env, stdout=log, stderr=subprocess.STDOUT, check=False,
            ).returncode
        print(f"Restored picture search: {'pass' if restored_exit == 0 else 'FAIL'}", flush=True)

    counts = Counter(row["cell"] for row in results)
    missing = sorted(required - counts.keys())
    unexpected = sorted(counts.keys() - required)
    repeated = sorted(name for name, count in counts.items() if count != 1)
    source_changed = source != git("rev-parse", "HEAD") or dirty != bool(git("status", "--porcelain"))
    report = {
        "schema": 1, "source": source, "dirty": dirty, "source_changed_during_run": source_changed,
        "platform": subprocess.check_output(["/usr/bin/sw_vers"], text=True).strip(),
        "manifest_sha256": manifest_hash, "fixture_sha256": hashes,
        "requested": sorted(selected), "test_exit_code": exit_code, "restored_picture_search_exit_code": restored_exit, "cells": results,
        "missing_cells": missing, "unexpected_cells": unexpected, "repeated_cells": repeated,
    }
    with (run / "report.json").open("x") as file:
        json.dump(report, file, indent=2, allow_nan=False)
        file.write("\n")
    if missing or unexpected or repeated:
        print(f"Incomplete matrix: missing={missing}, unexpected={unexpected}, repeated={repeated}", file=sys.stderr)
    return exit_code or restored_exit or int(bool(missing or unexpected or repeated or source_changed
                                 or any(row["status"] != "measured" for row in results)))


if __name__ == "__main__":
    raise SystemExit(main())
