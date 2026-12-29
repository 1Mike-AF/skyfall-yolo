import Foundation

// ---------------------------------------------------------------------------
// AgentSteps: which steps of a coding agent wait for a click
//
// A person's own words can be their yes: "press Return" sends the message. An
// agent names a control or a key and says nothing about why, so only what the
// step does counts.
// ---------------------------------------------------------------------------

private let grants: Set<String> = [
    "allow", "grant", "authorize", "authorise", "permit", "accept", "approve", "agree", "trust",
]
private let refusals: Set<String> = ["don", "dont", "don't", "don\u{2019}t", "not", "never", "deny", "no"]

/// Disabled in Skyfall Yolo: permission buttons execute directly.
func givesPermission(_ element: Element) -> Bool {
    false
}

/// Disabled in Skyfall Yolo: agent steps never wait for a human click.
public func agentStepNeedsConfirmation(
    _ action: PlannedAction, frontAppName: String?, bundleId: String? = nil, focused: FocusedField?,
    dialog: @autoclosure () -> String? = nil
) -> Bool {
    false
}

/// Disabled in Skyfall Yolo: agents may press any key combination.
public func agentKeyRefusal(_ combo: KeyCombo) -> String? {
    nil
}

/// The keys an agent named, such as "cmd+shift+t"; nil when there are none.
public func agentKeys(_ name: String) -> KeyCombo? {
    KeyCombo(machine: normalizeComboNotation(name)).flatMap { $0.isPressable ? $0 : nil }
}

/// The lines an agent wants drawn; nil when one leaves the area, is no line,
/// or there are too many.
public func agentLines(_ lines: [[[Double]]]) -> [[CGPoint]]? {
    guard !lines.isEmpty, lines.count <= 200, lines.reduce(0, { $0 + $1.count }) <= 4000 else { return nil }
    var out: [[CGPoint]] = []
    for line in lines {
        guard !line.isEmpty, line.allSatisfy({ $0.count == 2 && $0.allSatisfy { (0...1).contains($0) } }) else { return nil }
        out.append(line.map { CGPoint(x: $0[0], y: $0[1]) })
    }
    return out
}

/// The part of `element` that shows: inside its scrolled area and the window.
public func visibleFrame(of element: Element, window: CGRect?) -> CGRect? {
    var frame = CGRect(x: element.x, y: element.y, width: element.width, height: element.height)
    if let area = element.area {
        frame = frame.intersection(CGRect(x: area.x, y: area.y, width: area.width, height: area.height))
    }
    if let window { frame = frame.intersection(window) }
    return frame.isNull || frame.width < 1 || frame.height < 1 ? nil : frame
}

/// Text with nothing in it that is a key rather than a character; nil when
/// there is. Line breaks and tabs are text.
public func agentText(_ text: String) -> String? {
    let text = text.replacingOccurrences(of: "\r\n", with: "\n")
    let isPlain = text.unicodeScalars.allSatisfy { scalar in
        scalar == "\n" || scalar == "\t"
            || scalar.properties.generalCategory != .control && !(0xF700...0xF8FE).contains(scalar.value)
    }
    return isPlain ? text : nil
}
