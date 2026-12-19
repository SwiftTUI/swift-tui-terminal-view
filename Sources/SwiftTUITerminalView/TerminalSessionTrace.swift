import Dispatch
import Synchronization

#if os(Linux)
  import FoundationEssentials
  #if canImport(Glibc)
    import Glibc
  #elseif canImport(Musl)
    import Musl
  #endif
#else
  import Foundation
#endif

// Independent files keep concurrent sessions separate. Diagnostics never include terminal data.
final class TerminalSessionTrace: Sendable {
  #if os(Linux)
    private let file: Mutex<Int32>
  #else
    private let file: Mutex<FileHandle>
  #endif

  init?(directory: String? = ProcessInfo.processInfo.environment["SWIFTTUI_PTY_DIAGNOSTICS"]) {
    guard let directory else { return nil }
    let path = URL(fileURLWithPath: directory)
      .appendingPathComponent("session-\(UUID().uuidString).tsv").path
    #if os(Linux)
      let fd = path.withCString { path in
        unsafe open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      }
      guard fd >= 0 else { return nil }
      file = Mutex(fd)
    #else
      guard FileManager.default.createFile(atPath: path, contents: nil),
        let handle = FileHandle(forWritingAtPath: path)
      else { return nil }
      file = Mutex(handle)
    #endif
    emit("time_ns\tevent\tbytes\n")
  }

  deinit {
    #if os(Linux)
      file.withLock { if $0 >= 0 { _ = close($0) } }
    #else
      // recovery-ok: best-effort diagnostics.
      file.withLock { try? $0.close() }
    #endif
  }

  func record(_ event: String, bytes: Int = 0) {
    emit("\(DispatchTime.now().uptimeNanoseconds)\t\(event)\t\(bytes)\n")
  }

  private func emit(_ line: String) {
    #if os(Linux)
      file.withLock { fd in
        guard fd >= 0 else { return }
        let success = line.withCString { buffer in
          Self.writeAll(count: line.utf8.count) { offset, count in
            unsafe write(fd, buffer.advanced(by: offset), count)
          }
        }
        // A partial record cannot be repaired. Retire this trace and let the PTY continue.
        if !success {
          _ = close(fd)
          fd = -1
        }
      }
    #else
      // recovery-ok: best-effort diagnostics.
      file.withLock { try? $0.write(contentsOf: Data(line.utf8)) }
    #endif
  }

  #if os(Linux)
    static func writeAll(count: Int, attempt: (Int, Int) -> Int) -> Bool {
      var offset = 0
      while offset < count {
        let written = attempt(offset, count - offset)
        if written == -1 && errno == EINTR { continue }
        guard written > 0 else { return false }
        offset += written
      }
      return true
    }
  #endif
}
