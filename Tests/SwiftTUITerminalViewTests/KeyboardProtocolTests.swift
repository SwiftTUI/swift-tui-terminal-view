import SwiftTUIRuntime
import Testing

@testable import SwiftTUITerminalView

@Suite("Embedded keyboard protocol", .timeLimit(.minutes(1)))
struct KeyboardProtocolTests {
  @Test("legacy control, option, special keys and application cursor are byte exact")
  func legacy() async {
    let emulator = TerminalEmulator(size: .init(width: 20, height: 4))
    let cases: [(TerminalEmulatorKey, [UInt8])] = [
      (.init(code: .character("c"), modifiers: .control), [3]),
      (.init(code: .character("d"), modifiers: .control), [4]),
      (.init(code: .character(" "), modifiers: .control), [0]),
      (.init(code: .character("界"), modifiers: .option), [27] + Array("界".utf8)),
      (.init(code: .arrowUp, modifiers: [.control, .shift]), Array("\u{1B}[1;6A".utf8)),
      (.init(code: .tab, modifiers: .shift), Array("\u{1B}[Z".utf8)),
      (.init(code: .function(1)), Array("\u{1B}OP".utf8)),
      (.init(code: .function(12), modifiers: .option), Array("\u{1B}[24;3~".utf8)),
      (.init(code: .function(99)), []),
    ]
    for (key, expected) in cases { #expect(await emulator.encode(key: key) == expected) }
    _ = await emulator.feed(Array("\u{1B}[?1h".utf8))
    #expect(await emulator.encode(key: .init(code: .arrowUp)) == Array("\u{1B}OA".utf8))
  }

  @Test("split negotiation, stacks, buffer isolation, reset and honest capability replies")
  func negotiation() async {
    let first = TerminalEmulator(size: .init(width: 20, height: 4))
    let second = TerminalEmulator(size: .init(width: 20, height: 4))
    let controlC = TerminalEmulatorKey(code: .character("c"), modifiers: .control)
    var events: [TerminalEmulatorEvent] = []
    for byte in Array("\u{1B}[>31u\u{1B}[?u".utf8) {
      events += await first.feed([byte])
    }
    #expect(events.contains(.clientReply(Array("\u{1B}[?29u".utf8))))
    #expect(await first.encode(key: controlC) == Array("\u{1B}[99;5u".utf8))
    #expect(await second.encode(key: controlC) == [3])
    #expect(await first.encode(key: .init(code: .character("é"))) == Array("\u{1B}[233;;233u".utf8))
    #expect(await first.encode(key: .init(code: .function(3))) == Array("\u{1B}[13~".utf8))
    _ = await first.feed(Array("\u{1B}[?1049h".utf8))
    #expect(await first.encode(key: controlC) == [3])
    _ = await first.feed(Array("\u{1B}[?1049l".utf8))
    #expect(await first.encode(key: controlC) == Array("\u{1B}[99;5u".utf8))
    _ = await first.feed(Array("\u{1B}[<u".utf8))
    #expect(await first.encode(key: controlC) == [3])
    _ = await first.feed(Array("\u{1B}[>1u".utf8))
    #expect(await first.encode(key: .init(code: .tab, modifiers: .shift)) == Array("\u{1B}[Z".utf8))
    _ = await first.feed(Array("\u{1B}c".utf8))
    #expect(await first.encode(key: controlC) == [3])
  }

  @Test("Classic children never receive a stripped high modifier or an unsupported Control key")
  func classicDrops() async throws {
    let emulator = TerminalEmulator(size: .init(width: 20, height: 4))
    for modifiers in [
      EventModifiers.command, .hyper, .meta, [.command, .ctrl], [.command, .shift],
    ] {
      for key in [Key.character("s"), .arrowLeft, .return, .backspace, .functionKey(2)] {
        let mapped = try #require(TerminalEmulatorKey(event: key, modifiers: modifiers))
        #expect(mapped.legacyByteSequence.isEmpty)
        #expect(await emulator.encode(key: mapped).isEmpty)
      }
    }
    #expect(TerminalEmulatorKey(event: .character("a"), modifiers: .init(rawValue: 64)) == nil)
    #expect(await emulator.encode(key: .init(code: .character("界"), modifiers: .control)).isEmpty)
    #expect(await emulator.encode(key: .init(code: .enter, modifiers: .shift)).isEmpty)
    #expect(await emulator.encode(key: .init(code: .tab, modifiers: .control)).isEmpty)
    _ = await emulator.feed(Array("\u{1B}[>5u".utf8))
    #expect(
      await emulator.encode(key: .init(code: .character("x"), modifiers: .init(rawValue: 64)))
        .isEmpty)
  }

