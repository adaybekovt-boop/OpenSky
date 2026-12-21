#!/usr/bin/env python3
"""Linux evidence for the literal ICU rules in LocalAppDialogue.swift.
No Swift router, OS state or executable application actions are simulated. JSONL mode shows *regex*
candidates/captures, not an end-to-end route. For actual native routes use SkyDriveBench dialogue-probe."""
import argparse
import ctypes as C
import ctypes.util
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Sources/SkyDriveCore/Router/LocalAppDialogue.swift"
PATTERNS = dict(re.findall(r'private static let (\w+) = rx\(#"(.*?)"#\)', SOURCE.read_text()))
SPEECH = ROOT / "Sources/SkyDriveCore/Audio/SpeechTextProcessor.swift"
pat = re.search(r'private static let restatedAbort = (?:SafeRegex\.make|try! NSRegularExpression)\(pattern: #"(.*?)"#', SPEECH.read_text())
if pat: PATTERNS["restatedAbort"] = pat.group(1)
libname = ctypes.util.find_library("icui18n")
if not libname:
    sys.exit("ICU i18n is required (Debian: libicu). No packages were installed.")
lib = C.CDLL(libname)
suffix = re.search(r"(?:\.so\.|\.)(\d+)", libname)
suffix = "_" + suffix.group(1) if suffix else ""
Char = C.c_uint16
P = C.c_void_p
I = C.c_int32
def func(n, result, args):
    f = getattr(lib, n + suffix)
    f.argtypes, f.restype = args, result
    return f

