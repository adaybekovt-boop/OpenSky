#!/usr/bin/env python3
"""Structural regression check, not a Swift interpreter, wall-clock benchmark or macOS test.
Compare one baseline checkout/ZIP against this tree. Only inspects known Swift call sites.
"""
from pathlib import Path
from zipfile import ZipFile
import argparse

ROOT=Path(__file__).resolve().parents[1]
P=argparse.ArgumentParser(description=__doc__)
P.add_argument('baseline',type=Path,help='unmodified c53a082b checkout or ZIP')
base=P.parse_args().baseline

def read(root, rel):
    rel='Sources/SkyDriveCore/'+rel
    if root.is_dir(): return (root/rel).read_text()
    with ZipFile(root) as z:
        names=[n for n in z.namelist() if n==rel or n.endswith('/'+rel)]
        if len(names)!=1: raise ValueError('No unique source path '+rel)
        return z.read(names[0]).decode()

def inspect(root):
    runtime=read(root,'Engine/SkyDriveRuntime.swift')
    engine=read(root,'Engine/ExecutionEngine.swift')
    running=runtime.split('public func run(command:',1)[1]
    off=running.split('guard let agent = modelAgent else {',1)[1].split('let snapshot =',1)[0]
    local=running.split('guard let agent = modelAgent else {',1)[0]
    assert 'router.route(command)' in local, 'unexpected local-lookup form: review manually'
    assert ('private func routeAndExecute(' in engine and
            'guard let plan = router.route(text)' in engine and
            engine.count('return await routeAndExecute(text: text, session: session, using: router)')==2)
    legacy=('engine.execute(text: command, using: router)' in off and 'engine.executeVoice(text: command,' in off)
    direct='engine.finishUnmatched(text: command, session: session)' in off
    assert legacy ^ direct, 'unexpected fallback: review manually'
    if direct:
        body=engine.split('func finishUnmatched(',1)[1].split('\n    }',1)[0]
        assert 'router' not in body and body.count('await persist(finished)')==1
    voice=read(root,'Audio/VoiceSessionController.swift').split('private func runInterimPass()',1)[1].split('private func finalizeUtterance(',1)[0]
    cached='previewMemo.preview(transcription.normalizedText, using: router.route)' in voice
    if cached:
        assert 'config.allowEarlyStart ? router.route(transcription.normalizedText)' in voice
        assert 'guard id == captureID, isListening, !Task.isCancelled' in voice
        memo=read(root,'Audio/LiveVoiceTiming.swift').split('struct InterimPreviewMemo',1)[1]
        assert 'entry.text == text { return entry.value }' in memo and 'entry = (text, value)' in memo
        assert 'previewMemo.reset()' in read(root,'Audio/VoiceSessionController.swift')
    else:
        assert 'runtime.router.route(transcription.normalizedText)' in voice
    return (2 if legacy else 1),cached

before=inspect(base); after=inspect(ROOT)
assert before==(2,False) and after==(1,True)
fixtures=[("typed offline miss",1,before[0],after[0]),("voice offline miss",1,before[0],after[0])]
for name,xs in [("preview/all identical",["A"]*8),("preview/changed and repeated",list("AABBCCDD")),
                ("preview/all distinct",list("ABCDEFGH")),("preview/nonconsecutive return",list("ABCABCAB"))]:
    calls=sum(i==0 or xs[i-1]!=value for i,value in enumerate(xs))
    fixtures.append((name,len(xs),len(xs),calls))
print("Case | attempts | baseline full-route calls | new full-route calls")
for x in fixtures: print(" | ".join(map(str,x)))
print("Control-flow counts only; hit path still one final lookup. No wall-time/FPS/ASR speed inferred.")
