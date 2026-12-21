import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Guarded state")
struct GuardedTests {
    private struct Boom: Error {}

    @Test("a thousand tasks adding a hundred times each give exactly the sum")
    func concurrentIncrements() async {
        let counter = Guarded(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<1000 {
                group.addTask {
                    for _ in 0..<100 { counter.withLock { $0 += 1 } }
                }
            }
        }
        let total = counter.withLock { $0 }
        #expect(total == 100_000)
    }

    @Test("a struct with several fields changes as one: the invariant between them is never seen broken")
    func invariant() async {
        struct Pair { var a = 0; var b = 0 }          // a + b is always 0 between two lock sections
        let pair = Guarded(Pair())
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    for _ in 0..<200 { pair.withLock { $0.a += i; $0.b -= i } }
                }
                group.addTask {
                    for _ in 0..<200 {
                        let broken = pair.withLock { $0.a + $0.b != 0 }
                        if broken { pair.withLock { $0.a = 1_000_000_007 } }
                    }
                }
            }
        }
        let final = pair.withLock { $0 }
        #expect(final.a + final.b == 0)
        #expect(final.a != 1_000_000_007)
    }

    @Test("the closure's result can be any type; an error from it comes out and the lock is released")
    func resultsAndErrors() throws {
        let box = Guarded([String: Int]())
        let words = box.withLock { dict -> [String] in dict["a"] = 1; dict["b"] = 2; return dict.keys.sorted() }
        #expect(words == ["a", "b"])
        #expect(throws: Boom.self) { try box.withLock { _ in throw Boom() } }
        // the lock is free again: this would hang if it were not
        let count = box.withLock { $0.count }
        #expect(count == 2)
        let value = try box.withLock { dict -> Int in
            guard let one = dict["a"] else { throw Boom() }
            return one + 41
        }
        #expect(value == 42)
    }

    @Test("a class that holds a reference type as its state is as safe as one that holds a value")
    func referenceState() async {
        final class Log { var lines: [Int] = [] }
        let log = Guarded(Log())
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<500 { group.addTask { log.withLock { $0.lines.append(i) } } }
        }
        let lines = log.withLock { $0.lines }
        #expect(lines.count == 500)
        #expect(Set(lines).count == 500)
    }
}
