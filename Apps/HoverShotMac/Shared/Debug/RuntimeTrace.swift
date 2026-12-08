import Foundation

public enum RuntimeTrace {
    #if DEBUG
    private static let maxLogBytes: UInt64 = 512 * 1024
    private static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["HOVERSHOT_RUNTIME_TRACE"] == "1"
    }
    private static var url: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("hovershot-events.log")
    }
    #endif

    public static func log(_ message: String) {
        #if DEBUG
        guard isEnabled else {
            return
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "[\(formatter.string(from: .now))] \(message)\n"
        guard let data = line.data(using: .utf8) else {
            return
        }

        let fileManager = FileManager.default
        let targetURL = url

        if let attributes = try? fileManager.attributesOfItem(atPath: targetURL.path),
           let fileSize = attributes[.size] as? UInt64,
           fileSize >= maxLogBytes {
            try? data.write(to: targetURL, options: .atomic)
            return
        }

        if fileManager.fileExists(atPath: targetURL.path) == false {
            try? data.write(to: targetURL, options: .atomic)
            return
        }

        guard let handle = try? FileHandle(forWritingTo: targetURL) else {
            return
        }

        defer {
            try? handle.close()
        }

        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            return
        }
        #else
        _ = message
        #endif
    }
}
