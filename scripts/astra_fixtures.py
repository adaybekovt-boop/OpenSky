#!/usr/bin/env python3
"""Check the two frozen inputs and optionally validate offline Phase5 output."""
import argparse
import csv
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "bench_results/astra"
EXTRA = "Открой в новой вкладке https://example.org/atlas?q=aurora | open_url"


def check(ok, message):
    if not ok:
        raise SystemExit(message)


def frozen(path, digest):
    data = path.read_bytes()
    check(hashlib.sha256(data).hexdigest() == digest, f"Изменился исходный набор {path.name}")
    return [line.strip() for line in data.decode().splitlines() if line.strip() and not line.lstrip().startswith("#")]


def validate_report(path, expectations):
    with path.open(encoding="utf8", newline="") as stream:
        rows = list(csv.DictReader(stream, delimiter="\t"))
    check(len(rows) == 200, "Нужны две полные серии по 99+1")
    for mode in ("router_all", "router_simple"):
        series = [r for r in rows if r["mode"] == mode]
        check([(r["id"], r["expected"]) for r in series] == list(expectations.items()), f"{mode} нарушил порядок или ожидания")
        for r in series:
            item = f'{mode}/{r["id"]}'
            check(r["outcome"] == "unmeasured" and r["status"] in ("miss", "routed"), f"Не офлайн-план {item}")
            check(all(r[k] == "0" for k in ("attempts", "retries", "switches", "model_calls")), f"Вызов модели {item}")
            check(r["legacy_strict"] <= r["legacy_soft"], f"Некорректный исторический зачёт {item}")
            if r["audited"] == "1":
                expected_policy = "review" if "ask_confirmation" in r["expected"].split("+") else "allow"
                check(r["status"] == "routed" and r["tool"] == r["args"] == "1" and r["policy"] == expected_policy,
                      f"Зачёт без проверки аргументов и риска {item}")
        print(f'{mode} за 99 строк — строгая {sum(int(r["legacy_strict"]) for r in series[:-1])}, '
              f'после проверки {sum(int(r["audited"]) for r in series[:-1])}, отдельно H {series[-1]["audited"]}/1')


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--held-out", type=Path, help="Создать файл ровно с одной дополнительной строкой")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    thirty = frozen(RESULTS / "ru30.tsv", "59eb0e8656c7ec03d61cf952dfefcc1000b741e651b4527d6edd1dbdc22bf401")
    check(len(thirty) == 31, "Нужны 30 команд и заголовок")
    originals = frozen(ROOT / "docs/phase5_unknown_100.txt", "6bc5339e83152983bd44667799d7910de9d82087fc067ba82001dfebc148ae5d")
    check(len(originals) == 99 and EXTRA not in originals, "Нужны 99 исходных строк и отдельная H")
    expected = {str(i): line.split(" | ")[1] for i, line in enumerate(originals, 1)}
    expected["H"] = EXTRA.split(" | ")[1]
    rules = (RESULTS / "phase5_args.tsv").read_text(encoding="utf8").splitlines()
    ids = [row.split("\t")[0] for row in rules if row and not row.startswith("#")]
    check(ids == list(expected), "Проверьте номера и порядок строк в таблице аргументов")
    print("Проверены 30 команд, 99 исходных строк Phase5 и отдельная H.")
    if args.held_out:
        with args.held_out.open("x", encoding="utf8") as held:
            held.write(EXTRA + "\n")
    if args.report:
        validate_report(args.report, expected)
