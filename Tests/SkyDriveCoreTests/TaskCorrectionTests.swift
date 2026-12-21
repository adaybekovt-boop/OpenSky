import Foundation
import Testing
@testable import SkyDriveCore

@Suite("A correction changes the running task")
struct TaskCorrectionTests {
    @Test("a correction said soon after a task joins it; anything else is a task of its own")
    func merge() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let task = "Открой браузер и найди билеты в Алматы."
        #expect(TaskCorrection.merge(previous: task, at: t0, new: "хотя нет, лучше в Астану", now: t0.addingTimeInterval(5))
            == "Открой браузер и найди билеты в Алматы. Поправка пользователя: лучше в Астану")
        #expect(TaskCorrection.merge(previous: task, at: t0, new: "Вернее на завтра", now: t0.addingTimeInterval(30))
            == "Открой браузер и найди билеты в Алматы. Поправка пользователя: на завтра")
        #expect(TaskCorrection.merge(previous: task, at: t0, new: "открой музыку", now: t0.addingTimeInterval(5)) == nil)
        #expect(TaskCorrection.merge(previous: task, at: t0, new: "хотя нет, лучше в Астану", now: t0.addingTimeInterval(500)) == nil)
        #expect(TaskCorrection.merge(previous: nil, at: nil, new: "хотя нет, лучше в Астану") == nil)
        #expect(TaskCorrection.merge(previous: task, at: t0, new: "хотя нет", now: t0.addingTimeInterval(5)) == nil)   // nothing to change it to
    }

    @Test("the marker is only at the start: «найди книгу «А лучше бы…»» is not a correction")
    func onlyAtStart() {
        #expect(TaskCorrection.correction(in: "найди песню а лучше бы ты") == nil)
        #expect(TaskCorrection.correction(in: "  Точнее: в субботу ") == "в субботу")
        #expect(TaskCorrection.correction(in: "Actually, make it Friday") == "make it Friday")
    }
}
