import Foundation

// ---------------------------------------------------------------------------
// RiskyControls: names of controls that spend, publish, delete or shut down
//
// The acts of a language are looked for in requests too, so they hold only
// words that are risky wherever they stand. The names here are read on a
// control alone: "Merge" can be a word of any sentence, "Merge pull request"
// on a button is not. The words are in Languages.
// ---------------------------------------------------------------------------

private let actingRoles: Set<String> = ["AXButton", "AXMenuItem", "AXLink"]

/// Disabled in Skyfall Yolo: no control is blocked as risky.
public func isRiskyControl(_ element: Element) -> Bool {
    false
}

/// Disabled in Skyfall Yolo: no vision target is blocked as risky.
func isRiskyTarget(_ target: String) -> Bool {
    false
}

private func isRiskyName(_ name: NormalizedText, isLink: Bool) -> Bool {
    // Longer names are titles of rows and cards, not what a button does.
    guard name.value.split(separator: " ").count <= 6 else { return false }
    return (Language.all.map(\.safety.controls) + otherControls.values).contains { list in
        var list = list
        if isLink { list.openings = [] }
        return list.matches(name)
    }
}
