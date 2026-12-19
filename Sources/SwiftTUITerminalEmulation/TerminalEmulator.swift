public import SwiftTUIRuntime
@unsafe @preconcurrency import SwiftTerm

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

public actor TerminalEmulator {
  private let terminal: Terminal
  private let delegate: EmulatorDelegate
  private var generation: UInt64 = 0
  private var cachedGrid: ForeignGrid?
  private var viewportTop: Int?
  private var reservedReflowRow = false
  private var epoch: UInt64 = 0
  private var framer = TerminalControlFramer()
  private var graphics = TerminalGraphicsStore()
  private var notifications = TerminalNotificationParser()
  /// The probe report, after its CSI introducer, of the mouse encoding the backend applied
  /// after the last observation.
  private var mouseEncodingReport: [UInt8]

  public init(size: CellSize, scrollbackLimit: Int = 2_000) {
    let delegate = EmulatorDelegate()
    let terminal = Terminal(
      delegate: delegate,
      options: TerminalOptions(
        cols: size.width, rows: size.height, scrollback: max(0, min(100_000, scrollbackLimit)))
    )
    terminal.silentLog = true
    terminal.registerOscHandler(code: 133) { _ in }
    self.delegate = delegate
    self.terminal = terminal
    self.mouseEncodingReport = Self.mouseEncodingReport(of: terminal, delegate: delegate)
  }

  public func feed(_ bytes: [UInt8]) -> [TerminalEmulatorEvent] {
    for chunk in framer.feed(bytes) {
      let previousBuffer = ObjectIdentifier(terminal.buffer)
      switch chunk {
      case .terminal(let bytes):
        guard let bytes = TerminalBackendSequenceFilter.filtered(bytes) else { break }
        terminal.feed(byteArray: bytes)
        recordMouseEncodingChange(after: bytes)
      case .erase(let bytes):
        graphics.clear(alternate: terminal.isCurrentBufferAlternate)
        terminal.feed(byteArray: bytes)
      case .reset:
        epoch &+= 1
        viewportTop = nil
        cachedGrid = nil
        for notification in notifications.reset() { delegate.record(.notification(notification)) }
        graphics.clear()
        terminal.feed(byteArray: [27, 99])
        recordMouseEncodingChange()
      case .osc(let bytes):
        if bytes.starts(with: [57, 57, 59]) {
          if let notification = notifications.parse(bytes) {
            delegate.record(.notification(notification))
          }
        } else {
          terminal.feed(byteArray: [27, 93] + bytes + [7])
        }
      case .apc(let bytes):
        let row =
          terminal.buffer.totalLinesTrimmed + terminal.getTopVisibleRow()
          + terminal.getCursorLocation().y
        if let reply = graphics.kitty(
          bytes, row: row, column: terminal.getCursorLocation().x,
          alternate: terminal.isCurrentBufferAlternate)
        {
          delegate.record(.clientReply(reply))
        }
      case .dcs(let bytes):
        if let normalized = TerminalSixelPreflight.normalized(bytes) {
          let row =
            terminal.buffer.totalLinesTrimmed + terminal.getTopVisibleRow()
            + terminal.getCursorLocation().y
          let column = terminal.getCursorLocation().x
          terminal.feed(byteArray: normalized)
          for bitmap in delegate.drainBitmaps() {
            graphics.addSixel(
              rgba: bitmap.bytes, width: bitmap.width, height: bitmap.height, row: row,
              column: column, alternate: terminal.isCurrentBufferAlternate)
          }
        } else if !TerminalSixelPreflight.isSixel(bytes) {
          terminal.feed(byteArray: [27, 80] + bytes + [27, 92])
        }
      }
      if ObjectIdentifier(terminal.buffer) != previousBuffer {
        releaseReflowRowIfVisible()
        epoch &+= 1
        viewportTop = nil
        cachedGrid = nil
        graphics.clear(alternate: true)
      }
    }
    graphics.evict(
      before: terminal.buffer.totalLinesTrimmed, alternate: terminal.isCurrentBufferAlternate)
    generation &+= 1
    return delegate.drainEvents()
  }

  public func snapshot() -> ForeignGrid {
    let cols = terminal.cols
    let rows = terminal.rows
    let size = CellSize(width: cols, height: rows)
    let needsFullSnapshot = cachedGrid?.size != size
    let range = terminal.getUpdateRange()
    if !needsFullSnapshot && range == nil, let cachedGrid {
      return cachedGrid
    }
    var cells = cachedGrid?.cells ?? []
    if needsFullSnapshot {
      cells = Array(repeating: [], count: rows)
    }

    for y in 0..<rows
    where needsFullSnapshot || (range.map { y >= $0.startY && y <= $0.endY } ?? false) {
      var row: [RasterCell] = []
      row.reserveCapacity(cols)
      for x in 0..<cols {
        guard let charData = terminal.getCharData(col: x, row: y) else {
          row.append(.empty)
          continue
        }
        var cell = Self.rasterCell(from: charData, terminal: terminal)
        if charData.width == 0, x > 0, row.last?.spanWidth == 2 {
          cell.continuationLeadX = x - 1
        }
        row.append(cell)
      }
      cells[y] = row
    }

    let grid = ForeignGrid(size: size, cells: cells)
    cachedGrid = grid
    terminal.clearUpdateRange()
    return grid
  }

  /// Captures the frame and its ordering token in one actor operation.
  public func captureSnapshot() -> TerminalSnapshot {
    let oldest = terminal.buffer.totalLinesTrimmed
    let liveTop = oldest + terminal.getTopVisibleRow()
    let top = max(oldest, min(liveTop, viewportTop ?? liveTop))
    if viewportTop != nil { viewportTop = top }
    let grid: ForeignGrid
    if viewportTop == nil {
      grid = snapshot()
    } else {
      var cells: [[RasterCell]] = []
      for y in 0..<terminal.rows {
        let line = terminal.getScrollInvariantLine(row: top + y)
        var row: [RasterCell] = []
        for x in 0..<terminal.cols {
          guard let line, x < line.count else {
            row.append(.empty)
            continue
          }
          var cell = Self.rasterCell(from: line[x], terminal: terminal)
          if line[x].width == 0, x > 0, row.last?.spanWidth == 2 { cell.continuationLeadX = x - 1 }
          row.append(cell)
        }
        cells.append(row)
      }
      grid = ForeignGrid(size: CellSize(width: terminal.cols, height: terminal.rows), cells: cells)
    }
    return TerminalSnapshot(
      generation: generation, grid: grid,
      wrappedRows: (0..<terminal.rows).map {
        terminal.getScrollInvariantLine(row: top + $0)?.isWrapped ?? false
      },
      firstRow: top, retainedRows: oldest...max(oldest, liveTop + terminal.rows - 1),
      epoch: epoch, buffer: terminal.isCurrentBufferAlternate ? .alternate : .normal,
      isFollowingOutput: viewportTop == nil, mouseTracking: terminal.mouseMode != .off,
      graphics: graphics.snapshot(top: top, alternate: terminal.isCurrentBufferAlternate),
      caret: CellPoint(
        x: terminal.getCursorLocation().x, y: liveTop + terminal.getCursorLocation().y)
    )
  }

  public func resize(_ size: CellSize) {
    generation &+= 1
    epoch &+= 1
    viewportTop = nil
    cachedGrid = nil
    graphics.clear()
    // SwiftTerm can advance the normal buffer's origin by one past its capacity
    // when narrowing with zero history (STUI-1260). Give reflow room for that
    // row, then trim it through the backend so the origin follows the cells.
    if size.width < terminal.cols && terminal.options.scrollback == 0 {
      terminal.changeScrollback(1)
      reservedReflowRow = true
    }
    terminal.resize(cols: size.width, rows: size.height)
    releaseReflowRowIfVisible()
    delegate.record(.sizeReported(CellSize(width: terminal.cols, height: terminal.rows)))
  }

  // SwiftTerm defers normal-buffer reflow while the alternate screen is active.
  // Restore the limit before the next input chunk or snapshot sees that buffer.
  private func releaseReflowRowIfVisible() {
    guard reservedReflowRow, !terminal.isCurrentBufferAlternate else { return }
    terminal.changeScrollback(0)
    reservedReflowRow = false
  }

  /// Moves the viewport without changing the child's live cursor or display buffer.
  /// Negative values move toward older output. Alternate-screen history is disabled.
  public func scroll(by lines: Int) {
    guard !terminal.isCurrentBufferAlternate else { return }
    let oldest = terminal.buffer.totalLinesTrimmed
    let liveTop = oldest + terminal.getTopVisibleRow()
    let current = viewportTop ?? liveTop
    let delta = max(-100_000, min(100_000, lines))
    viewportTop = max(oldest, min(liveTop, current + delta))
    generation &+= 1
  }

  public func resumeFollowingOutput() {
    viewportTop = nil
    generation &+= 1
  }

  public func encode(key: TerminalEmulatorKey) -> [UInt8] {
    key.kittyBytes(
      flags: terminal.keyboardEnhancementFlags.rawValue
        & TerminalEmulatorKey.supportedKeyboardFlags,
      applicationCursor: terminal.applicationCursor
    )
  }

  public func encode(paste: String) -> [UInt8] {
    let bytes = Array(paste.utf8)
    guard terminal.bracketedPasteMode else {
      return bytes
    }
    return EscapeSequences.bracketedPasteStart + bytes + EscapeSequences.bracketedPasteEnd
  }

  public func send(mouse: TerminalEmulatorMouse) -> [UInt8] {
    // SwiftTerm adds 33 for UTF-8 and 1 for SGR and URXVT. Leave
    // room for either offset and never send a negative byte.
    let x = min(max(mouse.cell.x, 0), Int.max - 33)
    let y = min(max(mouse.cell.y, 0), Int.max - 33)
    let pixel = Self.pixelPosition(of: CellPoint(x: x, y: y))
    switch mouse.kind {
    case .cancelled:
      // Terminal mouse protocols have no cancellation packet. In particular,
      // do not synthesize a release that a child app could treat as a click.
      return []
    case .down(let button):
      terminal.sendEvent(
        buttonFlags: buttonFlags(for: button, release: false, modifiers: mouse.modifiers),
        x: x,
        y: y,
        pixelX: pixel.x,
        pixelY: pixel.y
      )
    case .up(let button):
      terminal.sendEvent(
        buttonFlags: buttonFlags(for: button, release: true, modifiers: mouse.modifiers),
        x: x,
        y: y,
        pixelX: pixel.x,
        pixelY: pixel.y
      )
    case .dragged(let button):
      terminal.sendMotion(
        buttonFlags: buttonFlags(for: button, release: false, modifiers: mouse.modifiers),
        x: x,
        y: y,
        pixelX: pixel.x,
        pixelY: pixel.y
      )
    case .moved:
      terminal.sendMotion(
        buttonFlags: buttonFlags(for: .primary, release: true, modifiers: mouse.modifiers),
        x: x,
        y: y,
        pixelX: pixel.x,
        pixelY: pixel.y
      )
    case .scrolled(let deltaX, let deltaY):
      guard deltaX != 0 || deltaY != 0 else {
        return []
      }
      let button = scrollButton(deltaX: deltaX, deltaY: deltaY)
      terminal.sendEvent(
        buttonFlags: buttonFlags(for: button, release: false, modifiers: mouse.modifiers),
        x: x,
        y: y,
        pixelX: pixel.x,
        pixelY: pixel.y
      )
    }

    return delegate.drainClientReplyBytes()
  }

  /// SGR-Pixels (1016) reports positions in pixels; the other encodings ignore them. An
  /// event carries only its cell, so report that cell's top-left pixel in the virtual
  /// cell behind pixel-size reports and graphics extents. Saturate instead of trapping.
  private static func pixelPosition(of cell: CellPoint) -> (x: Int, y: Int) {
    func scaled(_ value: Int, by size: Int) -> Int {
      let (product, overflow) = value.multipliedReportingOverflow(by: size)
      // SwiftTerm converts these zero-based inputs to one-based coordinates.
      return overflow ? .max - 1 : min(product, .max - 1)
    }
    let size = TerminalGraphicsStore.virtualCell
    return (scaled(cell.x, by: size.width), scaled(cell.y, by: size.height))
  }

  private func buttonFlags(
    for button: TerminalEmulatorMouse.Button,
    release: Bool,
    modifiers: EventModifiers
  ) -> Int {
    terminal.encodeButton(
      button: buttonNumber(for: button),
      release: release,
      shift: modifiers.contains(.shift),
      meta: modifiers.contains(.alt),
      control: modifiers.contains(.ctrl)
    )
  }

  private func buttonNumber(for button: TerminalEmulatorMouse.Button) -> Int {
    switch button {
    case .primary:
      return 0
    case .middle:
      return 1
    case .secondary:
      return 2
    case .wheelUp:
      return 4
    case .wheelDown:
      return 5
    }
  }

  private func scrollButton(deltaX: Int, deltaY: Int) -> TerminalEmulatorMouse.Button {
    if deltaY < 0 || deltaX < 0 {
      return .wheelUp
    }
    return .wheelDown
  }

  /// Publishes a change of the mouse encoding the backend applies after `sequence`.
  ///
  /// The backend notifies tracking changes but not its encoding, which only DECSET and
  /// DECRST change, at the final `h` or `l` of a CSI. The framer delivers each sequence
  /// as the backend dispatches it, so observing the encoding after such a sequence, and
  /// after the backend's notifications for it, publishes what the backend applied in
  /// input order, whatever the read boundaries.
  private func recordMouseEncodingChange(after sequence: [UInt8]) {
    guard sequence.count >= 3, sequence[0] == 27, sequence[1] == 91, let final = sequence.last,
      final == 104 || final == 108
    else { return }
    recordMouseEncodingChange()
  }

  /// Publishes a change of the encoding the backend applies: `.sgr` when the encoding
  /// becomes SGR or SGR-Pixels, `.disabled` when it changes from either to another one.
  private func recordMouseEncodingChange() {
    let report = Self.mouseEncodingReport(of: terminal, delegate: delegate)
    guard report != mouseEncodingReport else { return }
    let wasSGR = Self.isSGRReport(mouseEncodingReport)
    mouseEncodingReport = report
    if Self.isSGRReport(report) {
      delegate.record(.mouseModeChanged(.sgr))
    } else if wasSGR {
      delegate.record(.mouseModeChanged(.disabled))
    }
  }

  /// The encoding is private to the backend, but each report it writes is shaped only by
  /// that encoding after its CSI introducer, which is `ESC [`, or `0x9B` while the child
  /// selects 8-bit replies (S8C1T or DECSCL). The probe returns what follows the
  /// introducer, so a change of reply controls alone is not a change of encoding. A press
  /// at cell (199, 0) and pixel (0, 0) tells all five apart: X10 `M` with one byte per
  /// coordinate, UTF-8 with two for this column, SGR `<0;200;1M`, SGR-Pixels `<0;1;1M` and
  /// URXVT `32;200;1M`. The report is captured, never published.
  private static func mouseEncodingReport(
    of terminal: Terminal, delegate: EmulatorDelegate
  ) -> [UInt8] {
    let report = delegate.capturingClientReplies {
      terminal.sendEvent(buttonFlags: 0, x: 199, y: 0, pixelX: 0, pixelY: 0)
    }
    if report.starts(with: [27, 91]) { return Array(report.dropFirst(2)) }
    if report.first == 0x9B { return Array(report.dropFirst()) }
    return report
  }

  private static func isSGRReport(_ report: [UInt8]) -> Bool {
    report.first == 60
  }

  private static func rasterCell(
    from charData: CharData,
    terminal: Terminal
  ) -> RasterCell {
    let attribute = charData.attribute
    let style = rasterStyle(from: attribute)
    let storedCharacter = terminal.getCharacter(for: charData)
    let character: Character =
      attribute.style.contains(.invisible) || isEmptyCellCharacter(storedCharacter)
      ? " "
      : storedCharacter

    return RasterCell(
      character: character,
      spanWidth: max(1, Int(charData.width)),
      style: style?.isDefault == true ? nil : style,
      hyperlink: (charData.getPayload() as? String).flatMap(hyperlinkDestination(from:))
    )
  }

  /// The backend stores the OSC 8 text after `8;`, which is `params;URI`. The
  /// destination is the URI alone; an empty URI ends the link.
  private static func hyperlinkDestination(from payload: String) -> String? {
    guard let separator = payload.firstIndex(of: ";") else { return nil }
    let destination = payload[payload.index(after: separator)...]
    return destination.isEmpty ? nil : String(destination)
  }

  private static func isEmptyCellCharacter(_ character: Character) -> Bool {
    character.unicodeScalars.count == 1
      && character.unicodeScalars.first?.value == 0
  }

  private static func rasterStyle(from attribute: Attribute) -> ResolvedTextStyle? {
    var foregroundColor = color(from: attribute.fg)
    var backgroundColor = color(from: attribute.bg)
    var emphasis = TextStyle.TextEmphasis()

    if attribute.style.contains(.inverse) {
      // Swapping is exact only for two concrete colors. A default color cannot
      // be named in the opposite role, so keep reverse video as an attribute.
      if foregroundColor != nil, backgroundColor != nil {
        swap(&foregroundColor, &backgroundColor)
      } else {
        emphasis.insert(.reverse)
      }
    }

    if attribute.style.contains(.bold) {
      emphasis.insert(.bold)
    }
    if attribute.style.contains(.dim) {
      emphasis.insert(.faint)
    }
    if attribute.style.contains(.italic) {
      emphasis.insert(.italic)
    }
    if attribute.style.contains(.blink) {
      emphasis.insert(.blink)
    }

    let underlineStyle: TextLineStyle? =
      attribute.style.contains(.underline)
      ? TextLineStyle(
        pattern: textLinePattern(from: attribute.underlineStyle),
        color: attribute.underlineColor.flatMap(color(from:))
      )
      : nil

    let strikethroughStyle: TextLineStyle? =
      attribute.style.contains(.crossedOut)
      ? TextLineStyle()
      : nil

    let style = ResolvedTextStyle(
      foregroundColor: foregroundColor,
      backgroundColor: backgroundColor,
      emphasis: emphasis,
      underlineStyle: underlineStyle,
      strikethroughStyle: strikethroughStyle
    )
    return style.isDefault ? nil : style
  }

  private static func textLinePattern(from style: UnderlineStyle) -> TextLineStyle.Pattern {
    switch style {
    case .none, .single:
      return .solid
    case .double:
      return .double
    case .curly:
      return .curly
    case .dotted:
      return .dot
    case .dashed:
      return .dash
    }
  }

  private static func color(from color: SwiftTerm.Attribute.Color) -> SwiftTUICore.Color? {
    switch color {
    case .defaultColor, .defaultInvertedColor:
      return nil
    case .trueColor(let red, let green, let blue):
      return SwiftTUICore.Color(
        red: Double(red) / 255,
        green: Double(green) / 255,
        blue: Double(blue) / 255
      )
    case .ansi256(let code):
      return ansiColor(code)
    }
  }

  private static func ansiColor(_ code: UInt8) -> SwiftTUICore.Color {
    let base: [SwiftTUICore.Color] = [
      .black, .red, .green, .yellow, .blue, .magenta, .cyan, .white,
      .gray, .red, .green, .yellow, .blue, .magenta, .cyan, .white,
    ]
    if code < 16 {
      return base[Int(code)]
    }

    if code < 232 {
      let index = Int(code) - 16
      let red = index / 36
      let green = (index / 6) % 6
      let blue = index % 6
      return SwiftTUICore.Color(
        red: ansiCubeLevel(red),
        green: ansiCubeLevel(green),
        blue: ansiCubeLevel(blue)
      )
    }

    let shade = Double(8 + (Int(code) - 232) * 10) / 255
    return SwiftTUICore.Color(white: shade)
  }

  private static func ansiCubeLevel(_ component: Int) -> Double {
    component == 0 ? 0 : Double(55 + component * 40) / 255
  }
}

