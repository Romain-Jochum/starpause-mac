import Darwin
import Foundation
import StarPauseCore

enum SocketServerError: Error, CustomStringConvertible {
    case socketPathTooLong(String)
    case socketCreateFailed(Int32)
    case bindFailed(Int32, String)
    case chmodFailed(Int32, String)
    case listenFailed(Int32)

    var description: String {
        switch self {
        case .socketPathTooLong(let path):
            return "Unix socket path too long: \(path)"
        case .socketCreateFailed(let err):
            return "socket() failed: \(String(cString: strerror(err))) (\(err))"
        case .bindFailed(let err, let path):
            return "bind(\(path)) failed: \(String(cString: strerror(err))) (\(err))"
        case .chmodFailed(let err, let path):
            return "chmod(\(path), 0666) failed: \(String(cString: strerror(err))) (\(err))"
        case .listenFailed(let err):
            return "listen() failed: \(String(cString: strerror(err))) (\(err))"
        }
    }
}

final class SocketServer {
    let socketPath: String
    private let handler: (IPCRequest) -> IPCResponse
    private let acceptQueue = DispatchQueue(label: "com.starpause.daemon.socket.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.starpause.daemon.socket.client", qos: .userInitiated, attributes: .concurrent)
    private var serverFD: Int32 = -1
    private var isRunning = false
    private let stateLock = NSLock()

    init(socketPath: String, handler: @escaping (IPCRequest) -> IPCResponse) {
        self.socketPath = socketPath
        self.handler = handler
    }

    func start() throws {
        // Ensure parent directory exists
        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SocketServerError.socketCreateFailed(errno)
        }

        // Remove any stale socket file before binding
        _ = Darwin.unlink(socketPath)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw SocketServerError.socketPathTooLong(socketPath)
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw SocketServerError.bindFailed(err, socketPath)
        }

        guard Darwin.chmod(socketPath, mode_t(0o666)) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw SocketServerError.chmodFailed(err, socketPath)
        }

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw SocketServerError.listenFailed(err)
        }

        stateLock.lock()
        self.serverFD = fd
        self.isRunning = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(serverFD: fd)
        }
    }

    func stop() {
        stateLock.lock()
        isRunning = false
        let fd = serverFD
        serverFD = -1
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func acceptLoop(serverFD: Int32) {
        while true {
            stateLock.lock()
            let running = isRunning
            stateLock.unlock()
            if !running { break }

            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(serverFD, sockPtr, &clientLen)
                }
            }

            if clientFD < 0 {
                if errno == EINTR { continue }
                stateLock.lock()
                let stillRunning = isRunning
                stateLock.unlock()
                if !stillRunning { break }
                continue
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        // Prevent SIGPIPE on abrupt client disconnect
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                buffer.append(contentsOf: chunk[0..<bytesRead])
                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    if !lineData.isEmpty {
                        processLine(lineData, clientFD: fd)
                    }
                }
            } else if bytesRead == 0 {
                if !buffer.isEmpty {
                    processLine(buffer, clientFD: fd)
                }
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }
    }

    private func processLine(_ data: Data, clientFD: Int32) {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let response: IPCResponse

        do {
            let request = try decoder.decode(IPCRequest.self, from: data)
            response = handler(request)
        } catch {
            response = IPCResponse(ok: false, message: "Invalid IPC request: \(error.localizedDescription)")
        }

        do {
            var encoded = try encoder.encode(response)
            encoded.append(0x0A)
            writeAll(encoded, to: clientFD)
        } catch {
            let fallback = Data("{\"ok\":false,\"message\":\"Failed to encode response\"}\n".utf8)
            writeAll(fallback, to: clientFD)
        }
    }

    private func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < data.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), data.count - totalWritten)
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}
