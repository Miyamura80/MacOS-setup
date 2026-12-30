import AppKit
import SwiftUI

@main
struct UsageBarMain {
    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            fputs("UsageBar: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        if let flag = CommandLine.arguments.firstIndex(of: "--render-preview"),
           CommandLine.arguments.indices.contains(flag + 1) {
            _ = NSApplication.shared
            let directory = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for provider in UsageProvider.allCases {
                guard provider.image?.isValid == true else { throw UsageError.message("Missing or invalid SVG: \(provider.title)") }
            }
            let model = AppModel(demo: true)
            for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let background = scheme == .dark ? Color(red: 0.12, green: 0.12, blue: 0.12) : Color.white
                let renderer = ImageRenderer(content: UsagePanel(model: model, renderingPreview: true)
                    .environment(\.colorScheme, scheme).background(background))
                renderer.scale = 2
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                    throw UsageError.message("Preview rendering failed")
                }
                try png.write(to: directory.appendingPathComponent("\(name).png"))
            }
            guard let tiff = TrayImage.make(readings: model.readings).tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                throw UsageError.message("Tray preview rendering failed")
            }
            try png.write(to: directory.appendingPathComponent("tray.png"))
            print("Rendered previews; all bundled SVG icons loaded successfully.")
            return
        }
        if CommandLine.arguments.contains("--check-refresh") {
            let model = AppModel()
            for attempt in 1...2 {
                model.refresh(manual: true) // The same action used by the panel's Refresh button.
                let deadline = Date().addingTimeInterval(40)
                while model.refreshing {
                    guard Date() < deadline else { throw UsageError.message("Refresh verification timed out.") }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                for meter in UsageProvider.allCases.flatMap({ $0.visibleMeters(in: model.readings) }) {
                    let reading = model.readings[meter]
                    let result = reading?.error ?? reading?.window.map { "\($0.percentageText) used" } ?? "Unavailable"
                    print("Refresh \(attempt), \(meter.title) \(meter.period): \(result)")
                }
            }
            return
        }
        if CommandLine.arguments.contains("--check") {
            var failed = false
            for provider in UsageProvider.allCases {
                do {
                    let windows: [Meter: UsageWindow]
                    switch provider {
                    case .codex: windows = try await CodexProvider.fetch()
                    case .claude: windows = try await ClaudeProvider.fetch()
                    case .antigravity: windows = try await AntigravityProvider.fetch()
                    }
                    for meter in provider.meters {
                        guard let window = windows[meter] else { continue }
                        let plan = window.plan.map { " (\($0))" } ?? ""
                        print("\(meter.title)\(plan) \(meter.period): \(window.percentageText) used")
                    }
                } catch { print("\(provider.title): \(error.localizedDescription)"); failed = true }
            }
            exit(failed ? 1 : 0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private let model = AppModel(demo: CommandLine.arguments.contains("--demo"), historyStore: .local)
    private var wakeObserver: NSObjectProtocol?
    private var displayTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ApplicationMenu.install(on: .shared)
        item = NSStatusBar.system.statusItem(withLength: 52)
        // Keep the user's placement across launches, including Hidden Bar's divider.
        item.autosaveName = "UsageBarStatusItem"
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: UsagePanel(model: model))
        model.onUpdate = { [weak self] in self?.updateTray() }
        updateTray()
        if CommandLine.arguments.contains("--request-claude-access") {
            model.refreshClaude(allowKeychainPrompt: true)
        }
        model.start()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateTray() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.model.refresh() } }
        if CommandLine.arguments.contains("--preview") || CommandLine.arguments.contains("--request-claude-access") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            togglePopover()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.refreshLoginStatus() }

    @objc private func togglePopover() {
        model.refreshLoginStatus()
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            NSApplication.shared.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func updateTray() {
        let readings = model.readings
        item.button?.image = TrayImage.make(readings: readings)
        let description = UsageProvider.allCases.flatMap { $0.visibleMeters(in: readings) }.map { meter in
            let reading = readings[meter]
            let value = reading?.window.map { "\($0.percentageText) used\(reading?.isStale() == true ? " (stale)" : "")" } ?? "unavailable"
            let plan = reading?.window?.plan.map { " (\($0))" } ?? ""
            return "\(meter.title)\(plan) \(meter.period): \(value)"
        }.joined(separator: "\n")
        item.button?.toolTip = "UsageBar\n" + description
        item.button?.setAccessibilityLabel("UsageBar. " + description)
    }
}

