//
//  RemainingTimeEstimator.swift
//
//  Stabilizes live printer remaining-time estimates in total-duration space (`elapsed + remaining`)
//  so coarse 1% progress ticks, noisy firmware ETA jumps, and stale cloud REST snapshots never
//  cause the displayed "Remaining" duration to sawtooth or jump wildly.
//

import Foundation

public struct RemainingTimeEstimator: Sendable {
    private static let maxTotalSec: Double = 48.0 * 3600.0
    private static let upwardDeadbandSec: Int = 45

    private var activeFilename: String?
    private var smoothedTotalSec: Double?
    private var lastSeenElapsed: Int = 0
    private var lastSampledProgress: Int = 0
    private var lastObservedTotal: Double?
    private var lastSpeedMode: Int?
    private var lastOutputSec: Int?

    public init() {}

    /// Resets per-job smoothing state, optionally seeding the slicer's estimated duration for a brand-new print.
    public mutating func reset(filename: String? = nil, estimatedSeconds: Int? = nil) {
        activeFilename = (filename?.isEmpty == false) ? filename : nil
        if let est = estimatedSeconds, est > 0 {
            let clamped = min(Self.maxTotalSec, Double(est))
            smoothedTotalSec = clamped
            lastOutputSec = Int(clamped.rounded())
        } else {
            smoothedTotalSec = nil
            lastOutputSec = nil
        }
        lastSeenElapsed = 0
        lastSampledProgress = 0
        lastObservedTotal = nil
        lastSpeedMode = nil
    }

    /// Returns a copy of `status` with a smoothed, sawtooth-free `remainingSec`.
    public mutating func smooth(_ status: PrintStatus) -> PrintStatus {
        var out = status

        switch status.state {
        case .completed:
            reset()
            out.remainingSec = 0
            return out
        case .idle, .stopped, .error:
            reset()
            return out
        case .connecting:
            return out
        case .paused, .pausing:
            // Freeze ETA while paused so pause time never inflates the remaining estimate.
            if let frozen = lastOutputSec {
                out.remainingSec = frozen
            } else if let total = smoothedTotalSec {
                let rem = max(0, Int((total - Double(status.elapsedSec)).rounded()))
                lastOutputSec = rem
                out.remainingSec = rem
            }
            return out
        case .printing, .resuming, .stopping:
            break
        }

        // Detect a new print job (filename change or elapsed timer restarting near 0).
        if !status.filename.isEmpty, let active = activeFilename, !active.isEmpty, active != status.filename {
            reset(filename: status.filename)
        } else if lastSeenElapsed > 120 && status.elapsedSec <= 30 && (lastSampledProgress < 5 || status.progress <= 2) {
            reset(filename: status.filename.isEmpty ? nil : status.filename)
        }
        if !status.filename.isEmpty {
            activeFilename = status.filename
        }

        // Ignore stale out-of-order snapshots (e.g. a REST poll lagging behind live MQTT)
        // when we already have a fresher estimate for this job.
        if status.elapsedSec < lastSeenElapsed, let prevOut = lastOutputSec {
            out.remainingSec = prevOut
            return out
        }

        let dt = max(0, status.elapsedSec - lastSeenElapsed)
        let prevProgress = lastSampledProgress
        let speedChanged = lastSpeedMode != nil && lastSpeedMode != status.speedMode
        lastSeenElapsed = max(lastSeenElapsed, status.elapsedSec)
        lastSpeedMode = status.speedMode

        // Printer's own total-duration signal (ignore transient 0s during preheat before 99%).
        let printerTotal: Double? = {
            guard let rawRem = status.remainingSec, rawRem > 0 || status.progress >= 99 else {
                return nil
            }
            return min(Self.maxTotalSec, Double(status.elapsedSec + max(0, rawRem)))
        }()

        // Sample observed rate ONLY when integer progress steps up (or on initial mid-print join)
        // so `elapsed / progress` never climbs between 1% ticks and crashes on the next tick.
        if (5...99).contains(status.progress), status.elapsedSec > 0 {
            let shouldSample = status.progress > lastSampledProgress
                || (lastObservedTotal == nil && status.progress >= 10 && status.elapsedSec >= 120)
            if shouldSample {
                lastSampledProgress = status.progress
                lastObservedTotal = Double(status.elapsedSec) * 100.0 / Double(status.progress)
            }
        }

        // Blend observed rate smoothly into printer estimate (ramps in 10%..40%, fades out 80%..95%)
        // so early heatup/leveling/first-layer overhead never spikes the ETA.
        let targetTotal: Double? = {
            if let pTotal = printerTotal {
                if let obs = lastObservedTotal,
                   (10...95).contains(status.progress),
                   status.elapsedSec >= 120,
                   obs > pTotal
                {
                    let w: Double
                    if status.progress <= 40 {
                        w = Double(status.progress - 10) / 30.0 * 0.55
                    } else if status.progress <= 80 {
                        w = 0.55
                    } else {
                        w = Double(95 - status.progress) / 15.0 * 0.55
                    }
                    let cappedObs = min(Self.maxTotalSec, pTotal * 2.5)
                    let effectiveObs = min(obs, cappedObs)
                    return pTotal * (1.0 - w) + effectiveObs * w
                }
                return pTotal
            }
            if let obs = lastObservedTotal, status.progress >= 5, status.elapsedSec >= 60 {
                return min(Self.maxTotalSec, obs)
            }
            return nil
        }()

        if let target = targetTotal {
            if let current = smoothedTotalSec {
                let nearEnd = status.progress >= 96 || (status.remainingSec ?? Int.max) <= 120
                let progressAdvanced = status.progress > prevProgress
                let alpha: Double = {
                    if speedChanged { return 0.40 }
                    if nearEnd { return 0.35 }
                    if progressAdvanced { return 0.18 }
                    if dt > 0 { return 0.12 }
                    return 0.06
                }()
                let maxStep: Double = {
                    if speedChanged { return 180.0 }
                    if nearEnd { return 60.0 }
                    return max(12.0, min(60.0, Double(max(1, dt)) * 1.5))
                }()
                let rawDelta = (target - current) * alpha
                let clampedDelta = min(maxStep, max(-maxStep, rawDelta))
                smoothedTotalSec = max(Double(status.elapsedSec), current + clampedDelta)
            } else {
                smoothedTotalSec = max(Double(status.elapsedSec), target)
            }
        }

        guard let total = smoothedTotalSec else {
            return out
        }

        var display = max(0, Int((total - Double(status.elapsedSec)).rounded()))
        // Suppress minor upward jitter (<= 45s) unless print speed mode changed.
        if let prevOut = lastOutputSec, !speedChanged, display > prevOut, display - prevOut <= Self.upwardDeadbandSec {
            display = prevOut
        }
        lastOutputSec = display
        out.remainingSec = display
        return out
    }
}