opn = func("uregex_open", P, [P, I, C.c_uint32, P, P])
cls = func("uregex_close", None, [P])
st = func("uregex_setText", None, [P, P, I, P])
find = func("uregex_find", C.c_int8, [P, I, P])
gc = func("uregex_groupCount", I, [P, P])
gs = func("uregex_start", I, [P, I, P])
ge = func("uregex_end", I, [P, I, P])
def utf(s):
    b = s.encode("utf-16-le")
    a = (Char * (len(b)//2+1)).from_buffer_copy(b + b'\0\0')
    return a, len(b)//2, b

def compile_regex(s):
    a,n,_ = utf(s)
    status = I(0)
    rx = opn(a,n,2,None,C.byref(status))  # UREGEX_CASE_INSENSITIVE
    if status.value > 0 or not rx:
        raise RuntimeError(f"ICU compile status {status.value}: {s}")
    return rx

rxs = {k: compile_regex(v) for k,v in PATTERNS.items()}
def captures(rx, s):
    a,n,b = utf(s)
    status = I(0)
    st(rx,a,n,C.byref(status))
    if status.value > 0: raise RuntimeError(status.value)
    if not find(rx,0,C.byref(status)): return None
    groups = []
    for i in range(gc(rx,C.byref(status))+1):
        start,end=gs(rx,i,C.byref(status)),ge(rx,i,C.byref(status))
        groups.append(b[2*start:2*end].decode("utf-16-le") if start >= 0 else "")
    if status.value > 0: raise RuntimeError(status.value)
    return groups

def candidates(s):
    text=s.strip(" \n\r\t.!?…")
    for name in ["politely","tailPolite"]:
        m=captures(rxs[name],text)
        if m: text=text[len(m[0]):] if name=="politely" else text[:-len(m[0])]
    return {k:g[1:] for k,r in rxs.items()
            if k not in {"politely","tailPolite"} and (g:=captures(r,text)) is not None}

# Captured target is part of the oracle: matching only the verb is not a pass.
POS = [
    ("Ой, отмена, ничего не запускай", "restatedAbort", []),
    ("Отбой, ничего не меняй!", "restatedAbort", []),
    ("Слушай, выведи мне, пожалуйста, Календарь на экран", "frontedTarget", ["выведи","Календарь","на экран"]),
    ("Пожалуйста, спрячь Safari на минутку", "qualifiedTime", ["Safari"]),
    ("Открой Почту или Календарь, без разницы", "ambiguous", ["Почту","Календарь"]),
    ("Закрой окно Finder, а не сам Finder", "scopeContrast", []),
    ("не мог бы ты показать мне Заметки?", "speakOpen", ["Заметки"]),
    ("Не могла бы ты мне вернуть Safari?", "speakOpen", ["Safari"]),
    ("Ну, выведи мне на экран «Заметки», пожалуйста!", "speakOpen", ["«Заметки»"]),
    ("Перейдём в Mail.", "speakOpen", ["Mail"]),
    ("Выведи на передний план Notes+", "speakOpen", ["Notes+"]),
    ("Слушай, убери с глаз Calculator", "speakHide", ["Calculator"]),
    ("could you hide the app Mail?", "speakHide", ["Mail"]),
    ("Telegram на задний план", "reverseHead", ["Telegram"]),
    ("Notes на экран", "reverseHead", ["Notes"]),
    ("Не открывай заметки", "negative", []),
    ("Только не запускай браузер", "negative", []),
    ("Don’t close Notes", "negative", []),
    ("Когда захочу, спрячь Safari", "condition", []),
    ("Если закончу, открой Mail", "condition", []),
    ("Как мне открыть Заметки?", "explain", ["Заметки"]),
    ("Как можно спрятать Калькулятор?", "explain", ["Калькулятор"]),
    ("ОтКрОй Notes или Safari?", "ambiguous", ["Notes","Safari"]),
    ("Hide Studio Blue or Studio Green?", "ambiguous", ["Studio Blue","Studio Green"]),
    ("Сначала выведи на экран Notes, а затем убери с глаз Safari", "splitSequence",
     ["выведи на экран Notes","убери с глаз Safari"]),
    ("What can you do offline?", "overview", []),
    ("Что ты умеешь без модели?", "overview", []),
    ("Какие есть команды для приложений?", "overview", []),
    ("Не мог бы открыть приложение Safari?", "indirect", ["открыть","Safari"]),
    ("Ты не могла бы мне скрыть программу Mail?", "indirect", ["скрыть","Mail"]),
    ("Открой приложение Заметки", "direct", ["Открой","Заметки"]),
    ("открой Safari, но не трогай Почту", "trailingNegative", []),
]
NEG = [
    ("найди фразу «не открывай Mail»","negative"),
    ("напечатай «открой Notes или Safari»","ambiguous"),
    ("не открывай окно","indirect"),
    ("как мне не открыть браузер?","explain"),
    ("текст 'если есть время, открой Safari'","condition"),
    ("открой приложение «или»","ambiguous"),
    ("история о том, как показать экран","speakOpen"),
    ("Найди «Ой, отмена, ничего не запускай»", "restatedAbort"),
    ("Ой, отмена, открой Safari", "restatedAbort"),
    ("Найди «спрячь Safari на минутку»", "qualifiedTime"),
    ("распечатай этот текст","direct"),
    ("не мог бы ты снять деньги","indirect"),
    ("Что ты умеешь без модели? Переведи деньги","overview"),
    ("выведи эту формулу на доску","speakOpen"),
    ("Скопируй слово «стоп»","negative"),
]
def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--stdin',action='store_true',help='show ICU candidates/captures for each input line (not a router)')
    args=parser.parse_args()
    if args.stdin:
        for l in sys.stdin: print(json.dumps({"input":l.rstrip("\n"),"icu":candidates(l.rstrip("\n"))},ensure_ascii=False))
    else:
        bad=[]
        for t,k,wanted in POS:
            if candidates(t).get(k) != wanted: bad.append((t,k,wanted,candidates(t)))
        for t,k in NEG:
            if k in candidates(t): bad.append((t,k,"no match",candidates(t)))
        for b in bad: print(b,file=sys.stderr)
        total=len(POS)+len(NEG)
        print(f"ICU {libname}: {len(rxs)} production regexes compiled; {total-len(bad)}/{total} grammar assertions passed (not a macOS router run).")
        if bad: sys.exit(1)
if __name__ == "__main__":
    try: main()
    finally:
        for r in rxs.values(): cls(r)
