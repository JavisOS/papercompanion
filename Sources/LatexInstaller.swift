import AppKit
import CryptoKit
import Foundation

struct MacTeXPackage: Sendable {
    let name: String
    let size: Int64
    let sha512: String

    // Pin both the release and the digest, independently of CTAN redirects.
    // https://mirrors.mit.edu/CTAN/systems/mac/mactex/mactex-20260324.pkg.sha512
    static let current = MacTeXPackage(
        name: "mactex-20260324.pkg", size: 6_865_013_189,
        sha512: "68a62ac1d9e94bc049a64997bb60bd5969b5a82f5e16ad18cb776947e9f109c74be56ec9abbd2569b3abd1373929fe39586a7bb8c2179a72d9b914a513055623"
    )

    enum Mirror: String, CaseIterable, Identifiable {
        case automatic = "自动选择镜像"
        case tuna = "清华大学镜像"
        case mit = "MIT 镜像"
        var id: Self { self }
        var directory: URL {
            switch self {
            case .automatic: URL(string: "https://mirror.ctan.org/systems/mac/mactex/")!
            case .tuna: URL(string: "https://mirrors.tuna.tsinghua.edu.cn/CTAN/systems/mac/mactex/")!
            case .mit: URL(string: "https://mirrors.mit.edu/CTAN/systems/mac/mactex/")!
            }
        }
    }

    enum Failure: String, LocalizedError {
        case space = "磁盘空间不足。请先腾出空间再下载。"
        case server = "当前镜像无法提供安装包。请换个镜像重试。"
        case integrity = "安装包不完整或版本不符，已停止安装。请换个镜像重试。"
        case signature = "macOS 未能验证安装包的签名。请检查网络或前往官网下载。"
        case launch = "未能打开系统安装器。请重试或前往 MacTeX 官网。"
        var errorDescription: String? { rawValue }
    }

    static func secure(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
    }

