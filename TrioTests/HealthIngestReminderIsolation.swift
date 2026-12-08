import Foundation
import Testing

/// Suites that read or replace the process-wide meal reminder cache.
/// `.serialized` only orders tests inside one suite, so these suites share one
/// scope and do not overlap.
struct HealthIngestReminderIsolation: SuiteTrait, TestScoping {
    func provideScope(
        for _: Test,
        testCase _: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await HealthIngestReminderGate.shared.withLock(function)
    }
}

extension Trait where Self == HealthIngestReminderIsolation {
    static var healthIngestReminderIsolation: Self { Self() }
}

/// Non-reentrant async lock. An actor would re-enter while awaiting the suite body.
private final class HealthIngestReminderGate: @unchecked Sendable {
    static let shared = HealthIngestReminderGate()

    private let mutex = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock(_ body: @Sendable () async throws -> Void) async throws {
        await acquire()
        defer { release() }
        try await body()
    }

    private func acquire() async {
        mutex.lock()
        if !busy {
            busy = true
            mutex.unlock()
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
            mutex.unlock()
        }
    }

    private func release() {
        mutex.lock()
        if waiters.isEmpty {
            busy = false
            mutex.unlock()
            return
        }
        let next = waiters.removeFirst()
        mutex.unlock()
        next.resume()
    }
}
