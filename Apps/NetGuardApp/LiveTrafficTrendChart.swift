import Charts
import SwiftUI
import TrafficEngine

/// Shared by the popover and Dashboard. Independent line runs do not bridge missed observations.
struct LiveTrafficTrendChart: View {
    let points: [LiveRateTrend.Point]
    let download: Color
    let upload: Color

    var body: some View {
        Chart {
            ForEach(points) { point in
                LineMark(
                    x: .value("Seconds", point.secondsFromLatest),
                    y: .value("Download (kbps)", point.rate.rxBytesPerSecond * 8 / 1_000),
                    series: .value("Series", "Download-\(point.segment)")
                )
                .foregroundStyle(download)
                .lineStyle(StrokeStyle(lineWidth: 2))
                .symbol(.circle)
                .symbolSize(6)

                LineMark(
                    x: .value("Seconds", point.secondsFromLatest),
                    y: .value("Upload (kbps)", point.rate.txBytesPerSecond * 8 / 1_000),
                    series: .value("Series", "Upload-\(point.segment)")
                )
                .foregroundStyle(upload)
                .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3]))
                .symbol(.circle)
                .symbolSize(6)
            }
        }
        .chartXScale(domain: (-LiveRateTrend.windowSeconds)...0.0)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
    }
}
