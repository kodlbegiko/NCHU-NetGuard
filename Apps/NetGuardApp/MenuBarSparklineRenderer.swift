import AppKit
import Foundation

public enum MenuBarDisplayStyle: String, CaseIterable, Identifiable, Sendable {
    case sparklineSpeed = "sparkline_speed"
    case sparklineSpeedAndQuota = "sparkline_speed_quota"
    case compactQuota = "compact_quota"

    public var id: String { rawValue }

    public func title(for lang: AppLanguage) -> String {
        switch (self, lang) {
        case (.sparklineSpeed, .zhHant): return "即時雙色波形＋雙行網速"
        case (.sparklineSpeed, .en): return "Live Sparkline + Dual Speed"
        case (.sparklineSpeedAndQuota, .zhHant): return "波形＋網速＋剩餘配額"
        case (.sparklineSpeedAndQuota, .en): return "Sparkline + Speed + Quota"
        case (.compactQuota, .zhHant): return "精簡配額文字（最省電）"
        case (.compactQuota, .en): return "Compact Quota Only (Lowest Power)"
        }
    }
}

/// Ultra-lightweight CoreGraphics renderer for the macOS menu bar mirrored dual-color sparkline
/// (magenta upload bars going UP, blue download bars going DOWN) plus stacked 2-line speed readout.
/// Renders in < 0.1 ms without SwiftUI Chart overhead.
@MainActor
public enum MenuBarSparklineRenderer {
    private static let barCount = 15
    private static let barWidth: CGFloat = 2.0
    private static let barGap: CGFloat = 1.0
    private static let uploadMagenta = NSColor(srgbRed: 0.88, green: 0.34, blue: 0.98, alpha: 0.95)
    private static let downloadBlue = NSColor(srgbRed: 0.16, green: 0.64, blue: 1.0, alpha: 0.95)
    private static let speedFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    private static let quotaFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .semibold)

    public static func render(
        points: [LiveTrendPoint],
        txBytesPerSec: Double,
        rxBytesPerSec: Double,
        quotaLabel: String?
    ) -> NSImage {
        let recent = Array(points.suffix(barCount))
        let upText = "↑ \(formatCompactBitsPerSec(txBytesPerSec))"
        let dnText = "↓ \(formatCompactBitsPerSec(rxBytesPerSec))"

        let measureAttrs: [NSAttributedString.Key: Any] = [.font: speedFont]
        let upWidth = (upText as NSString).size(withAttributes: measureAttrs).width
        let dnWidth = (dnText as NSString).size(withAttributes: measureAttrs).width
        let speedColumnWidth = max(56.0, ceil(max(upWidth, dnWidth)) + 2.0)

        let quotaColumnWidth: CGFloat = {
            guard let q = quotaLabel, !q.isEmpty else { return 0.0 }
            let qW = (q as NSString).size(withAttributes: [.font: quotaFont]).width
            return ceil(qW) + 12.0
        }()

        let graphWidth = CGFloat(barCount) * (barWidth + barGap) - barGap
        let gapAfterGraph: CGFloat = 5.0
        let totalWidth = graphWidth + gapAfterGraph + speedColumnWidth + quotaColumnWidth
        let height: CGFloat = 22.0

        // Compute dynamic scale with a gentle floor (8 KB/s = 64 kbps) so idle noise stays subtle
        let maxRate = max(
            8_000.0,
            recent.reduce(0.0) { max($0, max($1.rxBytesPerSec, $1.txBytesPerSec)) }
        )

        let image = NSImage(size: NSSize(width: totalWidth, height: height), flipped: false) { _ in
            let midY: CGFloat = 11.0
            let maxHalfHeight: CGFloat = 8.5

            // 1. Draw mirrored dual-color sparkline bars (left-aligned, oldest -> newest)
            let startIdx = max(0, barCount - recent.count)
            for slot in 0..<barCount {
                let x = CGFloat(slot) * (barWidth + barGap)
                let pt: LiveTrendPoint? = (slot >= startIdx) ? recent[slot - startIdx] : nil
                let tx = pt?.txBytesPerSec ?? 0
                let rx = pt?.rxBytesPerSec ?? 0

                // Square-root compression keeps both kbps and Mbps traffic visually readable
                let txNorm = tx > 0 ? min(1.0, sqrt(tx / maxRate)) : 0.0
                let rxNorm = rx > 0 ? min(1.0, sqrt(rx / maxRate)) : 0.0

                let upH = max(1.2, CGFloat(txNorm) * maxHalfHeight)
                let dnH = max(1.2, CGFloat(rxNorm) * maxHalfHeight)

                uploadMagenta.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: midY + 0.4, width: barWidth, height: upH), xRadius: 0.7, yRadius: 0.7).fill()

                downloadBlue.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: midY - 0.4 - dnH, width: barWidth, height: dnH), xRadius: 0.7, yRadius: 0.7).fill()
            }

            // 2. Draw stacked 2-line speed readout adapting automatically to light/dark macOS menu bar
            let textColor = NSColor.labelColor
            let textX = graphWidth + gapAfterGraph
            let attrs: [NSAttributedString.Key: Any] = [
                .font: speedFont,
                .foregroundColor: textColor
            ]
            (upText as NSString).draw(at: NSPoint(x: textX, y: 10.6), withAttributes: attrs)
            (dnText as NSString).draw(at: NSPoint(x: textX, y: 0.4), withAttributes: attrs)

            // 3. Optional quota suffix on far right
            if let q = quotaLabel, !q.isEmpty {
                let divX = textX + speedColumnWidth + 2.0
                textColor.withAlphaComponent(0.28).setFill()
                NSRect(x: divX, y: 4.0, width: 1.0, height: 14.0).fill()

                let qAttrs: [NSAttributedString.Key: Any] = [
                    .font: quotaFont,
                    .foregroundColor: textColor
                ]
                (q as NSString).draw(at: NSPoint(x: divX + 5.0, y: 4.5), withAttributes: qAttrs)
            }

            return true
        }
        image.isTemplate = false
        return image
    }

    private static func formatCompactBitsPerSec(_ bytesPerSec: Double) -> String {
        let bps = max(0, bytesPerSec) * 8.0
        if bps >= 1_000_000_000 {
            return String(format: "%.1f Gbps", bps / 1_000_000_000.0)
        } else if bps >= 100_000_000 {
            return String(format: "%.0f Mbps", bps / 1_000_000.0)
        } else if bps >= 1_000_000 {
            return String(format: "%.1f Mbps", bps / 1_000_000.0)
        } else if bps >= 1_000 {
            return String(format: "%.0f kbps", bps / 1_000.0)
        } else {
            return String(format: "%.0f bps", bps)
        }
    }
}
