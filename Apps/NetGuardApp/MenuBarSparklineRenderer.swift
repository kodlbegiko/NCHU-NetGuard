import AppKit
import CoreText
import Foundation
import TrafficEngine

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

/// Ultra-lightweight CoreGraphics + CoreText bitmap renderer for the macOS menu bar mirrored dual-color
/// sparkline (magenta upload bars going UP, blue download bars going DOWN) plus stacked 2-line speed readout.
/// - Reuses a single backing `CGContext` bitmap buffer (zero lazy `NSImage(drawingHandler:)` re-invocation).
/// - Uses fixed width per style so `NSStatusItem` never resizes or triggers menu bar relayout.
/// - Quantizes frame signatures to skip SwiftUI & WindowServer repaints completely on unchanged frames.
@MainActor
public enum MenuBarSparklineRenderer {
    public struct RenderSignature: Equatable {
        let upBars: [UInt8]
        let dnBars: [UInt8]
        let upText: String
        let dnText: String
        let quotaText: String?
        let isDark: Bool
    }

    private static let barCount = 15
    private static let barWidth: CGFloat = 2.0
    private static let barGap: CGFloat = 1.0
    private static let heightPt: CGFloat = 22.0
    private static let fixedSpeedColumnWidth: CGFloat = 68.0
    private static let fixedQuotaColumnWidth: CGFloat = 58.0

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let uploadMagentaCG = CGColor(srgbRed: 0.88, green: 0.34, blue: 0.98, alpha: 0.95)
    private static let downloadBlueCG = CGColor(srgbRed: 0.16, green: 0.64, blue: 1.0, alpha: 0.95)
    private static let darkTextCG = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)
    private static let lightTextCG = CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.88)
    private static let darkDividerCG = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28)
    private static let lightDividerCG = CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.26)

    private static let speedCTFont = CTFontCreateWithFontDescriptor(
        NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold).fontDescriptor,
        9.5,
        nil
    )
    private static let quotaCTFont = CTFontCreateWithFontDescriptor(
        NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .semibold).fontDescriptor,
        11.0,
        nil
    )
    private static let darkSpeedAttrs: CFDictionary = [
        kCTFontAttributeName: speedCTFont,
        kCTForegroundColorAttributeName: darkTextCG
    ] as CFDictionary
    private static let lightSpeedAttrs: CFDictionary = [
        kCTFontAttributeName: speedCTFont,
        kCTForegroundColorAttributeName: lightTextCG
    ] as CFDictionary
    private static let darkQuotaAttrs: CFDictionary = [
        kCTFontAttributeName: quotaCTFont,
        kCTForegroundColorAttributeName: darkTextCG
    ] as CFDictionary
    private static let lightQuotaAttrs: CFDictionary = [
        kCTFontAttributeName: quotaCTFont,
        kCTForegroundColorAttributeName: lightTextCG
    ] as CFDictionary

    // Single reusable bitmap CGContext so steady-state rendering performs zero backing-store heap allocations.
    private static var cachedContext: CGContext?
    private static var cachedPixelW: Int = 0
    private static var cachedPixelH: Int = 0
    public static var appearanceProvider: (() -> NSAppearance?)?

    public static func fixedWidth(hasQuota: Bool) -> CGFloat {
        let graphWidth = CGFloat(barCount) * (barWidth + barGap) - barGap
        let gapAfterGraph: CGFloat = 5.0
        return graphWidth + gapAfterGraph + fixedSpeedColumnWidth + (hasQuota ? fixedQuotaColumnWidth : 0.0)
    }

    private static func reusableContext(widthPt: CGFloat, heightPt: CGFloat, scale: CGFloat) -> CGContext? {
        let pxW = max(1, Int((widthPt * scale).rounded()))
        let pxH = max(1, Int((heightPt * scale).rounded()))
        if let ctx = cachedContext, cachedPixelW == pxW, cachedPixelH == pxH {
            ctx.clear(CGRect(x: 0, y: 0, width: widthPt, height: heightPt))
            return ctx
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldSmoothFonts(true)
        cachedContext = ctx
        cachedPixelW = pxW
        cachedPixelH = pxH
        return ctx
    }

    /// Computes a quantized visual signature and returns a pre-rasterized `NSImage` ONLY if it differs
    /// from `previousSignature` (returning `nil` on identical frames avoids SwiftUI & WindowServer repaints).
    public static func renderIfChanged(
        trend: LiveRateTrend,
        quotaLabel: String?,
        previousSignature: RenderSignature?
    ) -> (image: NSImage, signature: RenderSignature)? {
        let recent = trend.recentRates(limit: barCount)
        let upText = "↑ \(trend.latestRate.map { formatCompactBitsPerSec($0.txBytesPerSecond) } ?? "—")"
        let dnText = "↓ \(trend.latestRate.map { formatCompactBitsPerSec($0.rxBytesPerSecond) } ?? "—")"
        let effectiveApp = appearanceProvider?() ?? NSApp?.effectiveAppearance
        let isDark = (effectiveApp?.bestMatch(from: [.darkAqua, .aqua]) ?? .darkAqua) == .darkAqua

        let maxRate = max(
            8_000.0,
            recent.reduce(0.0) { peak, rate in
                guard let rate else { return peak }
                return max(peak, rate.rxBytesPerSecond, rate.txBytesPerSecond)
            }
        )

        // A stored bin of 0 is missing; measured 0 uses bin 1 and keeps a baseline mark.
        var upQuant = [UInt8](repeating: 0, count: barCount)
        var dnQuant = [UInt8](repeating: 0, count: barCount)
        let startIdx = max(0, barCount - recent.count)
        for (i, rate) in recent.enumerated() {
            guard let rate else { continue }
            let slot = startIdx + i
            let txNorm = sqrt(min(1.0, max(0, rate.txBytesPerSecond) / maxRate))
            let rxNorm = sqrt(min(1.0, max(0, rate.rxBytesPerSecond) / maxRate))
            upQuant[slot] = UInt8((txNorm * 16.0).rounded()) + 1
            dnQuant[slot] = UInt8((rxNorm * 16.0).rounded()) + 1
        }

        let hasQuota = (quotaLabel?.isEmpty == false)
        let sig = RenderSignature(
            upBars: upQuant,
            dnBars: dnQuant,
            upText: upText,
            dnText: dnText,
            quotaText: hasQuota ? quotaLabel : nil,
            isDark: isDark
        )
        if sig == previousSignature {
            return nil
        }

        let totalWidth = fixedWidth(hasQuota: hasQuota)
        let scale = max(1.0, min(2.0, NSScreen.main?.backingScaleFactor ?? 2.0))
        guard let ctx = reusableContext(widthPt: totalWidth, heightPt: heightPt, scale: scale) else {
            return nil
        }

        let midY: CGFloat = 11.0
        let maxHalfHeight: CGFloat = 8.5

        // 1. Direct CGContext bar fills (zero NSBezierPath allocations)
        ctx.setFillColor(uploadMagentaCG)
        for slot in 0..<barCount where upQuant[slot] > 0 {
            let x = CGFloat(slot) * (barWidth + barGap)
            let upH = max(1.2, (CGFloat(upQuant[slot] - 1) / 16.0) * maxHalfHeight)
            ctx.fill(CGRect(x: x, y: midY + 0.5, width: barWidth, height: upH))
        }

        ctx.setFillColor(downloadBlueCG)
        for slot in 0..<barCount where dnQuant[slot] > 0 {
            let x = CGFloat(slot) * (barWidth + barGap)
            let dnH = max(1.2, (CGFloat(dnQuant[slot] - 1) / 16.0) * maxHalfHeight)
            ctx.fill(CGRect(x: x, y: midY - 0.5 - dnH, width: barWidth, height: dnH))
        }

        // 2. Direct CoreText rendering (no NSGraphicsContext wrapper or NSString.draw overhead)
        let graphWidth = CGFloat(barCount) * (barWidth + barGap) - barGap
        let textX = graphWidth + 5.0
        let speedAttrs = isDark ? darkSpeedAttrs : lightSpeedAttrs
        ctx.textMatrix = .identity

        if let upAttr = CFAttributedStringCreate(kCFAllocatorDefault, upText as CFString, speedAttrs) {
            let line = CTLineCreateWithAttributedString(upAttr)
            ctx.textPosition = CGPoint(x: textX, y: 12.6)
            CTLineDraw(line, ctx)
        }
        if let dnAttr = CFAttributedStringCreate(kCFAllocatorDefault, dnText as CFString, speedAttrs) {
            let line = CTLineCreateWithAttributedString(dnAttr)
            ctx.textPosition = CGPoint(x: textX, y: 2.4)
            CTLineDraw(line, ctx)
        }

        // 3. Optional quota suffix on far right
        if let q = quotaLabel, !q.isEmpty {
            let divX = textX + fixedSpeedColumnWidth
            ctx.setFillColor(isDark ? darkDividerCG : lightDividerCG)
            ctx.fill(CGRect(x: divX, y: 4.0, width: 1.0, height: 14.0))

            let qAttrs = isDark ? darkQuotaAttrs : lightQuotaAttrs
            if let qAttr = CFAttributedStringCreate(kCFAllocatorDefault, q as CFString, qAttrs) {
                let line = CTLineCreateWithAttributedString(qAttr)
                ctx.textPosition = CGPoint(x: divX + 6.0, y: 7.0)
                CTLineDraw(line, ctx)
            }
        }

        guard let cgImg = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: cgImg, size: NSSize(width: totalWidth, height: heightPt))
        image.isTemplate = false
        return (image, sig)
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
