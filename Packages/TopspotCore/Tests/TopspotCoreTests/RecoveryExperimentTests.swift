import Foundation
import XCTest
import TopspotCore

private typealias W2Trial = RecoveryExperiment
private typealias W2Strategy = RecoveryExperiment.Strategy

final class RecoveryExperimentTests: XCTestCase {
    func testControlIsValidAndChangesNothing() {
        let control = W2Trial(strategy: .control, lifecycle: .lockIdle)
        XCTAssertTrue(control.isControl)
        XCTAssertTrue(control.isValid)
        XCTAssertNil(control.changedVariable)
        XCTAssertEqual(control.strategy.changedVariables, [])
        XCTAssertEqual(control.duration, 1800)
        XCTAssertEqual(control.identifier, "W2-lockIdle-control-1800s")
        XCTAssertNoThrow(try control.validate())
    }

    func testEachVariantChangesExactlyOneVariable() {
        XCTAssertEqual(W2Strategy.variants.count, 8)
        let expected: [W2Trial.Variable] = [
            .heartbeat, .heartbeat, .heartbeat, .heartbeat,
            .listenerRecreation, .selectiveRediscovery, .bleTriggeredReconnection, .warmAuthenticatedSession,
        ]
        XCTAssertEqual(W2Strategy.variants.map { $0.changedVariables }, expected.map { [$0] })
        XCTAssertEqual(W2Strategy.variants.compactMap { $0.heartbeat?.rawValue }, [5, 15, 30, 60])
        XCTAssertEqual(W2Strategy.variants.map(\.token),
                       ["hb5", "hb15", "hb30", "hb60", "listener", "rediscovery", "bleTrigger", "warmSession"])
        for strategy in W2Strategy.variants {
            let trial = W2Trial(strategy: strategy, lifecycle: .lockBursts)
            XCTAssertTrue(trial.isValid, trial.identifier)
            XCTAssertFalse(trial.isControl)
            XCTAssertNotNil(trial.changedVariable)
            XCTAssertEqual(trial.matchingControl, W2Trial(strategy: .control, lifecycle: .lockBursts))
        }
        XCTAssertEqual(W2Trial.Heartbeat.every15s.seconds, 15)
    }

    func testRejectsVariantsChangingMoreThanOneVariable() {
        let mixed = W2Trial(strategy: W2Strategy(heartbeat: .every30s, warmAuthenticatedSession: true), lifecycle: .lockIdle)
        XCTAssertFalse(mixed.isValid)
        XCTAssertNil(mixed.changedVariable)
        XCTAssertEqual(mixed.validationErrors, [.changesMoreThanOneVariable([.heartbeat, .warmAuthenticatedSession])])
        XCTAssertEqual(mixed.strategy.token, "hb30+warmSession")
        XCTAssertThrowsError(try mixed.validate()) { error in
            XCTAssertEqual(error as? W2Trial.ValidationError,
                           .changesMoreThanOneVariable([.heartbeat, .warmAuthenticatedSession]))
        }

        let three = W2Strategy(recreateListenerOnConfirmedFailure: true, selectiveRediscovery: true, bleTriggeredReconnection: true)
        XCTAssertEqual(three.changedVariables, [.listenerRecreation, .selectiveRediscovery, .bleTriggeredReconnection])
        XCTAssertFalse(W2Trial(strategy: three, lifecycle: .foreground).isValid)
    }

    func testRejectsBadDurations() {
        XCTAssertEqual(W2Trial(strategy: .control, lifecycle: .background, duration: 0).validationErrors, [.nonPositiveDuration])
        XCTAssertEqual(W2Trial(strategy: .control, lifecycle: .background, duration: -60).validationErrors, [.nonPositiveDuration])
        XCTAssertEqual(W2Trial(strategy: .control, lifecycle: .background, duration: .nan).validationErrors, [.nonPositiveDuration])
        XCTAssertEqual(W2Trial(strategy: .control, lifecycle: .background, duration: .infinity).validationErrors, [.nonPositiveDuration])
        XCTAssertEqual(W2Trial(strategy: .control, lifecycle: .background, duration: 13 * 3600).validationErrors, [.durationExceedsLimit])
        XCTAssertTrue(W2Trial(strategy: .control, lifecycle: .background, duration: W2Trial.overnightDuration).isValid)
        XCTAssertEqual(W2Trial(strategy: .control, lifecycle: .background, duration: .nan).identifier, "W2-background-control-invalid")
    }

    func testMatrixFollowsProtocolOrder() {
        let matrix = W2Trial.matrix()
        XCTAssertEqual(matrix.count, 5 + 8 * 5)
        XCTAssertTrue(matrix.allSatisfy { $0.isValid && $0.duration == W2Trial.standardDuration })
        XCTAssertEqual(Set(matrix.map(\.identifier)).count, matrix.count)

        // Step 4: controls under every lifecycle first.
        XCTAssertEqual(matrix.prefix(5).map(\.lifecycle), [.foreground, .background, .lockIdle, .lockSustainedTraffic, .lockBursts])
        XCTAssertTrue(matrix.prefix(5).allSatisfy(\.isControl))

        // Step 5: heartbeat sweep, then the other variables one at a time.
        let variantOrder = stride(from: 5, to: matrix.count, by: 5).map { matrix[$0].strategy }
        XCTAssertEqual(variantOrder, W2Strategy.variants)
        XCTAssertEqual(matrix[5].identifier, "W2-foreground-hb5-1800s")
        XCTAssertEqual(matrix.last?.identifier, "W2-lockBursts-warmSession-1800s")

        // Every variant has its control in the matrix.
        let controls = Set(matrix.filter(\.isControl))
        XCTAssertTrue(matrix.allSatisfy { controls.contains($0.matchingControl) })
    }

    func testMatrixForSelectedLifecycles() {
        let matrix = W2Trial.matrix(lifecycles: [.lockIdle], duration: 600)
        XCTAssertEqual(matrix.count, 9)
        XCTAssertTrue(matrix[0].isControl)
        XCTAssertTrue(matrix.allSatisfy { $0.lifecycle == .lockIdle && $0.duration == 600 })
        XCTAssertEqual(matrix[2].identifier, "W2-lockIdle-hb15-600s")
    }

    func testOvernightKeepsControlAndDropsInvalidOrDuplicateStrategies() {
        let hb15 = W2Strategy(heartbeat: .every15s)
        let invalid = W2Strategy(heartbeat: .every5s, selectiveRediscovery: true)
        let runs = W2Trial.overnight(best: [hb15, invalid, hb15, .control])
        XCTAssertEqual(runs.map(\.identifier), [
            "W2-lockIdle-control-28800s",
            "W2-lockBursts-control-28800s",
            "W2-lockIdle-hb15-28800s",
            "W2-lockBursts-hb15-28800s",
        ])
        XCTAssertTrue(runs.allSatisfy(\.isValid))
    }
}
