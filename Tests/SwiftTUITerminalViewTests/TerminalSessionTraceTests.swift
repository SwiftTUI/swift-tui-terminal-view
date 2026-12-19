#if os(Linux)
  import Foundation
  import Testing

  @testable import SwiftTUITerminalView

  @Suite
  struct TerminalSessionTraceTests {
    @Test("an interrupted or short trace write resumes at the next byte, a hard error stops")
    func interruptedWrites() {
      var attempts: [Int] = []
      let success = TerminalSessionTrace.writeAll(count: 5) { offset, remaining in
        attempts.append(offset)
        if attempts.count == 1 {
          errno = EINTR
          return -1
        }
        return min(2, remaining)
      }
      #expect(success)
      #expect(attempts == [0, 0, 2, 4])
      let full = TerminalSessionTrace.writeAll(count: 8) { _, _ in
        errno = ENOSPC
        return -1
      }
      #expect(!full)
      #expect(!TerminalSessionTrace.writeAll(count: 1) { _, _ in 0 })
    }

    @Test("traces are private, serialized and not inherited across exec")
    func privateTraces() async throws {
      let files = FileManager.default
      let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      #expect(TerminalSessionTrace(directory: root.path) == nil)
      try files.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? files.removeItem(at: root) }
      let traces = try (0..<2).map { _ in try #require(TerminalSessionTrace(directory: root.path)) }
      await withTaskGroup(of: Void.self) { group in
        for writer in 0..<4 {
          group.addTask {
            for time in 0..<20 {
              traces[writer % 2].record("s\(writer)", bytes: time)
            }
          }
        }
      }
      let paths = try files.contentsOfDirectory(atPath: root.path)
      #expect(paths.count == 2)
      for path in paths {
        let url = root.appendingPathComponent(path)
        let attributes = try files.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        #expect(
          lines.first == "time_ns\tevent\tbytes")
        #expect(lines.count == 41)
        var next: [Substring: Int] = [:]
        for line in lines.dropFirst() {
          let fields = line.split(separator: "\t")
          try #require(fields.count == 3)
          let sequence = try #require(Int(fields[2]))
          #expect(sequence == next[fields[1], default: 0])
          next[fields[1], default: 0] += 1
        }
        #expect(next.values.sorted() == [20, 20])
      }
      let process = Process()
      let output = Pipe()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = ["-c", "for f in /proc/self/fd/*; do readlink \"$f\"; done"]
      process.standardOutput = output
      try process.run()
      let inherited = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      withExtendedLifetime(traces) {
        #expect(!String(decoding: inherited, as: UTF8.self).contains(root.path))
      }
    }
  }
#endif
