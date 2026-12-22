import Darwin
import Foundation
import OKutCore

enum MCPMediaAccess {
    static let timeoutMessage = "读取素材超过等待时间，编辑尚未提交。若 macOS 正在询问文件权限，请处理授权后重试。"

    static func inspect(_ url: URL, as kind: Media.Kind, existing: Media? = nil, reusing candidates: [Media],
                        deadline: ContinuousClock.Instant) async throws -> Media {
        try await readFile(url, deadline: deadline) { file in
            if let known = existing ?? candidates.first(where: { $0.url == file }) { return known }
            return try await MediaEngine.inspect(file, expecting: kind)
        }
    }

    static func readLUT(_ url: URL, deadline: ContinuousClock.Instant) async throws -> ColorLUT {
        try await readFile(url, deadline: deadline) { try ColorLUT.read($0) }
    }

    private static func readFile<T: Sendable>(_ url: URL, deadline: ContinuousClock.Instant,
                                              load: @escaping @Sendable (URL) async throws -> T) async throws -> T {
        guard ContinuousClock.now < deadline else { throw MCPToolError(timeoutMessage) }
        let (result, continuation) = AsyncThrowingStream<T, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let read = Task.detached(priority: .userInitiated) {
            do {
                let file = try await readableURL(url)
                try Task.checkCancellation()
                let value = try await load(file)
                try Task.checkCancellation()
                continuation.yield(value)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task.detached {
            do {
                try await ContinuousClock().sleep(until: deadline)
                continuation.finish(throwing: MCPToolError(timeoutMessage))
                read.cancel()
            } catch is CancellationError {}
        }
        defer {
            timer.cancel()
            read.cancel()
            continuation.finish()
        }
        var iterator = result.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        guard ContinuousClock.now < deadline else { throw MCPToolError(timeoutMessage) }
        return value
    }

    private static func readableURL(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            // macOS may block the system call while a Documents permission prompt is pending.
            DispatchQueue.global(qos: .userInitiated).async {
                let path = url.path
                let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
                if fd < 0 {
                    let code = errno
                    let name = url.lastPathComponent
                    let message: String
                    if code == EACCES || code == EPERM {
                        message = "OKut 无法读取「\(name)」。请检查 macOS「隐私与安全性 → 文件与文件夹」中的 OKut 权限。"
                    } else if code == ENOENT || code == ENOTDIR {
                        message = "找不到原素材「\(name)」。"
                    } else {
                        message = "无法打开「\(name)」读取素材。"
                    }
                    continuation.resume(throwing: MCPToolError(message))
                    return
                }
                defer { Darwin.close(fd) }
                var metadata = stat()
                guard fstat(fd, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG else {
                    continuation.resume(throwing: MCPToolError("素材路径必须指向普通文件。"))
                    return
                }
                continuation.resume(returning: url.standardizedFileURL.resolvingSymlinksInPath())
            }
        }
    }
}
