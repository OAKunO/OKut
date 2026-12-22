import Darwin
import Foundation
import OKutCore

/// One private Unix socket carries requests to the editor's main actor. The public
/// MCP transport runs over stdio in the bundled client adapter.
final class OKutMCPBridge {
    typealias Handler = @MainActor (String, MCPFields, ContinuousClock.Instant) async throws -> [String: Any]
    private let source: DispatchSourceRead

    static func endpoint() -> URL? {
        let env = ProcessInfo.processInfo.environment
        if let path = env["OKUT_MCP_SOCKET"], path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        if env["OKUT_DRAFT_PATH"] != nil { return nil }
        return URL.applicationSupportDirectory.appendingPathComponent("OKut/MCP/editor.sock")
    }

    init(path: URL, handler: @escaping Handler) throws {
        let directory = path.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let permissions = try fm.attributesOfItem(atPath: directory.path)
        guard info.isDirectory == true, info.isSymbolicLink != true,
              (permissions[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (permissions[.posixPermissions] as? NSNumber).map({ $0.intValue & 0o077 == 0 }) == true else {
            throw MCPToolError("OKut MCP 目录必须是当前用户专用目录。")
        }
        let lock = Darwin.open(directory.appendingPathComponent("editor.lock").path,
                               O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard lock >= 0 else { throw Self.socketError() }
        var active = false
        defer { if !active { Darwin.close(lock) } }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Self.socketError() }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.socketError() }
        var bound = false
        defer {
            if !active {
                Darwin.close(fd)
                if bound { Darwin.unlink(path.path) }
            }
        }
        var address = sockaddr_un()
        let bytes = Array(path.path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw MCPToolError("MCP 套接字路径过长。") }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        var stale = stat()
        if lstat(path.path, &stale) == 0 {
            guard stale.st_mode & S_IFMT == S_IFSOCK, stale.st_uid == getuid(), Darwin.unlink(path.path) == 0 else {
                throw MCPToolError("MCP 套接字位置被其他文件使用。")
            }
        }
        let length = socklen_t(address.sun_len)
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        guard status == 0 else { throw Self.socketError() }
        bound = true
        guard Darwin.chmod(path.path, S_IRUSR | S_IWUSR) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, listen(fd, 8) == 0 else { throw Self.socketError() }
        let queue = DispatchQueue(label: "OKut.MCP", qos: .userInitiated)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            let peer = accept(fd, nil, nil)
            guard peer >= 0 else { return }
            _ = fcntl(peer, F_SETFD, FD_CLOEXEC)
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(peer, &uid, &gid) == 0, uid == getuid() else { Darwin.close(peer); return }
            var noSignal: Int32 = 1
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
            setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            guard let request = Self.read(peer) else { Darwin.close(peer); return }
            Task { @MainActor in
                let response: [String: Any]
                do {
                    guard let object = try JSONSerialization.jsonObject(with: request) as? [String: Any],
                          let name = object["name"] as? String, let fields = object["arguments"] as? [String: Any] else {
                        throw MCPToolError("无效的 MCP 请求。")
                    }
                    let remaining = (object["expiresAt"] as? Double).map { $0 - Date().timeIntervalSince1970 } ?? 24
                    guard remaining.isFinite, remaining > 0 else {
                        throw MCPToolError("这条 MCP 请求已过期，编辑尚未提交。")
                    }
                    let deadline = ContinuousClock.now.advanced(by: .seconds(min(24, remaining)))
                    response = ["data": try await handler(name, MCPFields(fields), deadline)]
                } catch {
                    response = ["error": error.localizedDescription]
                }
                let data = try? JSONSerialization.data(withJSONObject: response)
                queue.async {
                    defer { Darwin.close(peer) }
                    if let data { Self.write(data, to: peer) }
                }
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
            Darwin.unlink(path.path)
            Darwin.close(lock)
        }
        active = true
        source.resume()
    }

    deinit { source.cancel() }

    private static func read(_ peer: Int32) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= 1_048_576 {
            let count = recv(peer, &buffer, buffer.count, 0)
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }

    private static func write(_ data: Data, to peer: Int32) {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(peer, start.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    private static func socketError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
