import SwiftUI
import Charts

struct UsageHistoryChart: View {
    @ObservedObject var model: AppModel
    let now: Date

    private func legend(_ provider: UsageProvider) -> some View {
        let snapshot = model.history.snapshot(for: provider, range: model.historyRange, now: now,
                                              selection: model.historySelection)
        let name = provider == .antigravity ? "Gemini" : provider.title
        let plan = snapshot.values.first?.plan.map { " · " + $0 } ?? ""
        return VStack(alignment: .leading, spacing: 3) {
            Text(name + plan).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            ForEach(provider.meters) { meter in
                HStack(spacing: 4) {
                    Circle().fill(meter.color).frame(width: 6, height: 6)
                    Text(meter.period)
                    Spacer(minLength: 1)
                    if let sample = snapshot[meter] {
                        Text("\(sample.used.formatted(.number.precision(.fractionLength(0...1))))%").monospacedDigit()
                    } else {
                        Text("—")
                    }
                }.font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if model.historySelection != nil, let date = snapshot.values.first?.date {
                Text(date.formatted(date: .omitted, time: .shortened)).font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let series = Dictionary(uniqueKeysWithValues: Meter.allCases.map {
            ($0, model.history.points(for: $0, range: model.historyRange, now: now))
        })
        let changed = series.values.contains { $0.contains(where: \.startsSegment) }
        VStack(alignment: .leading, spacing: 9) {
            if series.values.allSatisfy(\.isEmpty) {
                Text("History starts with your first successful check")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 110)
                    .background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
            } else {
                Chart {
                    ForEach(Meter.allCases) { meter in
                        let points = series[meter] ?? []
                        ForEach(points) { point in
                            LineMark(x: .value("Time", point.sample.date), y: .value("Used", point.sample.used),
                                     series: .value("Series", point.series))
                                .foregroundStyle(meter.color).lineStyle(StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                                .accessibilityLabel("\(meter.title) \(meter.period)")
                            if point.startsSegment {
                                PointMark(x: .value("Time", point.sample.date), y: .value("Used", point.sample.used))
                                    .foregroundStyle(meter.color).symbol(.diamond).symbolSize(46)
                                    .accessibilityLabel("\(meter.title) \(meter.period) quota changed")
                            } else if point.endsSegment {
                                PointMark(x: .value("Time", point.sample.date), y: .value("Used", point.sample.used))
                                    .foregroundStyle(meter.color).symbolSize(18)
                                    .accessibilityLabel("\(meter.title) \(meter.period)")
                            }
                        }
                    }
                    if let selection = model.historySelection, selection >= now.addingTimeInterval(-model.historyRange.duration), selection <= now {
                        RuleMark(x: .value("Selected time", selection))
                            .foregroundStyle(.secondary.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                }
                .chartXScale(domain: now.addingTimeInterval(-model.historyRange.duration)...now)
                .chartYScale(domain: 0...100)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                        AxisValueLabel(format: model.historyRange == .day ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day(),
                                       centered: false, anchor: .topTrailing)
                            .font(.system(size: 8))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                        AxisGridLine().foregroundStyle(.primary.opacity(0.06))
                        AxisValueLabel { if let percent = value.as(Int.self) { Text("\(percent)%").font(.system(size: 8)) } }
                    }
                }
                .chartXSelection(value: $model.historySelection)
                .frame(height: 108)
                .accessibilityLabel("Weekly and five-hour usage history for Codex, Claude and Gemini")
            }
            HStack(alignment: .top, spacing: 16) {
                ForEach(UsageProvider.allCases) { provider in legend(provider) }
            }
            HStack {
                Text(model.historySelection.map { "\($0.formatted(date: .abbreviated, time: .shortened)) · nearest readings" }
                     ?? "\(model.historyRange.rawValue) history · percent of each quota used")
                Spacer(minLength: 2)
                if changed { Text("◆ Quota changed") }
            }.font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }
}
