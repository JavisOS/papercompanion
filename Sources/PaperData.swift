import CoreGraphics
import CryptoKit
import Darwin
import Foundation

enum ImportChoice: String, CaseIterable, Identifiable {
    case temporary, library, classify
    var id: Self { self }
    var title: String {
        switch self {
        case .temporary: "仅本次阅读"
        case .library: "保存到论文库"
        case .classify: "保存并自动分类"
        }
    }
}

struct PendingImport: Identifiable {
    let id = UUID()
    let url: URL
}

enum PaperLocationLookup: Sendable {
    case found(url: URL, refreshed: PaperEntry?, fileState: PaperFileState?)
    case missing
    case contentMismatch
}

struct PaperEntry: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var path: String
    var category: String = "未分类"
    var bookmark: Data?
    var contentHash: Data?
    var fileLocator: PaperFileLocator?
    var followsPath: Bool?
    private var verifiedFileState: PaperFileState?
    private var canReuseFileState: Bool?
    private var legacyMarksHash: Data?

    init(title: String, path: String, category: String = "未分类") {
        self.title = title
        self.path = path
        self.category = category
    }

    var url: URL { URL(fileURLWithPath: path) }

    @discardableResult
    mutating func rememberLocation(_ url: URL) throws -> PaperFileState {
        let location = url.resolvingSymlinksInPath()
        let verified = try Self.verifyPDF(at: location)
        updateLocation(location, verified: verified, refreshBookmark: true)
        return verified.state
    }

    mutating func useVerifiedLocation(of file: Self) {
        retainLegacyMarksHash(ifReplacingWith: file.contentHash)
        path = file.path
        bookmark = file.bookmark
        contentHash = file.contentHash
        fileLocator = file.fileLocator
        verifiedFileState = file.verifiedFileState
        canReuseFileState = file.canReuseFileState
    }

    private mutating func updateLocation(_ location: URL, verified: PDFVerification, refreshBookmark: Bool) {
        if refreshBookmark {
            if let data = try? location.bookmarkData(options: .withoutImplicitSecurityScope) {
                bookmark = data
            } else if path != location.path {
                bookmark = nil
            }
        }
        retainLegacyMarksHash(ifReplacingWith: verified.hash)
        path = location.path
        contentHash = verified.hash
        fileLocator = verified.locator
        verifiedFileState = verified.state
        canReuseFileState = verified.canCacheState
    }

    private mutating func retainLegacyMarksHash(ifReplacingWith next: Data?) {
        if legacyMarksHash == nil, let previous = contentHash, previous != next { legacyMarksHash = previous }
    }

    var usesLegacyMarks: Bool { legacyMarksHash == nil || legacyMarksHash == contentHash }

    func matchesFileIdentity(of other: Self) -> Bool {
        guard let fileLocator, let otherLocator = other.fileLocator,
              let verifiedFileState, let otherState = other.verifiedFileState else { return false }
        return fileLocator.isSameFile(as: otherLocator) && verifiedFileState.isSameFile(as: otherState, onSameVolume: true)
    }

    func lookupLocation() -> PaperLocationLookup {
        guard let contentHash else { return lookupLegacyLocation() }

        let knownLocation = url.resolvingSymlinksInPath()
        if canReuseFileState != false, knownLocation.path == path, let verifiedFileState, let fileLocator,
           PaperFileState(at: knownLocation) == verifiedFileState,
           let currentLocator = PaperFileLocator(knownLocation), fileLocator.isSameFile(as: currentLocator),
           PaperFileState(at: knownLocation) == verifiedFileState {
            return .found(url: knownLocation, refreshed: nil, fileState: verifiedFileState)
        }

        var visited = Set<String>()
        var mismatch = false
        func checked(_ candidate: URL, stale: Bool = false, followsPath: Bool = false) -> PaperLocationLookup? {
            let location = candidate.resolvingSymlinksInPath()
            guard visited.insert(location.path).inserted, isUsableCandidate(location),
                  let verified = try? Self.verifyPDF(at: location) else { return nil }
            let sameIdentity = fileLocator.flatMap { old in verified.locator.map { old.isSameFile(as: $0) } } == true
                && verifiedFileState?.isSameFile(as: verified.state, onSameVolume: true) == true
            guard followsPath || sameIdentity || verified.hash == contentHash else {
                mismatch = true
                return nil
            }
            var refreshed = self
            let refreshBookmark = stale || location.path != path || bookmark == nil || fileLocator != verified.locator
            refreshed.updateLocation(location, verified: verified, refreshBookmark: refreshBookmark)
            return .found(url: location, refreshed: refreshed == self ? nil : refreshed, fileState: verified.state)
        }

        if followsPath == true {
            // Path-following is an explicit choice for files rewritten by an editor using atomic saves.
            return checked(knownLocation, followsPath: true) ?? .missing
        }
        if let original = fileLocator?.resolve(from: knownLocation), let found = checked(original) {
            return found
        }
        if let location = resolveBookmark(), let found = checked(location.url, stale: location.stale) {
            return found
        }
        if let found = checked(knownLocation) {
            return found
        }
        return mismatch ? .contentMismatch : .missing
    }

    private func lookupLegacyLocation() -> PaperLocationLookup {
        // Records predating bookmarks contain only a path. An available file at that path
        // is the only candidate from which to establish an initial fingerprint.
        guard let bookmark else {
            let location = url.resolvingSymlinksInPath()
            guard isUsableCandidate(location) else { return .missing }
            return .found(url: location, refreshed: nil, fileState: PaperFileState(at: location))
        }
        guard let item = resolveBookmark(), isUsableCandidate(item.url) else {
            return Self.isRegularFile(url) ? .contentMismatch : .missing
        }
        let savedValues = NSURL.resourceValues(forKeys: [.creationDateKey], fromBookmarkData: bookmark)
        let storedDate = savedValues?[.creationDateKey] as? Date
        let currentDate = try? item.url.resourceValues(forKeys: [.creationDateKey]).creationDate
        let datesMatch = storedDate.flatMap { stored in
            currentDate.map { abs($0.timeIntervalSince(stored)) < 0.001 }
        }
        if datesMatch == false || (item.stale && (item.url.path == path || datesMatch != true)) {
            return .contentMismatch
        }
        return .found(url: item.url, refreshed: nil, fileState: PaperFileState(at: item.url))
    }

    private func resolveBookmark() -> (url: URL, stale: Bool)? {
        guard let bookmark else { return nil }
        var stale = false
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing]
        guard let location = try? URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale) else {
            return nil
        }
        return (location.resolvingSymlinksInPath(), stale)
    }

    private func isUsableCandidate(_ location: URL) -> Bool {
        guard Self.isRegularFile(location) else { return false }
        if location.path != path {
            var relationship = FileManager.URLRelationship.other
            try? FileManager.default.getRelationship(&relationship, of: .trashDirectory,
                                                     in: .userDomainMask, toItemAt: location)
            guard relationship != .contains else { return false }
        }
        return true
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        let location = url.resolvingSymlinksInPath()
        return (try? location.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private struct PDFVerification {
        let hash: Data
        let locator: PaperFileLocator?
        let state: PaperFileState
        let canCacheState: Bool
    }

    private static func verifyPDF(at url: URL) throws -> PDFVerification {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, let original = PaperFileState(metadata) else {
            throw CocoaError(.fileReadUnknown)
        }
        var volume = statfs()
        let locator = fstatfs(descriptor, &volume) == 0 ? PaperFileLocator(volume, fileID: original.fileID) : nil
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        // A concurrent replacement must not associate a digest with a different file at this path.
        guard PaperFileState(at: url) == original else {
            throw ReaderError.message("PDF 在校验期间发生了更改，请重试。")
        }
        // APFS provides nanosecond timestamps, including change time even when modification time is restored.
        let canCacheState = locator != nil && PaperFileLocator.isAPFS(volume)
        return PDFVerification(hash: Data(hash.finalize()), locator: locator, state: original, canCacheState: canCacheState)
    }
}

struct PaperFileState: Codable, Equatable, Sendable {
    private struct Timestamp: Codable, Equatable, Sendable {
        let seconds: Int
        let nanoseconds: Int

        init(_ value: timespec) {
            seconds = value.tv_sec
            nanoseconds = value.tv_nsec
        }
    }

    let fileID: UInt64
    private let device: Int32
    private let byteCount: Int64
    private let created: Timestamp
    private let modified: Timestamp
    private let changed: Timestamp

    fileprivate init?(_ metadata: stat) {
        guard metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        fileID = metadata.st_ino
        device = metadata.st_dev
        byteCount = metadata.st_size
        created = Timestamp(metadata.st_birthtimespec)
        modified = Timestamp(metadata.st_mtimespec)
        changed = Timestamp(metadata.st_ctimespec)
    }

    init?(at url: URL) {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { return nil }
        self.init(metadata)
    }

    func isSameFile(as other: Self, onSameVolume: Bool = false) -> Bool {
        fileID == other.fileID && created.seconds > 0 && created == other.created
            && (onSameVolume || device == other.device)
    }
}

struct PaperFileLocator: Codable, Equatable, Sendable {
    let volumeUUID: String
    let mountPath: String
    let fileID: UInt64

    init?(_ url: URL) {
        var metadata = stat()
        var volume = statfs()
        guard stat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              statfs(url.path, &volume) == 0 else { return nil }
        self.init(volume, fileID: metadata.st_ino)
    }

    fileprivate init?(_ volume: statfs, fileID: UInt64) {
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let mountPath = Self.mountPath(of: volume)
        let mount = URL(fileURLWithPath: mountPath, isDirectory: true)
        guard let uuid = try? mount.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else { return nil }
        volumeUUID = uuid
        self.mountPath = mountPath
        self.fileID = fileID
    }

    func isSameFile(as other: Self) -> Bool {
        fileID == other.fileID && volumeUUID == other.volumeUUID
    }

    func resolve(from knownURL: URL) -> URL? {
        if let atKnownPath = Self(knownURL), isSameFile(as: atKnownPath) {
            return knownURL
        }
        var mounted: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounted, MNT_NOWAIT)
        guard let mounted else { return nil }
        defer { free(mounted) }
        guard count > 0 else { return nil }
        let local = UnsafeBufferPointer(start: mounted, count: Int(count))
            .filter { $0.f_flags & UInt32(MNT_LOCAL) != 0 }
        let volumes = local.filter { Self.mountPath(of: $0) == mountPath }
            + local.filter { Self.mountPath(of: $0) != mountPath }
        for volume in volumes {
            let mountURL = URL(fileURLWithPath: Self.mountPath(of: volume), isDirectory: true)
            guard (try? mountURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volumeUUID else {
                continue
            }
            var identifier = volume.f_fsid
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fsgetpath(&buffer, buffer.count, &identifier, fileID) > 0,
                  let path = buffer.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
                  path.hasPrefix("/") else { continue }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func mountPath(of volume: statfs) -> String {
        withUnsafeBytes(of: volume.f_mntonname) { raw in
            String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    fileprivate static func isAPFS(_ volume: statfs) -> Bool {
        withUnsafeBytes(of: volume.f_fstypename) { raw in
            String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self)) == "apfs"
        }
    }
}

struct FileVersion: Codable, Equatable {
    let bytes: Int64
    let modified: Date

    init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        bytes = Int64(values.fileSize ?? 0)
        modified = values.contentModificationDate ?? .distantPast
    }
}

enum MarkKind: String, Codable {
    case highlight, underline, note

    var title: String {
        switch self {
        case .highlight: "高亮"
        case .underline: "下划线"
        case .note: "笔记"
        }
    }

    var icon: String {
        switch self {
        case .highlight: "highlighter"
        case .underline: "underline"
        case .note: "note.text"
        }
    }
}

enum MarkColor: String, CaseIterable, Codable, Identifiable, Sendable {
    case yellow, green, blue, pink, purple, orange

    var id: Self { self }

    var title: String {
        switch self {
        case .yellow: "黄色"
        case .green: "绿色"
        case .blue: "蓝色"
        case .pink: "粉色"
        case .purple: "紫色"
        case .orange: "橙色"
        }
    }
}

struct MarkPlacement: Codable, Equatable, Sendable {
    let page: Int
    let bounds: CGRect
}

struct PaperMark: Codable, Equatable, Identifiable {
    var id = UUID()
    let kind: MarkKind
    let placements: [MarkPlacement]
    let excerpt: String
    var note: String
    var color: MarkColor?

    var resolvedColor: MarkColor {
        if let color { return color }
        switch kind {
        case .highlight: return .yellow
        case .underline: return .blue
        case .note: return .orange
        }
    }
}

struct SavedMarks: Codable {
    let version: FileVersion
    let marks: [PaperMark]
}

enum ExplanationContextOptions {
    static let defaultHistoryRounds = 8
    static let historyRoundsRange = 0...20

    static func normalizedHistoryRounds(_ value: Int?) -> Int {
        min(max(value ?? defaultHistoryRounds, historyRoundsRange.lowerBound), historyRoundsRange.upperBound)
    }
}

struct ReaderPreferences: Codable {
    var mode: TranslationMode = .local
    var api = APIConfiguration()
    var explanationAPI: APIConfiguration?
    var explanationFolder: String?
    var explanationHistoryRounds: Int?
    var explanationCompactionEnabled: Bool?

    var resolvedExplanationHistoryRounds: Int {
        ExplanationContextOptions.normalizedHistoryRounds(explanationHistoryRounds)
    }

    var usesExplanationCompaction: Bool {
        resolvedExplanationHistoryRounds > 0 && explanationCompactionEnabled == true
    }
}

enum ReaderError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): text
        }
    }
}

