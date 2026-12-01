import Foundation
import CoolerShared

public struct FanValidationTrialError: Error, CustomStringConvertible {
    public let description: String
}

/// Short, supervised manual-control test on the supported models.
/// Fans are only ever asked to run faster than they currently do, and Apple
/// Automatic is restored however the trial ends.
public enum FanValidationTrial {
    static let startTemperatureLimit = 85.0
    static let abortTemperature = 95.0
    static let rpmIncrease = 500
    static let rpmTolerance = 300

    public static func run(
        using controller: FanController,
        recordURL: URL = FanTransitionRecordFile.defaultURL,
        holdSeconds: TimeInterval = 20,
        sampleInterval: TimeInterval = 1,
        thermalState: () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        shouldAbort: @escaping () -> Bool = { false }
    ) throws {
        guard controller.isTrialModel else {
            throw FanValidationTrialError(description: "fan-test is only available on \(FanController.validatedModel) and \(FanController.delayedManualModel)")
        }
        guard case .missing = FanTransitionRecordFile.read(from: recordURL) else {
            throw FanValidationTrialError(description: "a fan recovery record exists; run recovery first")
        }
        let before = try controller.status()
        guard before.fans.allSatisfy({ $0.mode == "auto" || $0.mode == "system" }) else {
            throw FanValidationTrialError(description: "fans are not in Apple Automatic; run recovery first")
        }
        guard ["inactive", "unavailable"].contains(controller.ftstOwnership) else {
            throw FanValidationTrialError(description: "Ftst is not inactive: \(controller.ftstOwnership)")
        }
        guard let hottest = before.temperatures.values.max(), hottest < startTemperatureLimit,
              isCool(thermalState()) else {
            throw FanValidationTrialError(description: "Mac is too warm or has no sensors (hotspot must be below \(Int(startTemperatureLimit)) C); let it idle and retry")
        }

        let level = before.fans.reduce(0.5) { level, fan in
            let wanted = max(fan.actualRPM, fan.targetRPM) + rpmIncrease
            return max(level, Double(wanted - fan.minRPM) / Double(max(fan.maxRPM - fan.minRPM, 1)))
        }
        let clamped = min(level, 1.0)
        let entries = before.fans.map { fan in
            FanTransitionEntry(
                index: fan.index, modeKey: fan.modeKey ?? "", previousMode: fan.mode,
                previousTargetRPM: fan.targetRPM,
                targetRPM: Int((Double(fan.minRPM) + clamped * Double(fan.maxRPM - fan.minRPM)).rounded())
            )
        }
        fputs("CoolerMBP: event=fan_test_start level=\(clamped) targets=\(entries.map(\.targetRPM)) hotspot=\(hottest)\n", stderr)

        var failure: Error?
        do {
            try FanTransitionRecordFile.write(FanTransitionRecord(phase: .transitioning, fans: entries, attemptedFanIndexes: []), to: recordURL)
            var attempted: Set<Int> = []
            try controller.withValidationTrial {
                try controller.setCoolingLevel(clamped) { index, _ in
                    attempted.insert(index)
                    try FanTransitionRecordFile.write(FanTransitionRecord(phase: .transitioning, fans: entries, attemptedFanIndexes: attempted.sorted()), to: recordURL)
                    if shouldAbort() { throw FanValidationTrialError(description: "interrupted") }
                }
            }
            try FanTransitionRecordFile.write(FanTransitionRecord(phase: .active, fans: entries), to: recordURL)
            try hold(controller, entries: entries, seconds: holdSeconds, interval: sampleInterval,
                     thermalState: thermalState, shouldAbort: shouldAbort)
        } catch {
            failure = error
        }

        do {
            try restore(controller, recordURL: recordURL)
        } catch {
            throw FanValidationTrialError(description: "RESTORE FAILED: \(error). Run: sudo coolermbpsmc recover-unknown (reboot if that fails). Test error: \(failure.map { "\($0)" } ?? "none")")
        }
        if let failure { throw failure }
    }

    private static func isCool(_ state: ProcessInfo.ThermalState) -> Bool {
        state == .nominal || state == .fair
    }

    private static func hold(
        _ controller: FanController, entries: [FanTransitionEntry],
        seconds: TimeInterval, interval: TimeInterval,
        thermalState: () -> ProcessInfo.ThermalState, shouldAbort: () -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(seconds)
        var fans: [FanReading] = []
        repeat {
            if shouldAbort() { throw FanValidationTrialError(description: "interrupted") }
            Thread.sleep(forTimeInterval: interval)
            let status = try controller.status()
            fans = status.fans
            for fan in fans {
                fputs("CoolerMBP: event=fan_test_sample fan=\(fan.index) mode=\(fan.mode) targetRPM=\(fan.targetRPM) actualRPM=\(fan.actualRPM)\n", stderr)
            }
            guard let hottest = status.temperatures.values.max(), hottest < abortTemperature, isCool(thermalState()) else {
                throw FanValidationTrialError(description: "aborted: temperature limit reached or sensors unavailable")
            }
            for entry in entries {
                guard let fan = fans.first(where: { $0.index == entry.index }), fan.mode == "manual",
                      abs(fan.targetRPM - entry.targetRPM) <= 100 else {
                    throw FanValidationTrialError(description: "fan \(entry.index) did not stay at the requested manual target")
                }
            }
        } while Date() < deadline
        if let slow = fans.first(where: { $0.actualRPM < $0.targetRPM - rpmTolerance }) {
            throw FanValidationTrialError(description: "fan \(slow.index) did not respond: actual \(slow.actualRPM) RPM, target \(slow.targetRPM)")
        }
    }

    private static func restore(_ controller: FanController, recordURL: URL) throws {
        do {
            try controller.resetAppleAutomatic()
        } catch {
            fputs("CoolerMBP: event=fan_test_restore_retry error=\(error)\n", stderr)
            try controller.releaseOwnedFtst()
            try controller.resetAppleAutomatic()
        }
        let after = try controller.status()
        guard after.fans.allSatisfy({ $0.mode == "auto" || $0.mode == "system" }) else {
            throw FanValidationTrialError(description: "fan mode readback did not confirm Apple Automatic")
        }
        try FanTransitionRecordFile.clear(at: recordURL)
    }
}
