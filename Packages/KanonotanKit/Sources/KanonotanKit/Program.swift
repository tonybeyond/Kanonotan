import Foundation
import Synchronization

/// A running command: its output line by line, and its exit status.
@MainActor final class Program {
    let lines: AsyncStream<String>
    let exit: Task<Int32, Never>
    private let process = Process()

    /// With `log`, the output goes to that file and `lines` is empty.
    init(_ command: SplashCommand, log: FileHandle? = nil) throws {
        process.executableURL = command.program
        process.arguments = command.arguments
        process.environment = command.environment
        process.currentDirectoryURL = command.directory
        process.standardInput = FileHandle.nullDevice
        let pipe = log == nil ? Pipe() : nil
        process.standardOutput = pipe ?? log
        process.standardError = pipe ?? log
        let (ends, end) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { end.yield($0.terminationStatus); end.finish() }
        exit = Task {
            for await status in ends { return status }
            return -1
        }
        let (lines, output) = AsyncStream<String>.makeStream()
        self.lines = lines
        do { try process.run() } catch { end.finish(); output.finish(); throw error }
        guard let reading = pipe?.fileHandleForReading else { output.finish(); return }
        // `FileHandle.bytes` reads one file at a time: a silent program would hold up all the others.
        let rest = Mutex(Data())
        reading.readabilityHandler = { [pipe] file in
            // Held until the end, even when nobody holds the program: what it said last would be lost, and its end too.
            _ = pipe
            let new = file.availableData
            let found = rest.withLock { rest in
                rest += new
                var parts = rest.split(omittingEmptySubsequences: false) { $0 == 10 || $0 == 13 }
                // The last line may not be whole yet.
                rest = new.isEmpty ? Data() : Data(parts.removeLast())
                return parts.filter { !$0.isEmpty }.map { String(decoding: $0, as: UTF8.self) }
            }
            for line in found { output.yield(line) }
            if new.isEmpty { file.readabilityHandler = nil; output.finish() }
        }
    }

    var pid: Int32 { process.processIdentifier }

    /// SIGTERM, on which Splash ends cleanly.
    func stop() { if process.isRunning { process.terminate() } }

    func kill() { if process.isRunning { Darwin.kill(pid, SIGKILL) } }
}
