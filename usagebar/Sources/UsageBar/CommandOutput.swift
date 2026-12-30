import Foundation
import Darwin

// Non-interactive helpers share a bounded, private stdout pipe. Never log child output.
enum CommandOutput {
    static func read(_ process: Process, timeout: TimeInterval, failure: UsageError) throws -> Data {
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                let deadline = ProcessInfo.processInfo.systemUptime + 1
                while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            try? output.fileHandleForReading.close()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        while true {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw failure }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 { if errno == EINTR { continue }; throw failure }
            if ready > 0 {
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
                if count == 0 { break }
                if count < 0 { if errno == EINTR { continue }; throw failure }
                data.append(contentsOf: bytes.prefix(count))
                guard data.count <= 1_000_000 else { throw UsageError.invalidResponse }
            } else if !process.isRunning { break }
        }
        while process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw failure }
            usleep(20_000)
        }
        process.waitUntilExit()
        return data
    }
}
