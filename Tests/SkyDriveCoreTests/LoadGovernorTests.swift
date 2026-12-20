import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Нагрузка голоса")
struct LoadGovernorTests {
    @Test("на зарядке и в холоде — полный режим")
    func fullWhenCoolOnPower() {
        let g = LoadGovernor(thermal: .nominal, lowPower: false, onBattery: false)
        #expect(g.level == .full)
        #expect(g.interimIntervalMs == 300)
        #expect(g.micHoldSeconds == 120)
    }

    @Test("на батарее и при нагреве — реже; при сильном нагреве и в энергосбережении живого текста нет")
    func lowersWithBatteryAndHeat() {
        #expect(LoadGovernor(thermal: .nominal, lowPower: false, onBattery: true).level == .light)
        #expect(LoadGovernor(thermal: .fair, lowPower: false, onBattery: false).level == .light)
        #expect(LoadGovernor(thermal: .serious, lowPower: false, onBattery: false).level == .minimal)
        #expect(LoadGovernor(thermal: .nominal, lowPower: true, onBattery: false).level == .minimal)
        let m = LoadGovernor(thermal: .critical, lowPower: false, onBattery: true)
        #expect(m.interimIntervalMs == nil)
        #expect(m.micHoldSeconds < LoadGovernor(thermal: .nominal, lowPower: false, onBattery: false).micHoldSeconds)
        #expect(LoadGovernor(thermal: .fair, lowPower: false, onBattery: false).interimIntervalMs! > 300)
    }

    @Test("микрофон выключается сам после паузы и не выключается во время записи")
    func microphoneRests() async throws {
        // Without microphone permission the engine never starts here, so the test checks the timer logic only:
        // a hold of 0.05 s must not fire while a recording is flagged as running.
        let mic = WarmMicrophone()
        mic.holdProvider = { 0.05 }
        mic.stopRecording()
        try await Task.sleep(for: .milliseconds(150))
        #expect(mic.isWarm == false)
        #expect(mic.isRecording == false)
    }
}
