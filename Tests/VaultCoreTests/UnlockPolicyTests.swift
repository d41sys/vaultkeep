import Foundation
import Testing
@testable import VaultCore

@Suite struct UnlockPolicyTests {
    private let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

    @Test func progressiveCooldownSchedule() {
        let expected: [(attempts: Int, delay: TimeInterval)] = [
            (0, 0),
            (1, 0),
            (2, 0),
            (3, 2),
            (4, 5),
            (5, 15),
            (6, 30),
            (7, 60),
            (8, 120),
            (9, 300),
            (10, 300),
            (25, 300),
        ]

        for entry in expected {
            #expect(UnlockPolicy.cooldown(forFailedAttempts: entry.attempts) == entry.delay)
        }

        var state = UnlockAttemptState.initial
        for step in 1...10 {
            let result = UnlockPolicy.recordFailure(state: state, threshold: .off, now: baseDate)
            state = result.nextState
            #expect(!result.shouldWipe)
            #expect(state.failedAttempts == step)
            let expectedDelay = UnlockPolicy.cooldown(forFailedAttempts: step)
            if expectedDelay == 0 {
                #expect(state.lockedUntil == nil)
                #expect(UnlockPolicy.remainingCooldown(for: state, now: baseDate) == 0)
            } else {
                #expect(state.lockedUntil == baseDate.addingTimeInterval(expectedDelay))
                #expect(UnlockPolicy.remainingCooldown(for: state, now: baseDate) == expectedDelay)
            }
        }
    }

    @Test func remainingCooldownClampsAgainstBackwardClockShift() {
        let state = UnlockAttemptState(
            failedAttempts: 4,
            lockedUntil: baseDate.addingTimeInterval(5)
        )

        // Normal progression
        #expect(UnlockPolicy.remainingCooldown(for: state, now: baseDate) == 5)
        #expect(UnlockPolicy.remainingCooldown(for: state, now: baseDate.addingTimeInterval(2)) == 3)
        #expect(UnlockPolicy.remainingCooldown(for: state, now: baseDate.addingTimeInterval(5)) == 0)
        #expect(UnlockPolicy.remainingCooldown(for: state, now: baseDate.addingTimeInterval(100)) == 0)

        // Backward clock shift by 1 hour and by 10 years must clamp strictly to 300s
        let oneHourEarlier = baseDate.addingTimeInterval(-3_600)
        let tenYearsEarlier = baseDate.addingTimeInterval(-10 * 365 * 86_400)
        #expect(UnlockPolicy.remainingCooldown(for: state, now: oneHourEarlier) == UnlockPolicy.maxCooldown)
        #expect(UnlockPolicy.remainingCooldown(for: state, now: tenYearsEarlier) == UnlockPolicy.maxCooldown)
        #expect(UnlockPolicy.remainingCooldown(for: state, now: tenYearsEarlier) <= 300)

        // No deadline -> 0s
        #expect(UnlockPolicy.remainingCooldown(for: .initial, now: tenYearsEarlier) == 0)
    }

    @Test(arguments: [WipeThreshold.five, WipeThreshold.ten, WipeThreshold.twenty])
    func thresholdTriggersWipeAtExactLimit(threshold: WipeThreshold) {
        var state = UnlockAttemptState.initial
        let limit = threshold.rawValue

        for attempt in 1..<limit {
            let outcome = UnlockPolicy.recordFailure(state: state, threshold: threshold, now: baseDate)
            state = outcome.nextState
            #expect(!outcome.shouldWipe)
            #expect(UnlockPolicy.remainingAttemptsBeforeWipe(state: state, threshold: threshold) == limit - attempt)
        }

        let finalOutcome = UnlockPolicy.recordFailure(state: state, threshold: threshold, now: baseDate)
        #expect(finalOutcome.shouldWipe)
        #expect(finalOutcome.nextState.failedAttempts == limit)
        #expect(UnlockPolicy.remainingAttemptsBeforeWipe(state: finalOutcome.nextState, threshold: threshold) == 0)
    }

    @Test func offThresholdNeverWipes() {
        var state = UnlockAttemptState.initial
        for _ in 1...50 {
            let outcome = UnlockPolicy.recordFailure(state: state, threshold: .off, now: baseDate)
            state = outcome.nextState
            #expect(!outcome.shouldWipe)
            #expect(UnlockPolicy.remainingAttemptsBeforeWipe(state: state, threshold: .off) == nil)
        }
        #expect(state.failedAttempts == 50)
    }

    @Test func unlockGuardRecordCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for threshold in WipeThreshold.allCases {
            let record = UnlockGuardRecord(
                state: UnlockAttemptState(failedAttempts: 3, lockedUntil: baseDate.addingTimeInterval(2)),
                wipeThreshold: threshold
            )
            let data = try encoder.encode(record)
            let decoded = try decoder.decode(UnlockGuardRecord.self, from: data)
            #expect(decoded == record)
        }

        #expect(WipeThreshold.allCases.map(\.rawValue) == [0, 5, 10, 20])
    }

    @Test func resetOnSuccessPreservesWipeThreshold() {
        let failing = UnlockGuardRecord(
            state: UnlockAttemptState(failedAttempts: 4, lockedUntil: baseDate.addingTimeInterval(5)),
            wipeThreshold: .ten
        )
        let reset = UnlockPolicy.recordSuccess(record: failing)
        #expect(reset.state == .initial)
        #expect(reset.state.failedAttempts == 0)
        #expect(reset.state.lockedUntil == nil)
        #expect(reset.wipeThreshold == .ten)
    }
}
