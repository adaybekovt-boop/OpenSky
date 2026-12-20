#!/usr/bin/env python3
"""Summarize local trace JSONL without printing phrases, paths or raw errors.
No Mac/GUI, no third-party dependencies. --self-test uses only synthetic data.
"""
import argparse
from collections import Counter, defaultdict
from itertools import product
import json
import math
import statistics
import sys

METRICS = {
    "speech_to_vad": ("speech_end", "vad_pause_end"),
    "vad_to_asr_start": ("vad_pause_end", "asr_started"),
    "asr_wall": ("asr_started", "text_ready"),
    "text_to_plan": ("text_ready", "plan_selected"),
    "text_to_dispatch": ("text_ready", "first_action"),
    "speech_to_dispatch": ("speech_end", "first_action"),
    "speech_to_first_os_effect": ("speech_end", "visible_result"),
    "speech_to_completion": ("speech_end", "completed"),
    "dispatch_to_first_os_effect": ("first_action", "visible_result"),
    "text_to_completion": ("text_ready", "completed")
}
EVIDENCE = {"ax_effect_notification", "workspace_target_active"}

def samples(rows):
    groups = defaultdict(lambda: defaultdict(list))
    totals = Counter()
    rejected = 0
    for row in rows:
        try:
            if not isinstance(row, dict) or not isinstance(row["events"], list):
                raise ValueError
            schema = row.get("latencySchemaVersion", 1)
            if type(schema) is not int or schema not in (1, 2): raise ValueError
            status = row["status"]
            if status not in {"succeeded", "failed", "cancelled", "requires_confirmation", "running"}:
                raise ValueError
            events = {}
            for ev in row["events"]:
                stage, x = ev["stage"], ev["offsetMs"]
                if not isinstance(stage, str) or type(x) not in {int, float} or not math.isfinite(x) or x < 0:
                    raise ValueError
                detail = ev.get("detail")
                if detail is not None and not isinstance(detail, str): raise ValueError
                events.setdefault(stage, (x, detail))
        except (KeyError, TypeError, ValueError, OverflowError):
            rejected += 1
            continue
        detail = events.get("speech_end", (None, None))[1]
        category = ("text" if "speech_end" not in events else "live_capture" if detail == "last_speech_sample/capture_callback" else "estimated/replay")
        key = (category, status, schema)
        totals[key] += 1
        for metric, (left, right) in METRICS.items():
            if left not in events or right not in events: continue
            # Old logs often mark visual at plan completion; don't mix with verified v2 effects.
            if right == "visible_result" and events[right][1] not in EVIDENCE: continue
            # An approval prompt may produce a legacy .completed mark, without the action completing.
            if right == "completed" and status != "succeeded": continue
            diff = events[right][0] - events[left][0]
            if diff >= 0: groups[key][metric].append(diff)
    return groups, totals, rejected

def summary(xs):
    if not xs: return None
    seq = sorted(xs)
    return dict(n=len(xs), p50_ms=round(statistics.median(seq), 3), p95_ms=round(seq[math.ceil(len(seq)*.95)-1], 3))

def selftest():
    # Independent queue, ASR, first verified effect and tail delays: the tail
    # must not move dispatch/effect; queue time must appear in the live metrics.
    for queue, decode, effect, tail in product([0, 65], [12, 90], [0, 25], [0, 300]):
        vad = 450; start = vad + queue; text = start + decode
        act = text + 4; vis = act + effect; end = vis + tail
        pairs=[("speech_end", 0, "last_speech_sample/capture_callback"), ("vad_pause_end",vad,None),
               ("asr_started",start,None),("text_ready",text,None),("first_action",act,None),
               ("visible_result",vis,"workspace_target_active"),("completed",end,None)]
        row={"status":"succeeded","latencySchemaVersion":2,"events":[dict(stage=s,offsetMs=t,detail=d) for s,t,d in pairs]}
        g,n,b=samples([row]); k=("live_capture","succeeded",2); assert n[k]==1 and b==0
        assert g[k]["speech_to_dispatch"]==[act] and g[k]["speech_to_first_os_effect"]==[vis]
        assert g[k]["speech_to_completion"]==[end] and g[k]["asr_wall"]==[decode]
        assert g[k]["vad_to_asr_start"]==[queue]
        for alteration in ["missing","legacy","approved_only","bad"]:
            revised=dict(row); evs=[dict(ev) for ev in row["events"]]; revised["events"]=evs
            if alteration=="missing": del evs[-2]
            if alteration=="legacy": evs[-2]["detail"]="command finished"
            if alteration=="approved_only": revised["status"]="requires_confirmation"
            if alteration=="bad": evs[0]["offsetMs"]=float("nan")
            gr,nt,br=samples([revised])
            if alteration in {"missing","legacy"}: assert not gr[k].get("speech_to_first_os_effect")
            if alteration=="approved_only": assert not gr[("live_capture","requires_confirmation",2)].get("speech_to_completion")
            if alteration=="bad": assert br==1 and not nt
    assert summary([1,2,3,4])==dict(n=4,p50_ms=2.5,p95_ms=4)
    print("PASS: 16 synthetic timing combinations + 64 missing/legacy/invalid/confirmation variants; no hardware timings measured.")

def main():
    p=argparse.ArgumentParser(description=__doc__)
    g=p.add_mutually_exclusive_group(required=True)
    g.add_argument("--self-test",action="store_true")
    g.add_argument("jsonl",nargs="?")
    a=p.parse_args()
    if a.self_test: selftest(); return
    invalid_lines=0
    def read(file):
        nonlocal invalid_lines
        for line in file:
            try: yield json.loads(line)
            except (ValueError, RecursionError): invalid_lines+=1
    with open(a.jsonl, encoding="utf-8") as f: groups, totals, rejected=samples(read(f))
    report={"invalid_records":invalid_lines+rejected,"groups":[]}
    for key in sorted(totals):
        report["groups"].append({"input":key[0],"status":key[1],"schema":key[2],"n":totals[key],
            "metrics":{name:summary(groups[key].get(name, [])) for name in METRICS}})
    json.dump(report,sys.stdout,indent=2,ensure_ascii=False);print()

if __name__=="__main__": main()
