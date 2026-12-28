import Foundation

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
        Task.detached {
            do { for try await line in reading.bytes.lines { output.yield(line) } } catch {}
            output.finish()
        }
    }

    var pid: Int32 { process.processIdentifier }

    /// SIGTERM, on which Splash ends cleanly.
    func stop() { if process.isRunning { process.terminate() } }

    func kill() { if process.isRunning { Darwin.kill(pid, SIGKILL) } }
}