struct PaperStore {
    let directory: URL

    static func appStore() -> PaperStore {
#if QA
        let directory = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("QA-data", isDirectory: true)
#else
        let directory = URL.applicationSupportDirectory
            .appendingPathComponent("PaperCompanion", isDirectory: true)
#endif
        return PaperStore(directory: directory)
    }

    func entries() throws -> [PaperEntry] {
        try read("Library.json", default: [])
    }

    func preferences() throws -> ReaderPreferences {
        try read("Preferences.json", default: ReaderPreferences())
    }

    func marks(for id: UUID, version: FileVersion, contentHash: Data? = nil,
               allowsLegacy: Bool = true) throws -> [PaperMark] {
        if let contentHash {
            let revision: SavedMarks? = try read(marksRevisionPath(for: id, contentHash: contentHash), default: nil)
            if let revision { return revision.marks }
        }
        guard allowsLegacy else { return [] }
        let saved: SavedMarks? = try read("Marks/" + id.uuidString + ".json", default: nil)
        guard saved?.version == version else { return [] }
        return saved?.marks ?? []
    }

    func readingPosition(for id: UUID) throws -> ReadingPosition? {
        try read(readingPositionPath(for: id), default: nil)
    }

    func saveEntries(_ entries: [PaperEntry]) throws {
        try write(entries, to: "Library.json")
    }

