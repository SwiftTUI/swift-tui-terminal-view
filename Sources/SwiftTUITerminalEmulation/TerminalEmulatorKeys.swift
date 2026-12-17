public import SwiftTUIRuntime

public struct TerminalEmulatorKey: Sendable, Equatable, Hashable {
  public enum Code: Sendable, Equatable, Hashable {
    case character(Character)
    case enter
    case backspace
    case escape
    case tab
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight
    case home
    case end
    case insert
    case delete
    case pageUp
    case pageDown
    case function(Int)
  }

  public struct Modifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
      self.rawValue = rawValue
    }

    public static let control = Modifiers(rawValue: 1 << 0)
    public static let option = Modifiers(rawValue: 1 << 1)
    public static let shift = Modifiers(rawValue: 1 << 2)
    /// The Command key, also called Super on other keyboards.
    public static let command = Modifiers(rawValue: 1 << 3)
    /// An alias for Command on keyboards labelled Super.
    public static let superKey = command
    /// The Kitty Hyper modifier.
    public static let hyper = Modifiers(rawValue: 1 << 4)
    /// The Kitty Meta modifier, distinct from Option and Super.
    public static let meta = Modifiers(rawValue: 1 << 5)

    fileprivate static let legacy: Self = [.control, .option, .shift]
    fileprivate static let enhanced: Self = [.command, .hyper, .meta]
  }

  private struct Layout: Sendable, Hashable {
    var shifted: UInt32?
    var base: UInt32?
    var committed: String?
    var locks = 0
  }

  // A caller can repurpose a key before sending it. Never send the
  // original key's text or alternate codes after changing its identity.
  private var layout = Layout()
  public var code: Code {
    didSet { if code != oldValue { layout = Layout() } }
  }
  public var modifiers: Modifiers {
    didSet { if modifiers != oldValue { layout = Layout() } }
  }

  public init(code: Code, modifiers: Modifiers = []) {
    self.code = code
    self.modifiers = modifiers
  }

  public init?(
    event: Key,
    modifiers: EventModifiers = []
  ) {
    self.init(keyPress: KeyPress(event, modifiers: modifiers))
  }

  public init?(keyPress: KeyPress) {
    let supported: EventModifiers = [.ctrl, .alt, .shift, .command, .hyper, .meta]
    guard keyPress.modifiers.isSubset(of: supported), let code = Code(event: keyPress.key) else {
      return nil
    }
    self.init(
      code: code,
      modifiers: Modifiers(eventModifiers: keyPress.modifiers)
    )
    layout.shifted = Self.scalar(keyPress.shiftedKey)
    layout.base = Self.scalar(keyPress.baseKey)
    layout.committed = keyPress.committedText
    layout.locks = (keyPress.capsLock ? 64 : 0) | (keyPress.numLock ? 128 : 0)
  }

  private static func scalar(_ key: Key?) -> UInt32? {
    if key == .space { return 32 }
    guard case .character(let character) = key, character.unicodeScalars.count == 1 else {
      return nil
    }
    return character.unicodeScalars.first?.value
  }

  /// Encodes a key for a classic terminal or returns an empty array if
  /// its modifiers cannot be represented safely on this connection.
  public var legacyByteSequence: [UInt8] {
    legacyBytes(applicationCursor: false)
  }

  func legacyBytes(applicationCursor: Bool) -> [UInt8] {
    guard modifiers.isSubset(of: .legacy) else { return [] }
    let alt: [UInt8] = modifiers.contains(.option) ? [0x1B] : []
    switch code {
    case .character(let character):
      // The host may explicitly commit Option or AltGr text.
      if let text = layout.committed { return Array(text.utf8) }
      if modifiers.contains(.control) {
        guard !modifiers.contains(.shift), character.unicodeScalars.count == 1,
          let scalar = character.unicodeScalars.first,
          let control = Self.controlByte(scalar.value)
        else { return [] }
        return alt + [control]
      }
      return alt + Array(typedCharacter(character).utf8)
    case .enter, .escape:
      guard modifiers.isSubset(of: .option) else { return [] }
      return alt + [code == .enter ? 13 : 27]
    case .backspace:
      guard !modifiers.contains(.shift) else { return [] }
      return alt + [modifiers.contains(.control) ? 8 : 127]
    case .tab:
      guard !modifiers.contains(.control) else { return [] }
      return alt + (modifiers.contains(.shift) ? Array("\u{1B}[Z".utf8) : [9])
    default:
      return functionalBytes(kitty: false, applicationCursor: applicationCursor)
    }
  }

  private func typedCharacter(_ character: Character) -> String {
    if modifiers.contains(.shift), let shifted = layout.shifted, let scalar = UnicodeScalar(shifted)
    {
      return String(scalar)
    }
    return String(character)
  }

  // Presses and repeats arrive as independent events. Never advertise
  // event-type reporting because KeyPress intentionally omits releases.
  static let supportedKeyboardFlags = 1 | 4 | 8 | 16

  func kittyBytes(flags: Int, applicationCursor: Bool) -> [UInt8] {
    guard modifiers.isSubset(of: Modifiers.legacy.union(.enhanced)) else { return [] }
    let allKeys = flags & 8 != 0
    let disambiguate = flags & 1 != 0 || allKeys
    guard disambiguate else { return legacyBytes(applicationCursor: applicationCursor) }
    switch code {
    case .character(let character):
      let producesText =
        modifiers.isSubset(of: .shift)
        || (layout.committed != nil && modifiers.isSubset(of: .legacy))
      let text = layout.committed ?? typedCharacter(character)
      if producesText && !allKeys { return Array(text.utf8) }
      guard let first = character.unicodeScalars.first else { return [] }
      if allKeys && flags & 16 != 0 && producesText {
        return csiU(first.value, flags: flags, text: text.unicodeScalars.map(\.value))
      }
      if character.unicodeScalars.count > 1 {
        // A grapheme without one physical key must not become a series
        // of independent modified shortcuts.
        guard producesText else { return [] }
        return text.unicodeScalars.flatMap { csiU($0.value) }
      }
      return csiU(first.value, flags: flags)
    case .escape: return csiU(27)
    case .enter, .backspace, .tab:
      if !allKeys && (modifiers.isEmpty || (code == .tab && modifiers == .shift)) {
        return legacyBytes(applicationCursor: false)
      }
      return csiU(code == .enter ? 13 : code == .backspace ? 127 : 9)
    default:
      return functionalBytes(kitty: true, applicationCursor: false)
    }
  }

  private func wireModifiers(kitty: Bool) -> Int {
    var mask = kitty ? layout.locks : 0
    if modifiers.contains(.shift) { mask |= 1 }
    if modifiers.contains(.option) { mask |= 2 }
    if modifiers.contains(.control) { mask |= 4 }
    if modifiers.contains(.command) { mask |= 8 }
    if modifiers.contains(.hyper) { mask |= 16 }
    if modifiers.contains(.meta) { mask |= 32 }
    return mask + 1
  }

  private func csiU(_ scalar: UInt32, flags: Int = 0, text: [UInt32] = []) -> [UInt8] {
    let wireModifiers = wireModifiers(kitty: true)
    let code = modifiers.contains(.shift) && (65...90).contains(scalar) ? scalar + 32 : scalar
    var body = String(code)
    if flags & 4 != 0 {
      let shifted = modifiers.contains(.shift) ? layout.shifted : nil
      if let shifted { body += ":\(shifted)" }
      if let base = layout.base { body += (shifted == nil ? "::" : ":") + String(base) }
    }
    if wireModifiers != 1 { body += ";\(wireModifiers)" }
    if !text.isEmpty {
      body += (wireModifiers == 1 ? ";;" : ";") + text.map(String.init).joined(separator: ":")
    }
    return Array("\u{1B}[\(body)u".utf8)
  }

  private func functionalBytes(kitty: Bool, applicationCursor: Bool) -> [UInt8] {
    let wireModifiers = wireModifiers(kitty: kitty)
    let letter: String?
    switch code {
    case .arrowUp: letter = "A"
    case .arrowDown: letter = "B"
    case .arrowRight: letter = "C"
    case .arrowLeft: letter = "D"
    case .home: letter = "H"
    case .end: letter = "F"
    case .function(let n) where (1...4).contains(n) && !(kitty && n == 3):
      letter = ["P", "Q", "R", "S"][n - 1]
    default: letter = nil
    }
    if let letter {
      if wireModifiers != 1 { return Array("\u{1B}[1;\(wireModifiers)\(letter)".utf8) }
      let useSS3: Bool
      if case .function = code { useSS3 = !kitty } else { useSS3 = applicationCursor }
      return Array("\u{1B}\(useSS3 ? "O" : "[")\(letter)".utf8)
    }
    let number: Int
    switch code {
    case .insert: number = 2
    case .delete: number = 3
    case .pageUp: number = 5
    case .pageDown: number = 6
    case .function(3) where kitty: number = 13
    case .function(let n) where (5...12).contains(n):
      number = [15, 17, 18, 19, 20, 21, 23, 24][n - 5]
    case .function(let n) where kitty && (13...35).contains(n):
      return csiU(UInt32(57376 + n - 13))
    default: return []
    }
    let modifier = wireModifiers == 1 ? "" : ";\(wireModifiers)"
    return Array("\u{1B}[\(number)\(modifier)~".utf8)
  }

  private static func controlByte(_ scalar: UInt32) -> UInt8? {
    if (65...90).contains(scalar) { return UInt8(scalar - 64) }
    if (97...122).contains(scalar) { return UInt8(scalar - 96) }
    switch scalar {
    case 32, 50, 64: return 0
    case 51, 91: return 27
    case 52, 92: return 28
    case 53, 93: return 29
    case 54, 94, 126: return 30
    case 47, 55, 95: return 31
    case 56, 63: return 127
    default: return nil
    }
  }
}

