#!/usr/bin/env python3
"""Read-only benchmark of SkyDriveBench's library-check parser (no action execution)."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
P = argparse.ArgumentParser(description=__doc__)
P.add_argument("binary", type=Path, help="Release SkyDriveBench binary built from this source or verified separately")
P.add_argument("--repeat", type=int, default=3, choices=range(1, 11), metavar="1..10")
args = P.parse_args()
binary = args.binary.expanduser().resolve(strict=True)
fixture = ROOT / "bench_results" / "review_gpt_phrases_120.txt"
expected_n = sum(bool(s.strip()) and not s.lstrip().startswith("#") for s in fixture.read_text().splitlines())
env = dict(os.environ, SKYDRIVE_COMMANDS_DIR=str(ROOT / "Commands"))
for n in range(1, args.repeat + 1):
    p = subprocess.run([str(binary), "library-check", "--route", "--time", "--phrases", str(fixture)],
                       cwd=ROOT, env=env, text=True, capture_output=True, timeout=90, check=True)
    lines = p.stdout.splitlines()
    stats = next((s for s in lines if s.startswith("Время router.route,")), "")
    checks = [s for s in lines if s.startswith(("✓ «", "✗ «"))]
    if (len(checks) != expected_n or not re.search(r"\bn=" + str(expected_n) + r"$", stats)
            or "Ошибок схемы: 0" not in lines):
        sys.exit("No valid route-only sample (unsupported binary, wrong corpus, or library schema error).")
    # The stock corpus has no expected ids. A non-nil plan here is not a correct or executed command.
    missing = sum(s.split(" → ", 1)[-1] == "—" for s in checks)
    print(f"{n}: {stats}; planned={len(checks) - missing}; no_plan={missing}", flush=True)