extension Meter {
    var nsColor: NSColor {
        switch self {
        case .codexWeek: return NSColor.systemMint
        case .codexSession: return NSColor.systemGreen
        case .claudeWeek: return NSColor.systemOrange
        case .claudeSession: return NSColor.systemBlue
        case .geminiWeek: return NSColor.systemPurple
        case .geminiSession: return NSColor.systemPink
        }
    }
    var color: Color { Color(nsColor: nsColor) }
}

struct UsagePanel: View {
    @ObservedObject var model: AppModel
    var renderingPreview = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let maxHeight = (NSScreen.main?.visibleFrame.height ?? 900) - 40
            ViewThatFits(in: .vertical) {
                panel(now: context.date).fixedSize(horizontal: false, vertical: true)
                ScrollView { panel(now: context.date) }.frame(height: maxHeight)
            }
            .frame(width: 360, alignment: .top)
            .frame(maxHeight: maxHeight)
        }
        .confirmationDialog("Clear all saved usage history?", isPresented: $model.confirmHistoryClear, titleVisibility: .visible) {
            Button("Clear Usage History", role: .destructive) { model.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes recorded readings and their local backups from this Mac.")
        }
    }

    private func panel(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("usagebar").font(.system(size: 17, weight: .semibold, design: .rounded))
                Spacer()
                if model.demo { Text("Preview").font(.caption).foregroundStyle(.secondary) }
                if model.refreshing { ProgressView().controlSize(.small).scaleEffect(0.75).frame(width: 20) }
                Group {
                    Button { model.refresh(manual: true) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).help("Refresh usage").accessibilityLabel("Refresh usage")
                        .disabled(model.demo)
                }
            }
            .padding(.bottom, 14)
            HStack(spacing: 5) {
                Text("Usage history").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                ForEach(UsageHistoryRange.allCases, id: \.self) { range in
                    Button(range.rawValue) { model.historyRange = range; model.historySelection = nil }
                        .buttonStyle(.plain).font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.primary.opacity(model.historyRange == range ? 0.10 : 0), in: Capsule())
                        .accessibilityLabel("Show \(range.rawValue) usage history")
                }
            }
            .help("Percent of quota used. Up to 30 days of readings stored on this Mac. Select a graph to inspect a reading.")
            .padding(.bottom, 11)
            UsageHistoryChart(model: model, now: max(now, model.history.samples.last?.date ?? now))
                .padding(.bottom, 11)
            Divider().padding(.bottom, 11)
            ForEach(UsageProvider.allCases) { provider in
                let meters = provider.visibleMeters(in: model.readings)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        BrandIcon(provider: provider).accessibilityHidden(true)
                        Text(provider.title).font(.system(size: 13, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        if let plan = provider.plan(in: model.readings) {
                            Text(plan).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                                .lineLimit(1).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.primary.opacity(0.06), in: Capsule())
                        }
                        Spacer(minLength: 0)
                        if let checked = meters.compactMap({ model.readings[$0]?.fetchedAt }).min() {
                            Text("Updated \(checked.formatted(date: .omitted, time: .shortened))")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        if provider == .claude {
                            Button(model.claudeNeedsSignIn ? "Reconnect…" : "Sign in…") { model.signInToClaude() }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(.primary.opacity(0.06), in: Capsule())
                                .disabled(model.demo || model.openingClaudeSignIn)
                                .help("Sign in to your Claude subscription using Claude Code")
                                .accessibilityLabel("Sign in to Claude")
                        }
                    }
                    ForEach(meters) { meter in
                        UsageRow(meter: meter, reading: model.readings[meter] ?? Reading(),
                                 now: now, loading: model.isRefreshing(provider),
                                 showError: meter == meters.first ||
                                    meters.first.flatMap { model.readings[$0]?.error } != model.readings[meter]?.error)
                    }
                    if provider == .claude, model.claudeNeedsAccess {
                        Button("Allow Keychain Access…") { model.refreshClaude(allowKeychainPrompt: true) }
                            .controlSize(.small).disabled(model.refreshingClaude)
                    }
                    if provider == .claude, let message = model.claudeSignInMessage {
                        Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if provider == .claude, model.claudeSignInNeedsCode {
                        TextField("Paste authorization code", text: $model.claudeSignInCode)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Claude authorization code")
                            .onSubmit { model.submitClaudeSignInCode() }
                        Button("Finish sign-in") { model.submitClaudeSignInCode() }
                            .controlSize(.small).disabled(model.claudeSignInCode.isEmpty)
                    }
                    if provider == .claude, model.openingClaudeSignIn {
                        Button("Cancel sign-in") { model.cancelClaudeSignIn() }.controlSize(.small)
                    }
                }
                .padding(.bottom, 11)
                if provider != UsageProvider.allCases.last { Divider().padding(.bottom, 11) }
            }
            Divider()
            HStack {
                Text(model.demo ? "Sample data" : "Percent used · checks every 5 min")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                if renderingPreview {
                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                } else {
                    Menu {
                        Toggle("Launch at Login", isOn: Binding(get: { model.loginEnabled }, set: { model.setLaunchAtLogin($0) }))
                        Divider()
                        Button("Codex Usage…") { open("https://chatgpt.com/codex/settings/usage") }
                        Button("Claude Usage…") { open("https://claude.ai/settings/usage") }
                        Divider()
                        Menu("Mark Plan Change") {
                            ForEach(UsageProvider.allCases) { provider in
                                Button(provider.title) { model.markPlanChange(provider) }
                                    .disabled(model.isRefreshing(provider))
                            }
                        }.disabled(model.demo)
                        Button("Clear Usage History", role: .destructive) { model.confirmHistoryClear = true }.disabled(model.demo)
                        Divider()
                        Button("Quit UsageBar") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().help("Options").accessibilityLabel("Options")
                }
            }.padding(.top, 12)
            if let error = model.loginError {
                Text(error).font(.caption).foregroundStyle(.orange).padding(.top, 10)
            }
            if let error = model.historyError {
                Text(error).font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            }
        }
        .padding(16)
    }

    private func open(_ address: String) { NSWorkspace.shared.open(URL(string: address)!) }

}

