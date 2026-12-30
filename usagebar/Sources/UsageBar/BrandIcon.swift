import AppKit
import SwiftUI

extension UsageProvider {
    private var iconName: String {
        switch self {
        case .codex: return "chatgpt"
        case .claude: return "claude"
        case .antigravity: return "gemini-cli"
        }
    }

    var image: NSImage? { Self.images[self] }
    // SwiftPM 6.1 and 6.4 generate different Bundle.module lookups. A packaged app
    // always owns its resource bundle; command-line builds keep it beside the executable.
    private static let resourceBundle: Bundle? = {
        for base in [Bundle.main.resourceURL, Bundle.main.bundleURL] {
            guard let base else { continue }
            if let bundle = Bundle(url: base.appendingPathComponent("UsageBar_UsageBar.bundle")) { return bundle }
        }
        return nil
    }()
    private static let images: [Self: NSImage] = Dictionary(uniqueKeysWithValues: allCases.compactMap { provider in
        guard let url = resourceBundle?.url(forResource: provider.iconName, withExtension: "svg", subdirectory: "Icons"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = provider == .codex
        return (provider, image)
    })
}

struct BrandIcon: View {
    let provider: UsageProvider

    var body: some View {
        Group {
            if let image = provider.image {
                Image(nsImage: image)
                    .resizable()
                    .renderingMode(provider == .codex ? .template : .original)
                    .interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "chart.bar.fill").resizable().scaledToFit()
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityLabel(provider.title)
    }
}

enum TrayImage {
    static func make(readings: [Meter: Reading]) -> NSImage {
        let image = NSImage(size: NSSize(width: 42, height: 20), flipped: false) { _ in
            for provider in UsageProvider.allCases {
                let center: CGFloat
                switch provider {
                case .codex: center = 16.5
                case .claude: center = 10
                case .antigravity: center = 3.5
                }
                let iconRect = NSRect(x: 1, y: center - 3.5, width: 7, height: 7)
                provider.image?.draw(in: iconRect)
                if provider == .codex {
                    // Tint the ChatGPT SVG to match the current menu bar appearance.
                    NSColor.labelColor.setFill()
                    iconRect.fill(using: .sourceAtop)
                }
                let meters = provider.visibleMeters(in: readings)
                for (index, meter) in meters.enumerated() {
                    let offset = (CGFloat(meters.count - 1) / 2 - CGFloat(index)) * 3
                    let track = NSRect(x: 11, y: center + offset - 1, width: 31, height: 2)
                    NSColor.labelColor.withAlphaComponent(0.18).setFill()
                    NSBezierPath(roundedRect: track, xRadius: 1, yRadius: 1).fill()
                    let reading = readings[meter]
                    if let window = reading?.window {
                        let stale = reading?.isStale() ?? true
                        (stale ? NSColor.secondaryLabelColor : meter.nsColor).setFill()
                        if window.used > 0 {
                            NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY,
                                width: max(1, track.width * window.used / 100), height: track.height),
                                xRadius: 1, yRadius: 1).fill()
                        }
                        if stale {
                            NSColor.labelColor.setFill()
                            NSBezierPath(ovalIn: NSRect(x: track.maxX - track.height, y: track.minY, width: track.height, height: track.height)).fill()
                        }
                    } else {
                        NSColor.secondaryLabelColor.setFill()
                        NSBezierPath(roundedRect: NSRect(x: track.midX - 3, y: track.minY, width: 6, height: track.height),
                                     xRadius: 1, yRadius: 1).fill()
                    }
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
