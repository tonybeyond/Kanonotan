import Darwin
import Foundation

/// A Unix socket in a folder only this user can open. Nothing listens on the network.
public enum ControlSocket {
    public enum Failure: Error { case noApp, system(String) }

    /// For a request: longer than any sensible question.
    static let limit = 1 << 18

    /// Listens until the app ends. Each request gets the replies of `answer`; its stream is dropped when the caller leaves.
    public static func listen(at socket: URL, answer: @escaping @Sendable (ControlRequest) async -> AsyncStream<ControlReply>) throws {
        let folder = socket.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Before the socket exists: it is never open to others, whatever the umask.
        guard chmod(folder.path, 0o700) == 0 else { throw failure("chmod") }
        // Another copy of the app keeps its own.
        if let other = try? connect(to: socket) {
            close(other)
            throw Failure.system("another Kanonotan answers already")
        }
        unlink(socket.path)
        let descriptor = try Self.descriptor()
        let bound = try withAddress(of: socket) { bind(descriptor, $0, $1) }
        guard bound == 0, chmod(socket.path, 0o600) == 0, Darwin.listen(descriptor, SOMAXCONN) == 0 else {
            defer { close(descriptor) }
            throw failure("bind")
        }
        Thread.detachNewThread {
            while true {
                let caller = accept(descriptor, nil, nil)
                if caller >= 0 {
                    prepare(caller)
                    Thread.detachNewThread { serve(caller, answer) }
                } else if errno != EINTR, errno != ECONNABORTED {
                    // Out of descriptors or memory, for now.
                    sleep(1)
                }
            }
        }
    }

    private static func serve(_ caller: Int32, _ answer: @escaping @Sendable (ControlRequest) async -> AsyncStream<ControlReply>) {
        defer { close(caller) }
        var user = uid_t(), group = gid_t()
        guard getpeereid(caller, &user, &group) == 0, user == getuid() else { return }
        // A caller that says nothing, or reads nothing, does not hold a thread for ever.
        wait(5, SO_RCVTIMEO, caller)
        wait(5, SO_SNDTIMEO, caller)
        var reader = Lines(descriptor: caller, limit: limit)
        guard let line = reader.next() else {
            if reader.isTooLong { _ = send(.refused("the question is too long"), to: caller) }
            return
        }
        wait(0, SO_RCVTIMEO, caller)
        guard let request = try? JSONDecoder().decode(ControlRequest.self, from: line) else {
            _ = send(.refused("this version of Kanonotan does not know this request"), to: caller)
            return
        }
        let ended = DispatchSemaphore(value: 0)
        let replies = Task {
            for await reply in await answer(request) where !send(reply, to: caller) { break }
            // Ends the wait below.
            shutdown(caller, SHUT_RDWR)
            ended.signal()
        }
        // Nothing more is expected: this returns when the caller leaves, or when all is said.
        while reader.next() != nil {}
        replies.cancel()
        // The descriptor is closed only when nobody writes to it any more.
        ended.wait()
    }

    /// Sends a request to the app and hands over its replies until the last one.
    public static func ask(_ request: ControlRequest, at socket: URL, reply: (ControlReply) throws -> Void) throws {
        let descriptor = try connect(to: socket)
        defer { close(descriptor) }
        prepare(descriptor)
        let line = try JSONEncoder().encode(request)
        guard line.count <= limit else { throw Failure.system("the question is too long") }
        guard write(line, to: descriptor) else { throw failure("write") }
        // A report holds the question and the answers.
        var reader = Lines(descriptor: descriptor, limit: .max)
        while let line = reader.next() { try reply(JSONDecoder().decode(ControlReply.self, from: line)) }
    }

    private static func send(_ reply: ControlReply, to descriptor: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(reply) else { return false }
        return write(data, to: descriptor)
    }

    private static func write(_ line: Data, to descriptor: Int32) -> Bool {
        let bytes = [UInt8](line) + [UInt8(ascii: "\n")]
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 { sent += count } else if count == 0 || errno != EINTR { return false }
        }
        return true
    }

    private struct Lines {
        let descriptor: Int32
        let limit: Int
        private var kept = Data()

        init(descriptor: Int32, limit: Int) { (self.descriptor, self.limit) = (descriptor, limit) }

        var isTooLong: Bool { kept.count > limit }

        /// Nil at the end, on an error, and for a line that never ends.
        mutating func next() -> Data? {
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                if let end = kept.firstIndex(of: UInt8(ascii: "\n")) {
                    defer { kept = Data(kept[(end + 1)...]) }
                    return Data(kept[..<end])
                }
                guard !isTooLong else { return nil }
                let count = read(descriptor, &buffer, buffer.count)
                if count > 0 { kept.append(contentsOf: buffer[..<count]) } else if count == 0 || errno != EINTR { return nil }
            }
        }
    }

    private static func connect(to socket: URL) throws -> Int32 {
        let descriptor = try descriptor()
        do {
            guard try withAddress(of: socket, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
                throw errno == ENOENT || errno == ECONNREFUSED ? Failure.noApp : failure("connect")
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private static func descriptor() throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw failure("socket") }
        // Else Splash, started by the app, would hold it open too.
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return descriptor
    }

    private static func prepare(_ descriptor: Int32) {
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    private static func wait(_ seconds: Int, _ option: Int32, _ descriptor: Int32) {
        var time = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func withAddress(of socket: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socket.path.utf8) + [0]
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.system("the path of the socket is too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    private static func failure(_ step: String) -> Failure { .system("\(step): \(String(cString: strerror(errno)))") }
}

extension ControlSocket.Failure: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noApp: "Kanonotan is not open"
        case .system(let reason): reason
        }
    }
}