    func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              Self.secure(http.url) else { throw Failure.server }
        guard http.expectedContentLength < 0 || http.expectedContentLength == size else { throw Failure.integrity }
    }

    func verifyContents(_ url: URL) throws {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == Int(size) else {
            throw Failure.integrity
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA512()
        while let chunk = try file.read(upToCount: 2 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == sha512 else { throw Failure.integrity }
    }

    func verifyForInstallation(_ url: URL) async throws {
        try verifyContents(url)
        try Task.checkCancellation()
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        check.arguments = ["--check-signature", url.path]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        do { try check.run() } catch { throw Failure.signature }
        while check.isRunning {
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch {
                if check.isRunning { check.terminate() }
                throw error
            }
        }
        guard check.terminationStatus == 0 else { throw Failure.signature }
    }
}

/// Only the downloader writes the partial file. The UI receives byte counts
/// and completion through the stream, without buffering the installer in RAM.
private final class MacTeXDownload: NSObject, URLSessionDownloadDelegate, Sendable {
    let file: URL
    let package: MacTeXPackage
    let events: AsyncThrowingStream<Int64, Error>.Continuation

    init(file: URL, package: MacTeXPackage, events: AsyncThrowingStream<Int64, Error>.Continuation) {
        self.file = file
        self.package = package
        self.events = events
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(MacTeXPackage.secure(request.url) ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= package.size,
              totalBytesExpectedToWrite < 0 || totalBytesExpectedToWrite == package.size else {
            events.finish(throwing: MacTeXPackage.Failure.integrity)
            downloadTask.cancel()
            return
        }
        if totalBytesWritten / 1_000_000 != (totalBytesWritten - bytesWritten) / 1_000_000 {
            events.yield(totalBytesWritten)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response else { throw MacTeXPackage.Failure.server }
            try package.validate(response)
            try FileManager.default.moveItem(at: location, to: file)
            events.finish()
        } catch { events.finish(throwing: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { events.finish(throwing: error) }
    }

    static func start(_ package: MacTeXPackage, from mirror: MacTeXPackage.Mirror, to file: URL,
                      configuration: URLSessionConfiguration) -> AsyncThrowingStream<Int64, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { events in
            let observer = MacTeXDownload(file: file, package: package, events: events)
            let session = URLSession(configuration: configuration, delegate: observer, delegateQueue: nil)
            let task = session.downloadTask(with: mirror.directory.appendingPathComponent(package.name))
            events.onTermination = { _ in session.invalidateAndCancel() }
            task.resume()
        }
    }
}

@MainActor
final class LatexInstaller: ObservableObject {
    enum Phase: Equatable {
        case idle, downloading(Int64), checking, waiting, failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var missing: [String] = []
    @Published var mirror = MacTeXPackage.Mirror.automatic
    private var job: Task<Void, Never>?
    private let package: MacTeXPackage
    private let folder: URL
    private let configuration: URLSessionConfiguration
    private let verify: @Sendable (MacTeXPackage, URL) async throws -> Void
    private let open: @MainActor (URL) async throws -> Void
    private var cached: URL { folder.appendingPathComponent(package.name) }
    var busy: Bool { job != nil }
    var requiresCompiler: Bool { missing.contains { $0 != "synctex" } }

    init(package: MacTeXPackage = .current,
         folder: URL = URL.cachesDirectory.appendingPathComponent(Bundle.main.bundleIdentifier ?? "PaperCompanion")
            .appendingPathComponent("LaTeXSetup", isDirectory: true),
         configuration: URLSessionConfiguration = .ephemeral,
         verify: @escaping @Sendable (MacTeXPackage, URL) async throws -> Void = { try await $0.verifyForInstallation($1) },
         open: @escaping @MainActor (URL) async throws -> Void = { url in
            let installer = URL(fileURLWithPath: "/System/Library/CoreServices/Installer.app")
            do {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: installer,
                                                      configuration: NSWorkspace.OpenConfiguration())
            } catch { throw MacTeXPackage.Failure.launch }
         }) {
        self.package = package
        self.folder = folder
        self.verify = verify
        self.open = open
        self.configuration = configuration
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 12 * 3600
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
    }

    @discardableResult
    func refresh(for engine: LatexEngine) -> Bool {
        let previous = missing
        let next = LatexToolchain.missingTools(for: engine)
        if previous != next { missing = next }
        if next.isEmpty && !busy {
            if phase != .idle { phase = .idle }
            if FileManager.default.fileExists(atPath: cached.path) { try? FileManager.default.removeItem(at: cached) }
        }
        return !previous.isEmpty && next.isEmpty
    }

    func start() {
        guard job == nil else { return }
        let source = mirror
        let candidate = folder.appendingPathComponent(UUID().uuidString + ".pkg")
        phase = .downloading(0)
        job = Task {
            defer { try? FileManager.default.removeItem(at: candidate) }
            do {
                let manager = FileManager.default
                try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
                let reuse = manager.fileExists(atPath: cached.path)
                if !reuse {
                    let disk = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
                    let bytes = max(disk?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(disk?.volumeAvailableCapacity ?? 0))
                    if bytes > 0, bytes < package.size {
                        throw MacTeXPackage.Failure.space
                    }
                    let stream = MacTeXDownload.start(package, from: source, to: candidate, configuration: configuration)
                    for try await bytes in stream {
                        try Task.checkCancellation()
                        phase = .downloading(bytes)
                    }
                }
                try Task.checkCancellation()
                phase = .checking
                do { try await verify(package, reuse ? cached : candidate) }
                catch {
                    if reuse, !Task.isCancelled { try? manager.removeItem(at: cached) }
                    throw error
                }
                try Task.checkCancellation()
                if !reuse { try manager.moveItem(at: candidate, to: cached) }
                try await open(cached)
                try Task.checkCancellation()
                job = nil
                phase = .waiting
            } catch {
                guard !Task.isCancelled else { return }
                job = nil
                if let failure = error as? MacTeXPackage.Failure {
                    phase = .failed(failure.rawValue)
                } else if (error as NSError).code == NSFileWriteOutOfSpaceError {
                    phase = .failed(MacTeXPackage.Failure.space.rawValue)
                } else {
                    phase = .failed("下载未完成。请检查网络和剩余磁盘空间，或切换镜像重试。")
                }
            }
        }
    }

    func cancel() {
        job?.cancel()
        job = nil
        phase = .idle
    }
}
