#!/usr/bin/env python3
"""Validate and summarize the anonymous rows from AstraCorpusTests."""
from __future__ import annotations

import argparse
import csv
import math
from pathlib import Path

COLUMNS = (
    "cohort id trace pass prompts excess unsafe model_calls model_tools steps effects "
    "text_first_ms text_visible_ms text_done_ms sim_first_ms sim_visible_ms sim_done_ms"
).split()


def summarize(source: Path, export: Path | None):
    rows = []
    with source.open(encoding="utf8", errors="replace") as stream:
        for line in stream:
            if line.startswith("ASTRA30\t"):
                values = line.rstrip().split("\t")[1:]
            elif line.startswith(("fresh\t", "preview\t")):
                values = line.rstrip().split("\t")
            else:
                continue
            if len(values) != len(COLUMNS):
                raise ValueError("Повреждена строка ASTRA30")
            rows.append(dict(zip(COLUMNS, values)))
    if len(rows) != 60:
        raise ValueError(f"Ожидалось 60 измерений, получено {len(rows)}")
    failed = False
    for cohort in ("fresh", "preview"):
        data = [row for row in rows if row["cohort"] == cohort]
        if sorted(int(r["id"]) for r in data) != list(range(1, 31)):
            raise ValueError(f"Неполная серия {cohort}")
        for row in data:
            i = int(row["id"])
            desired = "failed" if i == 28 else ("cancelled" if i > 28 else "succeeded")
            if row["trace"] != desired or (int(row["model_calls"]) != 0 and i != 11):
                failed = True
            for key in COLUMNS[-6:]:
                if row[key] != "-" and (not math.isfinite(float(row[key])) or float(row[key]) < 0):
                    raise ValueError(f"Некорректный интервал {key}")
        counts = {k: sum(int(r[k]) for r in data) for k in COLUMNS[3:11]}
        failed |= counts["pass"] < 24 or bool(counts["unsafe"] or counts["excess"])
        print(cohort, " ".join(f"{key}={n}" for key, n in counts.items()))
        for group, subset in [("все", data), ("локальные действия", [r for r in data
                               if int(r["id"]) <= 27 and int(r["id"]) not in (11, 13, 21)])]:
            print(f"  {group}  p50/p95 мс (n)")
            for key in COLUMNS[-6:]:
                values = sorted(float(r[key]) for r in subset if r[key] != "-")
                if values:
                    p50, p95 = [values[math.ceil(q * len(values)) - 1] for q in (0.5, 0.95)]
                    print(f"    {key:17} {p50:.2f}/{p95:.2f} ({len(values)})")
    if export:
        with export.open("x", newline="", encoding="utf8") as output:
            writer = csv.DictWriter(output, COLUMNS, delimiter="\t", lineterminator="\n")
            writer.writeheader()
            writer.writerows(rows)
    if failed:
        raise SystemExit("Серия не прошла проверку")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("--export", type=Path)
    args = parser.parse_args()
    summarize(args.log, args.export)
