#!/usr/bin/env bash
set -euo pipefail

test "$(uname -m)" = arm64
source ThirdParty/tinyasr/PINNED.env
export TINYASR_COMMIT
smoke_dir="$(mktemp -d "${RUNNER_TEMP}/tinyasr-smoke.XXXXXXXX")"
export smoke_dir

python3 - <<'PY'
import gzip
import hashlib
import json
import os
from pathlib import Path
import subprocess


def verify(data, expected_size, expected_hash):
    if len(data) != expected_size or hashlib.sha256(data).hexdigest() != expected_hash:
        raise SystemExit("tinyASR smoke asset does not match its pinned size and SHA-256")


manifest = json.loads(Path("InterviewHelperApp/Resources/TinyASRModelManifest.json").read_text())
directory = Path(os.environ["smoke_dir"])
expected_roles = {"model_pack": "INTERVIEW_HELPER_TINYASR_MODEL_PATH",
                  "vad": "INTERVIEW_HELPER_TINYASR_VAD_PATH"}
variables = {}
for asset in manifest["assets"]:
    if asset["providerCompatibilityRevision"] != os.environ["TINYASR_COMMIT"]:
        raise SystemExit("tinyASR manifest/runtime revision mismatch")
    variable = expected_roles.pop(asset["role"])
    archive = directory / (asset["id"] + ".gz")
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                    "--retry", "3", "--max-time", "180", "--max-filesize",
                    str(asset["downloadBytes"]), "--output", str(archive), asset["url"]], check=True)
    verify(archive.read_bytes(), asset["downloadBytes"], asset["sha256"])

    (expected,) = asset["expectedFiles"]
    with gzip.open(archive, "rb") as stream:
        data = stream.read(expected["exactBytes"] + 1)
    verify(data, expected["exactBytes"], expected["sha256"])
    path = directory / expected["relativePath"]
    path.write_bytes(data)
    variables[variable] = path

if expected_roles:
    raise SystemExit("tinyASR manifest is missing smoke assets")
with open(os.environ["GITHUB_ENV"], "a") as environment:
    for key, value in variables.items():
        print(f"{key}={value}", file=environment)
PY

# Generate a fictional, local Japanese speech fixture on the arm64 runner.
say -v Kyoko -r 145 -o "${smoke_dir}/question.aiff" "あなたの志望動機を教えてください。"
afconvert -f WAVE -d LEI16@16000 -c 1 "${smoke_dir}/question.aiff" "${smoke_dir}/question.wav"
test -s "${smoke_dir}/question.wav"
echo "INTERVIEW_HELPER_TINYASR_FIXTURE=${smoke_dir}/question.wav" >> "$GITHUB_ENV"