private struct UsageRow: View {
    let meter: Meter
    let reading: Reading
    let now: Date
    let loading: Bool
    let showError: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(meter.period).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                Text(reading.window?.percentageText ?? "—")
                    .font(.system(size: 17, weight: .medium, design: .rounded)).monospacedDigit()
                    .foregroundStyle(reading.isStale(at: now) ? Color.secondary : Color.primary)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.08))
                    if let window = reading.window {
                        Capsule().fill(reading.isStale(at: now) ? Color.secondary : meter.color)
                            .frame(width: geometry.size.width * window.used / 100)
                    }
                }
            }
            .frame(height: 6)
            .accessibilityLabel("\(meter.title) \(meter.period) usage")
            .accessibilityValue(reading.window.map { "\(Int($0.used.rounded())) percent used" } ?? "Unavailable")
            if let error = reading.error, showError {
                Text(error).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let window = reading.window {
                HStack(alignment: .firstTextBaseline) {
                    if let reset = window.resetsAt {
                        Text(UsageTime.resetCountdown(reset, now: now))
                        Spacer(minLength: 8)
                        Text(UsageTime.resetTimestamp(reset))
                    } else {
                        Text("Reset time unavailable")
                    }
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .help(UsageTime.details(reset: window.resetsAt, fetched: reading.fetchedAt))
                if reading.isStale(at: now) {
                    Text("Stale reading").font(.system(size: 10)).foregroundStyle(.orange)
                }
            } else if reading.error == nil {
                Text(loading ? "Checking usage…" : "Waiting for usage")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }
}
