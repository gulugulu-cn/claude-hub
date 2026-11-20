import CryptoKit
import Foundation
import HubProbe

/// 沙盒里跑的 AI 引擎。
public enum AgentEngine: String, Codable, Sendable, CaseIterable {
    case claude, codex
}

/// 一个写死的 CLI 版本。
///
/// 哈希必须是 **`darwin-<arch>` 平台包**的：顶层 npm 包只有元数据（Claude 189KB、
/// Codex 11KB），校验它覆盖不到二进制。也不能运行时从 registry 取哈希，
/// 那样 registry 说什么就是什么，不叫固定。升级版本要走代码改动。
public struct PinnedCLI: Sendable, Equatable {
    public var engine: AgentEngine
    public var version: String
    public var architecture: String
    public var tarballURL: URL
    /// npm `dist.integrity` 里的 sha512，base64，不含前缀。
    public var sha512: String
    /// 解包目录内的可执行文件路径。
    public var binaryPath: String

    public init(
        engine: AgentEngine,
        version: String,
        architecture: String,
        tarballURL: URL,
        sha512: String,
        binaryPath: String
    ) {
        self.engine = engine
        self.version = version
        self.architecture = architecture
        self.tarballURL = tarballURL
        self.sha512 = sha512
        self.binaryPath = binaryPath
    }
}

extension PinnedCLI {
    private static func npm(_ path: String) -> URL {
        URL(string: "https://registry.npmjs.org/\(path)")!
    }

    /// 全部固定版本。哈希来自 `npm view <pkg>@<ver> dist.integrity`。
    public static let all: [PinnedCLI] = [
        PinnedCLI(
            engine: .claude, version: "2.1.310", architecture: "arm64",
            tarballURL: npm("@anthropic-ai/claude-code-darwin-arm64/-/claude-code-darwin-arm64-2.1.310.tgz"),
            sha512: "1HkmRv3tvMTjTrsW5J17S3NtjFjEDC8nnhduNT0klPStHes8/FRX1YFv7UwnfC6fuwd31kFuzWLyNn2IN07JtQ==",
            binaryPath: "package/claude"
        ),
        PinnedCLI(
            engine: .claude, version: "2.1.310", architecture: "x86_64",
            tarballURL: npm("@anthropic-ai/claude-code-darwin-x64/-/claude-code-darwin-x64-2.1.310.tgz"),
            sha512: "7httDzvIQv+LZF7cSdTu6/hCeOVEbUKmeQ1D1yv0OV1cWH6yjthUucbSFmQKKCUjXmKyI2iomunw+W9Rvbyo5g==",
            binaryPath: "package/claude"
        ),
        PinnedCLI(
            engine: .codex, version: "0.150.1", architecture: "arm64",
            tarballURL: npm("@openai/codex/-/codex-0.150.1-darwin-arm64.tgz"),
            sha512: "Z614kKSI3/p+YMotBJMxCc4kvRCYEgsVmnaCG6U8HDraqTFxYcQYQ79B4/GBCBS88/KtacHI6qzjA+4Mu5BynA==",
            binaryPath: "package/vendor/aarch64-apple-darwin/bin/codex"
        ),
        PinnedCLI(
            engine: .codex, version: "0.150.1", architecture: "x86_64",
            tarballURL: npm("@openai/codex/-/codex-0.150.1-darwin-x64.tgz"),
            sha512: "vcvJ7Q4IP2vA5ZR3v9Pj9VLKtlhD7efujxHqqW/NJ8F2/XqTD4iPjErV07190Om3wONW48yploTgul16QUk9Mg==",
            binaryPath: "package/vendor/x86_64-apple-darwin/bin/codex"
        ),
    ]

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    public static func current(for engine: AgentEngine) -> PinnedCLI? {
        all.first { $0.engine == engine && $0.architecture == currentArchitecture }
    }
}

public enum AgentRuntimeError: Error, Equatable, CustomStringConvertible {
    case noPin(AgentEngine)
    case download(String)
    case hashMismatch
    case extractFailed(String)
    case binaryMissing(String)
    case wrongArchitecture(expected: String, found: [String])
    case versionMismatch(expected: String, output: String)

    public var description: String {
        switch self {
        case .noPin(let engine): return "没有 \(engine.rawValue) 在这个架构上的固定版本"
        case .download(let reason): return "下载 CLI 失败：\(reason)"
        case .hashMismatch: return "CLI 包的哈希和写死的不一致，已丢弃"
        case .extractFailed(let reason): return "解包 CLI 失败：\(reason)"
        case .binaryMissing(let path): return "CLI 包里找不到 \(path)"
        case .wrongArchitecture(let expected, let found):
            return "CLI 架构不对：要 \(expected)，实际 \(found.joined(separator: ","))"
        case .versionMismatch(let expected, let output):
            return "CLI 版本不对：要 \(expected)，--version 输出 \(output)"
        }
    }
}

/// 管理 App 自己下载的 CLI。**绝不回退到宿主机安装的 claude/codex**：
/// 那样版本、登录态和配置就又都是宿主机的了，沙盒的前提不成立。
public struct AgentRuntime: Sendable {
    public let root: String

    public init(root: String = NSHomeDirectory() + "/.vibe-foreman/runtime") {
        self.root = root
    }

    public func directory(for pin: PinnedCLI) -> String {
        "\(root)/\(pin.engine.rawValue)/\(pin.version)"
    }

    public func binary(for pin: PinnedCLI) -> String {
        directory(for: pin) + "/" + pin.binaryPath
    }