private final class EmulatorDelegate: TerminalDelegate {
  private var events: [TerminalEmulatorEvent] = []
  private var capturedReplies: [UInt8]?

  func record(_ event: TerminalEmulatorEvent) {
    events.append(event)
  }

  /// Returns the replies the backend sends during `body` instead of publishing them.
  func capturingClientReplies(_ body: () -> Void) -> [UInt8] {
    capturedReplies = []
    body()
    let replies = capturedReplies ?? []
    capturedReplies = nil
    return replies
  }

  func drainEvents() -> [TerminalEmulatorEvent] {
    let drained = events
    events.removeAll(keepingCapacity: true)
    return drained
  }

  func drainClientReplyBytes() -> [UInt8] {
    var bytes: [UInt8] = []
    events.removeAll { event in
      guard case .clientReply(let replyBytes) = event else {
        return false
      }
      bytes.append(contentsOf: replyBytes)
      return true
    }
    return bytes
  }

  struct Bitmap {
    let bytes: [UInt8]
    let width: Int
    let height: Int
  }
  private var bitmaps: [Bitmap] = []

  func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
    guard TerminalGraphicsStore.validDimensions(width, height), bytes.count == width * height * 4
    else { return }
    bitmaps.append(Bitmap(bytes: bytes, width: width, height: height))
  }

  func drainBitmaps() -> [Bitmap] {
    let result = bitmaps
    bitmaps.removeAll()
    return result
  }

  func setTerminalTitle(source: Terminal, title: String) {
    events.append(.titleChanged(title))
  }

  func hostCurrentDirectoryUpdated(source: Terminal) {
    if let directory = source.hostCurrentDirectory {
      events.append(.workingDirectoryChanged(directory))
    }
  }

  func send(source: Terminal, data: ArraySlice<UInt8>) {
    if capturedReplies != nil {
      capturedReplies?.append(contentsOf: data)
      return
    }
    // SwiftTerm owns the incremental parser and the per-buffer negotiation stacks.
    // Mask its query response to the information this host-facing key API supplies.
    let prefix: [UInt8] = data.first == 0x9B ? [0x9B, 0x3F] : [0x1B, 0x5B, 0x3F]
    if data.starts(with: prefix), data.last == 0x75,
      let flags = Int(String(decoding: data.dropFirst(prefix.count).dropLast(), as: UTF8.self))
    {
      let supported = flags & TerminalEmulatorKey.supportedKeyboardFlags
      events.append(.clientReply(prefix + String(supported).utf8 + [0x75]))
    } else {
      events.append(.clientReply(Array(data)))
    }
  }

  func bell(source: Terminal) {
    events.append(.bell)
  }

  func bufferActivated(source: Terminal) {
    events.append(.bufferActivated(source.isCurrentBufferAlternate ? .alternate : .normal))
  }

  func mouseModeChanged(source: Terminal) {
    events.append(.mouseModeChanged(Self.mouseMode(from: source.mouseMode)))
  }

  func clipboardCopy(source: Terminal, content: Data) {
    events.append(.clipboardWriteRequested(Array(content)))
  }

  /// Pixel reports (`CSI 14 t`, `CSI 16 t`) describe the virtual cell that sizes
  /// pixel-dimensioned graphics, so a child's image fills the cells it intends.
  func cellSizeInPixels(source: Terminal) -> (width: Int, height: Int)? {
    (TerminalGraphicsStore.virtualCell.width, TerminalGraphicsStore.virtualCell.height)
  }

  private static func mouseMode(from mode: Terminal.MouseMode) -> TerminalMouseMode {
    switch mode {
    case .off:
      return .disabled
    case .x10:
      return .x10
    case .vt200, .buttonEventTracking:
      return .button
    case .anyEvent:
      return .anyEvent
    }
  }
}