  @Test("A negotiated pane forwards modifiers and layout metadata once, independently per screen")
  func roundTrip() async throws {
    let emulator = TerminalEmulator(size: .init(width: 20, height: 4))
    let query = Array("\u{1B}[?u".utf8)
    let push = Array("\u{1B}[>5u".utf8)
    let pop = Array("\u{1B}[<u".utf8)
    let initial = await emulator.feed(query)
    #expect(
      initial.filter {
        if case .clientReply = $0 { return true }
        return false
      } == [.clientReply(Array("\u{1B}[?0u".utf8))])
    #expect(await emulator.feed(push + query) == [.clientReply(Array("\u{1B}[?5u".utf8))])
    var parser = KeyParser(keyboardProtocol: .kitty)
    for body in [
      "1;9D", "1;10C", "1;13D", "13;9u", "13;2u", "127;3u", "3;5~",
      "97;73u", "122:90:121;202u", "1095::97;9u", "97;49u", "9;5u", "1;64H", "57398;9u",
    ] {
      let bytes = Array("\u{1B}[\(body)".utf8)
      let key = try #require(parser.feed(bytes).first)
      let mapped = try #require(TerminalEmulatorKey(keyPress: key))
      #expect(await emulator.encode(key: mapped) == bytes)
    }
    let repeated = try #require(
      parser.feed(Array("\u{1B}[122:90;10:2u\u{1B}[122:90;10:3u".utf8)).first)
    let mapped = try #require(TerminalEmulatorKey(keyPress: repeated))
    #expect(await emulator.encode(key: mapped) == Array("\u{1B}[122:90;10u".utf8))
    _ = await emulator.feed(Array("\u{1B}[=4;3u".utf8))
    #expect(await emulator.encode(key: mapped) == Array("\u{1B}[122;10u".utf8))
    _ = await emulator.feed(Array("\u{1B}[?1049h".utf8))
    #expect(await emulator.encode(key: mapped).isEmpty)
    _ = await emulator.feed(push)
    #expect(await emulator.encode(key: mapped) == Array("\u{1B}[122:90;10u".utf8))
    _ = await emulator.feed(pop + Array("\u{1B}[?1049l".utf8))
    #expect(await emulator.encode(key: mapped) == Array("\u{1B}[122;10u".utf8))
    _ = await emulator.feed(pop)
    #expect(await emulator.encode(key: mapped).isEmpty)
  }

  @Test("Composition commits once and a reused key does not retain the previous text")
  func committedText() async throws {
    var parser = KeyParser(keyboardProtocol: .kitty)
    let key = try #require(parser.feed(Array("\u{1B}[0;;101:769:98u".utf8)).first)
    var mapped = try #require(TerminalEmulatorKey(keyPress: key))
    let emulator = TerminalEmulator(size: .init(width: 20, height: 4))
    #expect(await emulator.encode(key: mapped) == Array("e\u{301}b".utf8))
    _ = await emulator.feed(Array("\u{1B}[>5u".utf8))
    #expect(await emulator.encode(key: mapped) == Array("e\u{301}b".utf8))
    _ = await emulator.feed(Array("\u{1B}[>31u".utf8))
    #expect(await emulator.encode(key: mapped) == Array("\u{1B}[101;;101:769:98u".utf8))
    mapped.code = .character("x")
    #expect(await emulator.encode(key: mapped) == Array("\u{1B}[120;;120u".utf8))
    let reports = await emulator.feed(Array("\u{1B} G\u{1B}[?u".utf8))
    #expect(reports == [.clientReply([0x9B] + Array("?29u".utf8))])
  }

  @Test(
    "A child PTY sees only safely encoded keys for its own negotiated mode",
    arguments: [false, true])
  func shellDoesNotReceiveStrippedKeys(enhanced: Bool) async throws {
    let negotiation = enhanced ? "\\033[>5u\\033[?u" : ""
    let expected =
      enhanced
      ? ["1b", "5b", "3f", "35", "75", "1b", "5b", "31", "3b", "39", "44"]
      : ["71"]
    let command =
      "stty raw -echo min 0 time 50; printf '\(negotiation)READY '; "
      + "dd bs=1 count=\(expected.count) 2>/dev/null | od -An -tx1"
    let session = TerminalProcessSession(
      command: "/bin/sh", arguments: ["-c", command], initialSize: .init(width: 80, height: 4))
    let events = session.events()
    try await session.start()
    var sent = false
    for await event in events {
      if event == .contentChanged, !sent,
        session.cachedSnapshot.cells.map({ String($0.map(\.character)) }).joined().contains("READY")
      {
        sent = true
        if enhanced {
          await session.send(key: .init(code: .arrowLeft, modifiers: .command))
        } else {
          await session.send(key: .init(code: .character("s"), modifiers: .command))
          await session.send(key: .init(code: .character("q")))
        }
      }
    }
    #expect(sent)
    let text = session.cachedSnapshot.cells.map { String($0.map(\.character)) }.joined()
    let hex = text.split(whereSeparator: \.isWhitespace).suffix(expected.count).map(String.init)
    #expect(hex == expected)
  }

  @Test("negotiated input reaches a real child through the session")
  func childReceivesControl() async throws {
    let session = TerminalProcessSession(
      command: "/bin/sh",
      arguments: [
        "-c", "stty raw -echo; printf '\\033[>1uREADY'; dd bs=1 count=7 2>/dev/null | od -An -tx1",
      ],
      initialSize: .init(width: 80, height: 4)
    )
    let events = session.events()
    try await session.start()
    var sent = false
    for await event in events {
      if event == .contentChanged, !sent,
        session.cachedSnapshot.cells.map({ String($0.map(\.character)) }).joined().contains("READY")
      {
        sent = true
        await session.send(key: .init(code: .character("c"), modifiers: .control))
      }
    }
    #expect(sent)
    let text = session.cachedSnapshot.cells.map { String($0.map(\.character)) }.joined()
    #expect(
      text.split(whereSeparator: \.isWhitespace).suffix(7) == [
        "1b", "5b", "39", "39", "3b", "35", "75",
      ])
  }
}