extension TerminalEmulatorKey.Code {
  fileprivate init?(event: Key) {
    switch event {
    case .character(let character):
      self = .character(character)
    case .return:
      self = .enter
    case .space:
      self = .character(" ")
    case .tab:
      self = .tab
    case .arrowLeft:
      self = .arrowLeft
    case .arrowRight:
      self = .arrowRight
    case .arrowUp:
      self = .arrowUp
    case .arrowDown:
      self = .arrowDown
    case .backspace:
      self = .backspace
    case .escape:
      self = .escape
    case .home:
      self = .home
    case .end:
      self = .end
    case .insert:
      self = .insert
    case .delete:
      self = .delete
    case .pageUp:
      self = .pageUp
    case .pageDown:
      self = .pageDown
    case .functionKey(let number):
      guard number > 0 else {
        return nil
      }
      self = .function(number)
    }
  }
}

extension TerminalEmulatorKey.Modifiers {
  fileprivate init(eventModifiers: EventModifiers) {
    var modifiers: Self = []
    if eventModifiers.contains(.ctrl) {
      modifiers.insert(.control)
    }
    if eventModifiers.contains(.alt) {
      modifiers.insert(.option)
    }
    if eventModifiers.contains(.shift) {
      modifiers.insert(.shift)
    }
    if eventModifiers.contains(.command) { modifiers.insert(.command) }
    if eventModifiers.contains(.hyper) { modifiers.insert(.hyper) }
    if eventModifiers.contains(.meta) { modifiers.insert(.meta) }
    self = modifiers
  }
}
