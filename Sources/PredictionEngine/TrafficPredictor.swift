import Foundation
import NetGuardCore

public enum ForecastConfidence: String, Codable, Sendable, Equatable {
    case high
    case medium
    case low
    case unknown
}

public struct ThroughputSample: Codable, Sendable, Equatable {
    public let timestamp: Date
    public let bytesPerSecond: Double

    public init(timestamp: Date, bytesPerSecond: Double) {
        self.timestamp = timestamp
        self.bytesPerSecond = max(0, bytesPerSecond)
    }
}

public enum ForecastLimit: String, Codable, Sendable, Equatable {
    case localDayEndsFirst
}

public struct ForecastResult: Codable, Sendable, Equatable {
    public let estimatedSecondsToQuota: Double?
    public let meanBytesPerSecond: Double?
    public let confidence: ForecastConfidence
    public let reason: String
    public let limit: ForecastLimit?

    public init(
        estimatedSecondsToQuota: Double?,
        meanBytesPerSecond: Double?,
        confidence: ForecastConfidence,
        reason: String,
        limit: ForecastLimit? = nil
    ) {
        self.estimatedSecondsToQuota = estimatedSecondsToQuota
        self.meanBytesPerSecond = meanBytesPerSecond
        self.confidence = confidence
        self.reason = reason
        self.limit = limit
    }
}

public enum AnomalyAssessment: String, Codable, Sendable, Equatable {
    case insufficientData
    case noSpike
    case spike
}

public struct AnomalyReport: Codable, Sendable, Equatable {
    public let isAnomaly: Bool
    public let zScore: Double?
    public let reason: String
    // Missing in older payloads: a false boolean alone did not establish a measured baseline.
    private let evaluated: Bool?

    public var assessment: AnomalyAssessment {
        if isAnomaly { return .spike }
        return evaluated == true ? .noSpike : .insufficientData
    }

    fileprivate init(assessment: AnomalyAssessment, zScore: Double? = nil, reason: String) {
        isAnomaly = assessment == .spike
        evaluated = assessment != .insufficientData
        self.zScore = zScore
        self.reason = reason
    }
}

/// Pure local statistical traffic forecaster & anomaly detector (no LLM dependency).
/// Surfaces `unknown` when sample history is sparse or throughput is near-zero.
public enum TrafficPredictor {
    public static func forecastTimeToQuota(
        remainingBytes: UInt64,
        samples: [ThroughputSample],
        minimumSampleCount: Int = 3,
        minActiveRateBytesPerSec: Double = 10_240.0,
        secondsUntilLocalDayEnds: Double? = nil
    ) -> ForecastResult {
        if remainingBytes == 0 {
            return ForecastResult(
                estimatedSecondsToQuota: 0,
                meanBytesPerSecond: nil,
                confidence: .high,
                reason: "Quota already exhausted"
            )
        }

        // Guard Double precision ceiling (2^53) against clamped UInt64.max values (O4)
        guard remainingBytes < (UInt64(1) << 53) else {
            return ForecastResult(
                estimatedSecondsToQuota: nil,
                meanBytesPerSecond: nil,
                confidence: .unknown,
                reason: "Remaining bytes exceed precise Double range"
            )
        }

        guard samples.count >= minimumSampleCount else {
            return ForecastResult(
                estimatedSecondsToQuota: nil,
                meanBytesPerSecond: nil,
                confidence: .unknown,
                reason: "Insufficient samples (\(samples.count)/\(minimumSampleCount))"
            )
        }

        let rates = samples.map(\.bytesPerSecond)
        let mean = rates.reduce(0, +) / Double(rates.count)
        guard mean >= minActiveRateBytesPerSec else {
            return ForecastResult(
                estimatedSecondsToQuota: nil,
                meanBytesPerSecond: mean,
                confidence: .unknown,
                reason: "Throughput too low for meaningful depletion forecast"
            )
        }

        let variance = rates.reduce(0) { $0 + pow($1 - mean, 2) } / Double(rates.count)
        let stdDev = sqrt(variance)
        let cv = stdDev / mean // coefficient of variation

        let confidence: ForecastConfidence
        if samples.count >= 10 && cv < 0.25 {
            confidence = .high
        } else if cv < 0.60 {
            confidence = .medium
        } else {
            confidence = .low
        }

        let seconds = Double(remainingBytes) / mean
        if let horizon = secondsUntilLocalDayEnds {
            guard horizon.isFinite, horizon > 0 else {
                return ForecastResult(estimatedSecondsToQuota: nil, meanBytesPerSecond: mean,
                                      confidence: .unknown, reason: "Local ledger day boundary unavailable")
            }
            if seconds >= horizon {
                return ForecastResult(estimatedSecondsToQuota: nil, meanBytesPerSecond: mean,
                                      confidence: confidence, reason: "At this rate, the local ledger day ends first",
                                      limit: .localDayEndsFirst)
            }
        }
        return ForecastResult(
            estimatedSecondsToQuota: seconds,
            meanBytesPerSecond: mean,
            confidence: confidence,
            reason: String(format: "Mean %.1f KiB/s (CV %.2f, n=%d)", mean / 1024.0, cv, samples.count)
        )
    }

    public static func detectSpikeAnomaly(
        currentBytesPerSecond: Double?,
        baselineSamples: [ThroughputSample],
        zThreshold: Double = 3.0
    ) -> AnomalyReport {
        guard let currentBytesPerSecond, currentBytesPerSecond.isFinite, currentBytesPerSecond >= 0 else {
            return AnomalyReport(assessment: .insufficientData, reason: "Current throughput not measured")
        }
        let rates = baselineSamples.map(\.bytesPerSecond).filter(\.isFinite)
        guard rates.count >= 5 else {
            return AnomalyReport(assessment: .insufficientData, reason: "Insufficient baseline samples")
        }
        let mean = rates.reduce(0, +) / Double(rates.count)
        let variance = rates.reduce(0) { $0 + pow($1 - mean, 2) } / Double(rates.count)
        let stdDev = sqrt(variance)

        if stdDev < 1.0 {
            let isSpike = currentBytesPerSecond > max(mean * 3.0, 512_000.0)
            return AnomalyReport(
                assessment: isSpike ? .spike : .noSpike,
                reason: isSpike ? "Sudden burst above flat baseline" : "Within flat baseline"
            )
        }

        let z = (currentBytesPerSecond - mean) / stdDev
        let isSpike = z >= zThreshold && currentBytesPerSecond >= 256_000.0
        return AnomalyReport(
            assessment: isSpike ? .spike : .noSpike,
            zScore: z,
            reason: String(format: "z=%.2f (threshold=%.1f)", z, zThreshold)
        )
    }
}
