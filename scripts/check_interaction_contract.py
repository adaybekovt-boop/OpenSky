#!/usr/bin/env python3
"""Offline source/manifest regression checks only. No claims about Swift compilation or macOS behavior."""
import json, unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
def src(name): return (ROOT / "Sources" / name).read_text()
class InteractionContract(unittest.TestCase):
    def test_no_system_pointer_writes(self):
        all_sources = "\n".join(p.read_text() for p in (ROOT/"Sources").rglob("*.swift"))
        for ban in ["CGWarpMouseCursorPosition", "CGDisplayMoveCursorToPoint", "CGAssociateMouseAndMouseCursorPosition", "mouseEventSource:", "scrollWheelEvent2Source:", "CGEventCreateMouseEvent", "CGEventCreateScrollWheelEvent", "CGPostMouseEvent"]:
            self.assertNotIn(ban, all_sources, ban)
    def test_observation_only_and_legacy_refused(self):
        self.assertNotIn('ToolSpec(name: "click_at"',src("SkyDriveCore/Model/ModelTools.swift"))
        mapper=src("SkyDriveCore/Model/ModelAgent.swift")
        self.assertIn('return fail(KeyOps.manualClick)',mapper)
        key=src("SkyDriveCore/Ops/KeyOps.swift"); perform=key.split("func perform(",1)[1]
        self.assertLess(perform.index('if op.name == "keys.click_at"'),perform.index("r.activate"))
        self.assertIn('.refuse(Self.manualClick)',key)
        self.assertIn('case "click":',mapper)
    def test_ax_scroll_bounded_and_never_redirected(self):
        k=src("SkyDriveCore/Ops/KeyOps.swift")
        for expected in ["kAXFocusedWindowAttribute","kAXFocusedUIElementAttribute","AXStandardWindow","AXSecureTextField","AXUIElementCopyActionNames","0..<24","owner == pid","CFEqual(window, stillFocused)","try Task.checkCancellation()","AXUIElementPerformAction(candidate, name as CFString)"]:
            self.assertIn(expected,k)
        self.assertLess(k.index("if op.name == \"keys.scroll\" { return try"),k.index("r.activate"))
    def test_page_vs_exact_catalog(self):
        commands={}
        for p in (ROOT/"Commands").glob("*.json"):
            for c in json.loads(p.read_text()).get("commands",[]): commands[c["id"]]=c
        for key,d in [("keys.scroll_down","down"),("keys.scroll_up","up")]:
            self.assertEqual(commands[key]["steps"][0]["args"],{"dir":d,"unit":"page"})
        self.assertEqual(commands["keys.scroll_by"]["steps"][0]["args"]["amount"],"{n}")
        self.assertNotIn("unit",commands["keys.scroll_by"]["steps"][0]["args"])
    def test_non_capturing_visual_indicator(self):
        c=src("SkyDriveUI/OverlayController.swift")
        for t in ["ignoresMouseEvents = true","v.setAccessibilityElement(false)","idleAnchor(on: screen)","flightToken == token","stopPanel.show()","activeScreenOverride = targetScreen","p.y < 46"]:
            self.assertIn(t,c)
        self.assertNotIn("NSEvent.mouseLocation",c)
    def test_vector_shape_and_motion(self):
        a=src("SkyDriveUI/AgentCursor.swift")
        for t in ["width: 28, height: 28","CGPoint(x: 3, y: 3)","border.lineWidth = 3","path.addQuadCurve","height: 26","flipUp ? 20","guard !reduced, flight.duration","guard !reduced else { stopBreathing(); return }"]:
            self.assertIn(t,a)
    def test_approval_list_and_freshness(self):
        c=src("SkyDriveUI/CardPanel.swift");tabs=src("SkyDriveCore/Ops/ChromiumOps.swift");e=src("SkyDriveCore/Engine/ExecutionEngine.swift")
        for t in ["expanded ? items.count : min(items.count, 5)","ForEach(0..<count","Ещё \\(items.count - 5)","Свернуть","expanded ? 224 : 160","primary: verbs.contains(first)","fromKeyboard && Date() < armedAt","guard isShowingQuestion else { return }"]:
            self.assertIn(t,c)
        self.assertNotIn("prefix(8)",tabs)
        self.assertIn("ctx.reviewedTargets == .tabs(app.bundleID, targets)",tabs)
        self.assertIn("ctx.reviewedTargets == .windows(review)",src("SkyDriveCore/Ops/UIOps.swift"))
        self.assertIn("!planConfirmed || request.reviewedTargets != nil",e)
    def test_local_choice_precedes_secret_lookup(self):
        c=src("SkyDriveCore/Engine/SkyDriveRuntime.swift").split("public func configureModel",1)[1]
        self.assertLess(c.index("guard settings.providerEnabled"),c.index("settings.apiKey()"))
        f=src("SkyDriveUI/FirstRunView.swift")
        self.assertIn('title: "Попробовать без ключа", prominent: true',f)
        self.assertIn("settings.providerEnabled = false",f)
        m=src("SkyDriveCore/Model/KeychainStore.swift")
        self.assertIn('?? d.bool(forKey: "skydrive.firstRunDone")',m)
        self.assertIn("SecItemUpdate",m)
    def test_pill_mode_never_calls_mic_while_busy(self):
        s=src("SkyDriveUI/NotchPill.swift")
        b=s.split('// Status only.',1)[1]
        before=b.split('} else if canSubmit',1)[0]
        self.assertIn('SpinningRing',before);self.assertNotIn("Button",before)
        self.assertIn('if viewModel.isStartingVoice { return "Подготовка микрофона" }',s)
        self.assertIn("isListening && !reducedMotion && !busy",s)
    def test_sizes_and_live_stop(self):
        s=src("SkyDriveUI/StopPanel.swift")
        for t in ["height: 44","f.minY + 24","NotchLayout.screen?.visibleFrame","accessibilityPerformPress()","Остановить выполнение"]:self.assertIn(t,s)
        self.assertIn("overlay.onStop = { [weak self] in self?.viewModel.stopExecution() }",src("SkyDriveApp/SkyDriveAppMain.swift"))
        self.assertIn("interval: TimeInterval = 0.65",src("SkyDriveCore/Engine/StopControl.swift"))
        self.assertIn("width: 432, height: 52",src("SkyDriveUI/NotchPill.swift"))
        self.assertIn("width: 520, height: 420",src("SkyDriveUI/FirstRunView.swift"))
        self.assertIn("width: 560, height: 728",src("SkyDriveUI/SettingsView.swift"))
if __name__ == "__main__": unittest.main(verbosity=2)