    /// 装好了就返回路径。只看存在性：目录是整体 rename 进来的，存在即完整。
    public func installedBinary(for pin: PinnedCLI) -> String? {
        let path = binary(for: pin)
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// 清掉上次没走完的暂存目录。App 在下载中途退出时 `defer` 来不及跑，
    /// 留下的半成品有 100MB 以上。只在启动时调：运行中可能有别的引擎正在下载。
    public func removeStaleStaging() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        for name in names where name.hasPrefix(".staging-") {
            try? FileManager.default.removeItem(atPath: root + "/" + name)
        }
    }

    /// 下载、校验、解包、验证，最后整体 rename。任何一步失败都不留半成品。
    @discardableResult
    public func install(
        _ pin: PinnedCLI,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> String {
        if let existing = installedBinary(for: pin) { return existing }

        let manager = FileManager.default
        let staging = "\(root)/.staging-\(UUID().uuidString)"
        try manager.createDirectory(atPath: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(atPath: staging) }

        let archive = staging + "/package.tgz"
        try await download(pin.tarballURL, to: archive, onProgress: onProgress)
        guard try Self.sha512(ofFile: archive) == pin.sha512 else {
            throw AgentRuntimeError.hashMismatch
        }

        let unpacked = staging + "/unpacked"
        try manager.createDirectory(atPath: unpacked, withIntermediateDirectories: true)
        let extract = Shell.run("/usr/bin/tar", ["-xzf", archive, "-C", unpacked], timeout: 300)
        guard extract.answered, extract.succeeded else {
            throw AgentRuntimeError.extractFailed(extract.diagnostic)
        }

        try Self.verify(binary: unpacked + "/" + pin.binaryPath, pin: pin)

        let destination = directory(for: pin)
        try manager.createDirectory(
            atPath: (destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try manager.moveItem(atPath: unpacked, toPath: destination)
        return binary(for: pin)
    }

    private func download(
        _ url: URL,
        to path: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let downloader = FileDownloader(destination: path, onProgress: onProgress)
        do {
            try await downloader.run(url)
        } catch let error as AgentRuntimeError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentRuntimeError.download("\(error.localizedDescription)")
        }
    }

    /// 校验架构和 `--version`。
    ///
    /// 架构不靠 `lipo`：它是 xcrun 垫片，没装开发者工具的机器上会弹安装框。
    /// 跑 `--version` 时给干净的环境，不让它碰宿主机配置。
    static func verify(binary: String, pin: PinnedCLI) throws {
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            throw AgentRuntimeError.binaryMissing(pin.binaryPath)
        }
        let architectures = try MachO.architectures(ofFile: binary)
        guard architectures.contains(pin.architecture) else {
            throw AgentRuntimeError.wrongArchitecture(expected: pin.architecture, found: architectures)
        }

        let scratch = NSTemporaryDirectory() + "hub-verify-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: scratch) }

        let collector = OutputCollector()
        let process = StreamingProcess(
            .init(
                executable: binary,
                arguments: ["--version"],
                environment: ["HOME": scratch, "PATH": "/usr/bin:/bin"],
                currentDirectory: scratch,
                // 30 秒：x86 包在 Rosetta 下首次启动很慢。
                timeout: 30
            )
        ) { _, data in collector.append(data) }
        let result = process.run()
        guard result.succeeded, collector.text.contains(pin.version) else {
            throw AgentRuntimeError.versionMismatch(expected: pin.version, output: collector.text)
        }
    }

    /// 流式算 sha512，包有 100MB 以上，不整个读进内存。
    static func sha512(ofFile path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hasher = SHA512()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()).base64EncodedString()
    }
}

/// 带进度和取消的下载。包 100MB 以上，慢网上要下几十分钟（实测过），
/// 没有进度条的话看起来就是界面卡死了。
private final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: String
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?

    init(destination: String, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func run(_ url: URL) async throws {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: url)
                lock.withLock {
                    self.continuation = continuation
                    self.task = task
                }
                task.resume()
            }
        } onCancel: {
            lock.withLock { task }?.cancel()
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // 这个回调返回后临时文件就没了，必须在这里搬走。
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(AgentRuntimeError.download("HTTP \(http.statusCode)")))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: destination))
            finish(.success(()))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as? URLError)?.code == .cancelled {
            finish(.failure(CancellationError()))
        } else {
            finish(.failure(error))
        }
    }
}

/// 从 Mach-O 文件头读架构。
enum MachO {
    private static let thin64: UInt32 = 0xfeedfacf
    private static let fat: UInt32 = 0xcafebabe
    private static let cpuARM64: UInt32 = 0x0100000c
    private static let cpuX86_64: UInt32 = 0x01000007

    static func architectures(ofFile path: String) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        return architectures(in: try handle.read(upToCount: 4096) ?? Data())
    }

    static func architectures(in data: Data) -> [String] {
        let bytes = [UInt8](data)
        func big(_ at: Int) -> UInt32? {
            guard at + 4 <= bytes.count else { return nil }
            return bytes[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func little(_ at: Int) -> UInt32? {
            guard at + 4 <= bytes.count else { return nil }
            return bytes[at..<(at + 4)].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }

        if little(0) == thin64, let cpu = little(4) {
            return name(of: cpu).map { [$0] } ?? []
        }
        guard big(0) == fat, let count = big(4), count < 16 else { return [] }
        return (0..<Int(count)).compactMap { index in
            big(8 + index * 20).flatMap(name(of:))
        }
    }

    private static func name(of cpu: UInt32) -> String? {
        switch cpu {
        case cpuARM64: return "arm64"
        case cpuX86_64: return "x86_64"
        default: return nil
        }
    }
}

final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
