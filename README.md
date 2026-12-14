# SwiftTUI Terminal View

[![SwiftTUI](https://img.shields.io/badge/status-0.22.0%20pre--release-DAA520)](https://github.com/SwiftTUI/swift-tui)

Embed terminal programs inside SwiftTUI views. `SwiftTUITerminalView` provides
`TerminalView`, `TerminalProcessSession`, the `TerminalSession` protocol, and
SwiftTerm-backed terminal emulation. It supports macOS and Linux; Windows and
WASI are not supported.

## Install

For development on `1.0.0-dev`, use `branch: "1.0.0-dev"` for both packages.
The version ranges below install the released packages.

```swift
.package(url: "https://github.com/SwiftTUI/swift-tui.git", .upToNextMajor(from: "0.21.0")),
.package(url: "https://github.com/SwiftTUI/swift-tui-terminal-view.git", .upToNextMajor(from: "0.22.0")),
```

Add `.product(name: "SwiftTUITerminalView", package: "swift-tui-terminal-view")`
to your target's dependencies, alongside the SwiftTUI product your app uses.

```swift
import SwiftTUI
import SwiftTUITerminalView

struct ShellPane: View {
  @State private var session = TerminalProcessSession(
    command: "/bin/sh", initialSize: CellSize(width: 80, height: 24)
  )

  var body: some View {
    TerminalView(session: session)
  }
}
```

## Migration

Add the `swift-tui-terminal-view` package dependency, change the old
`SwiftTUITerminal` product dependency to `SwiftTUITerminalView` from this package,
and change `import SwiftTUITerminal` to `import SwiftTUITerminalView`.
The view, session, emulator, event, key, and mouse APIs keep their names.
`ChildProcessPty` is supplied by the framework's `SwiftTUIPTYPrimitives` product,
which this module re-exports alongside `SwiftTUIRuntime` and emulation.

## Current source capabilities

Terminal panes expose bounded text review, history, copy, logical caret and a
standard line-input alternative through the shared accessibility API. See
[Terminal pane access](docs/ACCESSIBILITY.md) for operation and subprocess limits.

Release 0.16.0 adds immutable content publication, negotiated Kitty keyboard input,
visible selection/copy, bounded scrollback, pane-owned Sixel and Kitty image
subsets, and host-controlled OSC 99 requests.
See [Terminal Embedding](Sources/SwiftTUITerminalView/SwiftTUITerminalView.docc/TerminalEmbedding.md)
for input bindings, protocol subsets, limits and custom-session integration.

## Development

Use `swiftly run swift test --no-parallel` or `Scripts/native_gate.sh`. The native
gate tests the locked dependencies, verifies the public API baseline and
runs the suite again with a fresh SwiftTerm resolution in a temporary copy. See [docs](docs/README.md) for the
module boundary and development commands. SwiftTUI organization integration
uses a temporary dependency overlay. This branch uses public HTTPS URLs.

## Version compatibility

See the [compatibility policy](docs/COMPATIBILITY.md) for supported major lines,
independent dependency adoption, and experimental interfaces.
