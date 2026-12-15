import CryptoKit
import Foundation
import os

/// Route every request through an in-memory fixture. No mirror or system
/// installer is contacted by this check.
private final class InstallerFixture: URLProtocol {
    static let bytes = Data("Small stand-in package".utf8)
    static let digest = SHA512.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    static let requests = OSAllocatedUnfairLock(initialState: [String: Int]())
    static let cancelled = OSAllocatedUnfairLock(initialState: false)

    static func count(_ name: String) -> Int { requests.withLock { $0[name, default: 0] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let name = url.lastPathComponent
        precondition(url == MacTeXPackage.Mirror.mit.directory.appendingPathComponent(name))
        Self.requests.withLock { $0[name, default: 0] += 1 }
        if name == "stalled.pkg" { return }
        let bytes = name == "short.pkg" ? Self.bytes.dropLast() : Self.bytes
        let response = HTTPURLResponse(url: url, statusCode: name == "server.pkg" ? 404 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(bytes.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.lastPathComponent == "stalled.pkg" { Self.cancelled.withLock { $0 = true } }
    }
}

@main @MainActor
struct CheckLatexInstaller {
    static func main() async throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("installer-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        var opened: [String] = []
        func installer(_ name: String) -> LatexInstaller {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [InstallerFixture.self]
            let package = MacTeXPackage(name: name, size: Int64(InstallerFixture.bytes.count),
                                       sha512: name == "hash.pkg" ? String(repeating: "0", count: 128) : InstallerFixture.digest)
            let setup = LatexInstaller(package: package, folder: folder, configuration: configuration, verify: { pkg, url in
                try pkg.verifyContents(url)
                if pkg.name == "unsigned.pkg" { throw MacTeXPackage.Failure.signature }
                if pkg.name == "checking.pkg" { try await Task.sleep(for: .seconds(30)) }
            }, open: { url in
                precondition(url == folder.appendingPathComponent(name))
                let contents = try Data(contentsOf: url)
                precondition(contents == InstallerFixture.bytes)
                if name == "launch.pkg" { throw MacTeXPackage.Failure.launch }
                opened.append(name)
            })
            setup.mirror = .mit
            return setup
        }

        precondition(!MacTeXPackage.secure(URL(string: "http://example.test/package.pkg")))
        precondition(!MacTeXPackage.secure(URL(string: "https://user@example.test/package.pkg")))
        precondition(MacTeXPackage.Mirror.allCases.allSatisfy { MacTeXPackage.secure($0.directory) })
        let good = installer("good.pkg")
        good.start()
        good.start()
        precondition(good.busy)
        try await wait { !good.busy }
        precondition(good.phase == .waiting && opened == ["good.pkg"], "\(good.phase)")
        let cached = folder.appendingPathComponent("good.pkg")
        let contents = try Data(contentsOf: cached)
        precondition(contents == InstallerFixture.bytes)
#if QA
        if ProcessInfo.processInfo.environment["PAPERCOMPANION_QA_NO_TEX"] == "1" {
            // A still-incomplete system installation must not lose its download.
            good.refresh(for: .pdfLaTeX)
            precondition(good.phase == .waiting && good.requiresCompiler && manager.fileExists(atPath: cached.path))
        }
#endif
        good.start()
        try await wait { !good.busy }
        precondition(good.phase == .waiting && opened.count == 2 && InstallerFixture.count("good.pkg") == 1)

        // A cache hit must pass verification again before it may be opened.
        try Data(repeating: 0, count: contents.count).write(to: cached)
        good.start()
        try await wait { !good.busy }
        precondition(good.phase == .failed(MacTeXPackage.Failure.integrity.rawValue))
        precondition(!manager.fileExists(atPath: cached.path) && InstallerFixture.count("good.pkg") == 1)
        precondition(opened.count == 2)

        let failures: [(String, MacTeXPackage.Failure)] = [
            ("short.pkg", .integrity), ("hash.pkg", .integrity),
            ("server.pkg", .server), ("unsigned.pkg", .signature), ("launch.pkg", .launch)
        ]
        for (name, expected) in failures {
            let setup = installer(name)
            setup.start()
            try await wait { !setup.busy }
            precondition(setup.phase == .failed(expected.rawValue), "\(name): \(setup.phase)")
            precondition(InstallerFixture.count(name) == 1 && opened.count == 2)
            let files = try manager.contentsOfDirectory(atPath: folder.path)
            // A launch failure leaves a verified package available for retry.
            precondition(files == (expected == .launch ? [name] : []))
        }
        try manager.removeItem(at: folder.appendingPathComponent("launch.pkg"))
        let stalled = installer("stalled.pkg")
        stalled.start()
        try await wait { InstallerFixture.count("stalled.pkg") == 1 }
        stalled.cancel()
        try await wait { InstallerFixture.cancelled.withLock { $0 } }
        precondition(stalled.phase == .idle && !stalled.busy)
        let checking = installer("checking.pkg")
        checking.start()
        try await wait { checking.phase == .checking }
        checking.cancel()
        try await wait { (try? manager.contentsOfDirectory(atPath: folder.path)) == [] }
        precondition(checking.phase == .idle && !checking.busy && opened.count == 2)
        print("LaTeX installer checks passed.")
    }

    private static func wait(until condition: () -> Bool, line: Int = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out at line \(line)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
