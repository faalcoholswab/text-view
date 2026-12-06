enum TextWordBoundary {
    static func isRunCharacter(_ character: Character) -> Bool {
        guard character.isLetter || character.isNumber, let scalar = character.unicodeScalars.first else { return false }
        if scalar.properties.isIdeographic { return false }
        switch scalar.value {
        case 0x3040...0x30ff, 0x31f0...0x31ff, 0xff66...0xff9f, 0x1aff0...0x1b16f: return false
        default: return true
        }
    }

    static let joiners = Set<Character>("'’‐‑-")
    static let numericJoiners = Set<Character>(".,．，")
}
