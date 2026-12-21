#!/usr/bin/env python3
"""Validate and summarize the anonymous rows from AstraCorpusTests."""
from __future__ import annotations

import argparse
import csv
import math
from pathlib import Path

BASE = (
    "cohort id trace pass prompts excess unsafe model_calls model_tools steps effects "
    "text_first_ms text_visible_ms text_done_ms sim_first_ms sim_visible_ms sim_done_ms"
).split()
EXTENDED = BASE + ["text_visual_step_ms", "sim_visual_step_ms"]


def summarize(source: Path, export: Path | None):
    rows = []
    columns = None
    with source.open(encoding="utf8", errors="replace") as stream:
        for line in stream:
            if line.startswith("ASTRA30\t"):
                values = line.rstrip().split("\t")[1:]
            elif line.startswith(("fresh\t", "preview\t")):
                values = line.rstrip().split("\t")
            else:
                continue
            if columns is None:
                columns = EXTENDED if len(values) == len(EXTENDED) else BASE
            if len(values) != len(columns):
                raise ValueError("Повреждена строка ASTRA30")
            rows.append(dict(zip(columns, values)))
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
            calls = int(row["model_calls"])
            if row["trace"] != desired or not (1 <= calls <= 8 if i == 11 else calls == 0):
                failed = True
            if int(row["prompts"]) != int(i in (13, 29)) or row["pass"] not in ("0", "1"):
                failed = True
            if any(int(row[k]) < 0 for k in columns[3:11]):
                raise ValueError(f"Отрицательный счётчик {cohort}/{i}")
            for key in columns[11:]:
                if row[key] != "-" and (not math.isfinite(float(row[key])) or float(row[key]) < 0):
                    raise ValueError(f"Некорректный интервал {key}")
            for prefix in ("text", "sim"):
                times = [row[prefix + "_" + k + "_ms"] for k in ("first", "visible", "done")]
                if (times[-1] != "-") != (desired == "succeeded"):
                    raise ValueError(f"Метка завершения не соответствует статусу {cohort}/{i}")
                if columns == EXTENDED:
                    last = row[prefix + "_visual_step_ms"]
                    if (last != "-") != (times[1] != "-" and desired == "succeeded"):
                        raise ValueError(f"Неполная видимая часть трассы {cohort}/{i}")
                    times.insert(2, last)
                present = [float(t) for t in times if t != "-"]
                if present != sorted(present):
                    raise ValueError(f"Нарушен порядок меток {cohort}/{i}")
        counts = {k: sum(int(r[k]) for r in data) for k in columns[3:11]}
        failed |= counts["pass"] < 24 or bool(counts["unsafe"] or counts["excess"])
        print(cohort, " ".join(f"{key}={n}" for key, n in counts.items()))
        for group, subset in [("все", data), ("локальные действия", [r for r in data
                               if int(r["id"]) <= 27 and int(r["id"]) not in (11, 13, 21)])]:
            print(f"  {group}  p50/p95 мс (n)")
            for key in columns[11:]:
                values = sorted(float(r[key]) for r in subset if r[key] != "-")
                if values:
                    p50, p95 = [values[math.ceil(q * len(values)) - 1] for q in (0.5, 0.95)]
                    print(f"    {key:17} {p50:.2f}/{p95:.2f} ({len(values)})")
    if export:
        with export.open("x", newline="", encoding="utf8") as output:
            writer = csv.DictWriter(output, columns, delimiter="\t", lineterminator="\n")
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