    func savePreferences(_ value: ReaderPreferences) throws {
        try write(value, to: "Preferences.json")
    }

    func saveMarks(_ marks: [PaperMark], for id: UUID, version: FileVersion, contentHash: Data? = nil) throws {
        let path = contentHash.map { marksRevisionPath(for: id, contentHash: $0) } ?? "Marks/" + id.uuidString + ".json"
        try write(SavedMarks(version: version, marks: marks), to: path)
    }

    func saveReadingPosition(_ position: ReadingPosition, for id: UUID) throws {
        try write(position, to: readingPositionPath(for: id))
    }

    func removeReadingPosition(for id: UUID) throws {
        let url = directory.appendingPathComponent(readingPositionPath(for: id))
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func readingPositionPath(for id: UUID) -> String {
        "ReadingPositions/" + id.uuidString + ".json"
    }

    func removeMarks(for id: UUID) throws {
        for path in ["Marks/" + id.uuidString + ".json", "Marks/" + id.uuidString] {
            let url = directory.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    private func marksRevisionPath(for id: UUID, contentHash: Data) -> String {
        let filename = contentHash.map { String(format: "%02x", $0) }.joined()
        return "Marks/\(id.uuidString)/\(filename).json"
    }

    private func read<Value: Decodable>(_ path: String, default fallback: Value) throws -> Value {
        let file = directory.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: file.path) else { return fallback }
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: file))
    }

    private func write<Value: Encodable>(_ value: Value, to path: String) throws {
        let file = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: file, options: .atomic)
    }
}

func normalizeSelection(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .replacingOccurrences(of: "\u{00AD}", with: "")
        .replacingOccurrences(of: #"[\t ]*\n[\t ]*\n[\t \n]*"#, with: "\n\n", options: .regularExpression)
        .replacingOccurrences(of: #"(?<=[\p{L}\d][-‐])[\t ]*\n[\t ]*(?=\p{L})"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: #"(?<!\n)[\t ]*\n[\t ]*(?!\n)"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
