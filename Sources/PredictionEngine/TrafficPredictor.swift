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

public struct ForecastResult: Codable, Sendable, Equatable {
    public let estimatedSecondsToQuota: Double?
    public let meanBytesPerSecond: Double?
    public let confidence: ForecastConfidence
    public let reason: String

    public init(
        estimatedSecondsToQuota: Double?,
        meanBytesPerSecond: Double?,
        confidence: ForecastConfidence,
        reason: String
    ) {
        self.estimatedSecondsToQuota = estimatedSecondsToQuota
        self.meanBytesPerSecond = meanBytesPerSecond
        self.confidence = confidence
        self.reason = reason
    }
}

public struct AnomalyReport: Codable, Sendable, Equatable {
    public let isAnomaly: Bool
    public let zScore: Double?
    public let reason: String
}

/// Pure local statistical traffic forecaster & anomaly detector (no LLM dependency).
/// Surfaces `unknown` when sample history is sparse or throughput is near-zero.
public enum TrafficPredictor {
    public static func forecastTimeToQuota(
        remainingBytes: UInt64,
        samples: [ThroughputSample],
        minimumSampleCount: Int = 3,
        minActiveRateBytesPerSec: Double = 10_240.0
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
        return ForecastResult(
            estimatedSecondsToQuota: seconds,
            meanBytesPerSecond: mean,
            confidence: confidence,
            reason: String(format: "Mean %.1f KiB/s (CV %.2f, n=%d)", mean / 1024.0, cv, samples.count)
        )
    }

    public static func detectSpikeAnomaly(
        currentBytesPerSecond: Double,
        baselineSamples: [ThroughputSample],
        zThreshold: Double = 3.0
    ) -> AnomalyReport {
        guard baselineSamples.count >= 5 else {
            return AnomalyReport(isAnomaly: false, zScore: nil, reason: "Insufficient baseline samples")
        }

        let rates = baselineSamples.map(\.bytesPerSecond)
        let mean = rates.reduce(0, +) / Double(rates.count)
        let variance = rates.reduce(0) { $0 + pow($1 - mean, 2) } / Double(rates.count)
        let stdDev = sqrt(variance)

        if stdDev < 1.0 {
            let isSpike = currentBytesPerSecond > max(mean * 3.0, 512_000.0)
            return AnomalyReport(
                isAnomaly: isSpike,
                zScore: nil,
                reason: isSpike ? "Sudden burst above flat baseline" : "Within flat baseline"
            )
        }

        let z = (currentBytesPerSecond - mean) / stdDev
        let isSpike = z >= zThreshold && currentBytesPerSecond >= 256_000.0
        return AnomalyReport(
            isAnomaly: isSpike,
            zScore: z,
            reason: String(format: "z=%.2f (threshold=%.1f)", z, zThreshold)
        )
    }
}
