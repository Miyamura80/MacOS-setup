import AppKit

@MainActor
private final class EditingResponder: NSResponder {
    var received: String?
    @objc func paste(_ sender: Any?) { received = "paste" }
    @objc func copy(_ sender: Any?) { received = "copy" }
    @objc func cut(_ sender: Any?) { received = "cut" }
    override func selectAll(_ sender: Any?) { received = "selectAll" }
    @objc func undo(_ sender: Any?) { received = "undo" }
    @objc func redo(_ sender: Any?) { received = "redo" }
}

extension UsageChecks {
    @MainActor
    static func editingShortcuts() throws {
        let app = NSApplication.shared
        let oldMenu = app.mainMenu
        let oldResponder = app.nextResponder
        defer { app.mainMenu = oldMenu; app.nextResponder = oldResponder }
        let responder = EditingResponder()
        app.nextResponder = responder
        ApplicationMenu.install(on: app)
        guard let menu = app.mainMenu else { throw Failure(description: "Missing application menu") }
        for (key, modifiers, action) in [("v", NSEvent.ModifierFlags.command, "paste"),
                                        ("c", .command, "copy"), ("x", .command, "cut"),
                                        ("a", .command, "selectAll"), ("z", .command, "undo"),
                                        ("z", [.command, .shift], "redo")] {
            responder.received = nil
            let characters = modifiers.contains(.shift) ? key.uppercased() : key
            let keyCode: UInt16 = ["a": 0, "z": 6, "x": 7, "c": 8, "v": 9][key]!
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                              timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                                              charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else {
                throw Failure(description: "Could not construct shortcut event")
            }
            menu.update()
            try expect(menu.performKeyEquivalent(with: event), "Handle Command-\(key) through the application menu")
            try expect(responder.received == action, "Send \(action) to the responder chain without accessing the real clipboard")
        }
    }
}
