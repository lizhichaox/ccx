@testable import CCXCore
import Foundation
import os
import XCTest

final class ConcurrencyUtilsTests: XCTestCase {
    // MARK: - TeardownBag

    func testTeardownBagRunsInLIFOOrderAndDrainIsIdempotent() {
        let order = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let bag = TeardownBag()
        bag.register { order.withLock { $0.append(1) } }
        bag.register { order.withLock { $0.append(2) } }
        bag.register { order.withLock { $0.append(3) } }

        bag.drain()
        XCTAssertEqual(order.withLock { $0 }, [3, 2, 1])

        // Repeated drain is a no-op.
        bag.drain()
        XCTAssertEqual(order.withLock { $0 }, [3, 2, 1])

        // New registrations after drain run on the next drain.
        bag.register { order.withLock { $0.append(4) } }
        bag.drain()
        XCTAssertEqual(order.withLock { $0 }, [3, 2, 1, 4])
    }

    func testTeardownBagDrainsAutomaticallyOnDeinitAndDoesNotDoubleRun() {
        let count = OSAllocatedUnfairLock<Int>(initialState: 0)

        do {
            let bag = TeardownBag()
            bag.register { count.withLock { $0 += 1 } }
            XCTAssertEqual(count.withLock { $0 }, 0)
        }
        XCTAssertEqual(count.withLock { $0 }, 1)

        // Explicit drain before deinit must not run the closure a second time.
        do {
            let bag = TeardownBag()
            bag.register { count.withLock { $0 += 1 } }
            bag.drain()
            XCTAssertEqual(count.withLock { $0 }, 2)
        }
        XCTAssertEqual(count.withLock { $0 }, 2)
    }

    func testTeardownBagConcurrentDrainExecutesRegisteredActionOnce() {
        let executions = OSAllocatedUnfairLock<Int>(initialState: 0)
        let bag = TeardownBag()
        bag.register { executions.withLock { $0 += 1 } }

        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            bag.drain()
        }
        XCTAssertEqual(executions.withLock { $0 }, 1)
    }

    func testUncheckedSendableBoxTransportsWrappedValue() async {
        let mutable = NSMutableString(string: "ccx")
        let box = UncheckedSendableBox(mutable)
        let extracted = await Task.detached {
            box.value as String
        }.value
        XCTAssertEqual(extracted, "ccx")
    }

    // MARK: - withTimeoutRace

    func testWithTimeoutRaceReturnsFastResultWithoutWaitingForTimeout() async {
        let start = ContinuousClock.now
        let value = await withTimeoutRace(timeout: .seconds(5)) {
            "completed"
        }
        let elapsed = ContinuousClock.now - start

        XCTAssertEqual(value, "completed")
        XCTAssertLessThan(elapsed, .seconds(1))
    }

    func testWithTimeoutRaceReturnsFastNilWithoutWaitingForTimeout() async {
        let start = ContinuousClock.now
        let value: Int? = await withTimeoutRace(timeout: .seconds(5)) {
            nil
        }
        let elapsed = ContinuousClock.now - start

        XCTAssertNil(value)
        XCTAssertLessThan(elapsed, .seconds(1))
    }

    func testWithTimeoutRaceTimesOutAndCancelsSlowOperation() async {
        let operationCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let start = ContinuousClock.now

        let value: String? = await withTimeoutRace(timeout: .milliseconds(80)) {
            do {
                try await Task.sleep(for: .seconds(10))
                return "too-late"
            } catch {
                operationCancelled.withLock { $0 = true }
                return nil
            }
        }
        let elapsed = ContinuousClock.now - start

        XCTAssertNil(value)
        XCTAssertLessThan(elapsed, .seconds(1))

        // Give the cancelled child task a brief moment to execute its catch handler.
        let deadline = ContinuousClock.now + .milliseconds(500)
        while !operationCancelled.withLock({ $0 }) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(operationCancelled.withLock { $0 })
    }

    func testWithTimeoutRacePropagatesCallerCancellation() async {
        let operationCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let operationStarted = OSAllocatedUnfairLock<Bool>(initialState: false)

        let parent = Task<String?, Never> {
            await withTimeoutRace(timeout: .seconds(10)) {
                operationStarted.withLock { $0 = true }
                do {
                    try await Task.sleep(for: .seconds(10))
                    return "never"
                } catch {
                    operationCancelled.withLock { $0 = true }
                    return nil
                }
            }
        }

        let startDeadline = ContinuousClock.now + .seconds(1)
        while !operationStarted.withLock({ $0 }) && ContinuousClock.now < startDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }

        let cancelStart = ContinuousClock.now
        parent.cancel()
        let result = await parent.value
        let cancelElapsed = ContinuousClock.now - cancelStart

        XCTAssertNil(result)
        XCTAssertLessThan(cancelElapsed, .seconds(1))

        let cancelDeadline = ContinuousClock.now + .milliseconds(500)
        while !operationCancelled.withLock({ $0 }) && ContinuousClock.now < cancelDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(operationCancelled.withLock { $0 })
    }

    // MARK: - PermissionManager Process Cancellation & Timeout Safety

    func testPermissionManagerRunProcessHandlesExitCodesAndMissingExecutable() async {
        let trueResult = await PermissionManager.runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: [],
            timeout: .seconds(2)
        )
        XCTAssertTrue(trueResult)

        let falseResult = await PermissionManager.runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"),
            arguments: [],
            timeout: .seconds(2)
        )
        XCTAssertFalse(falseResult)

        let missingResult = await PermissionManager.runProcess(
            executableURL: URL(fileURLWithPath: "/nonexistent/ccx-missing-tool"),
            arguments: [],
            timeout: .seconds(2)
        )
        XCTAssertFalse(missingResult)
    }

    func testPermissionManagerRunProcessTerminatesChildOnTimeout() async {
        let start = ContinuousClock.now
        let result = await PermissionManager.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["10"],
            timeout: .milliseconds(120)
        )
        let elapsed = ContinuousClock.now - start

        XCTAssertFalse(result)
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    func testPermissionManagerRunProcessTerminatesChildOnCallerCancellation() async {
        let task = Task<Bool, Never> {
            await PermissionManager.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["10"],
                timeout: .seconds(10)
            )
        }

        try? await Task.sleep(for: .milliseconds(80))
        let cancelStart = ContinuousClock.now
        task.cancel()
        let result = await task.value
        let cancelElapsed = ContinuousClock.now - cancelStart

        XCTAssertFalse(result)
        XCTAssertLessThan(cancelElapsed, .seconds(2))
    }

    func testPermissionManagerRunProcessReturnsImmediatelyWhenPreCancelled() async {
        let task = Task<Bool, Never> {
            await withTaskCancellationHandler {
                try? await Task.sleep(for: .milliseconds(20))
                let start = ContinuousClock.now
                let result = await PermissionManager.runProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["10"],
                    timeout: .seconds(10)
                )
                let elapsed = ContinuousClock.now - start
                XCTAssertLessThan(elapsed, .milliseconds(500))
                return result
            } onCancel: {}
        }
        task.cancel()
        let result = await task.value
        XCTAssertFalse(result)
    }
}
