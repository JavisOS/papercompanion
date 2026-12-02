import CryptoKit
import Darwin
import Foundation

enum WritingHistoryReason: String, Codable, Sendable {
    case opened, automatic, manual, beforeRestore, restored
}

struct WritingHistoryVersion: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let reason: WritingHistoryReason
    let title: String?
}

enum WritingHistoryChangeKind: String, Sendable {
    case added, modified, removed
}

struct WritingHistoryDiffLine: Identifiable, Sendable {
    enum Kind: String, Sendable { case added, removed, context }

    let kind: Kind
    let lineNumber: Int
    let text: String

    var id: String { "\(kind.rawValue)-\(lineNumber)" }
}

struct WritingHistoryChange: Identifiable, Sendable {
    let path: String
    let kind: WritingHistoryChangeKind
    let lines: [WritingHistoryDiffLine]
    let isTruncated: Bool

    var id: String { path }
}

struct WritingHistoryStore: Sendable {
    static let maximumVersions = 80
    static let maximumBytes = 64 * 1024 * 1024

    let directory: URL

    func versions(for project: URL) throws -> [WritingHistoryVersion] {
        try lockedProject(project, creating: false) { root, folder in
            try readIndex(root, in: folder).snapshots.map(\.version)
        } ?? []
    }

    @discardableResult
    func record(project: URL, files: [URL], reason: WritingHistoryReason, title: String? = nil) throws -> WritingHistoryVersion? {
        let root = try canonicalProject(project)
        let contents = try capture(files, in: root)
        return try lockedProject(root, creating: true) { root, folder -> WritingHistoryVersion? in
            var index = try readIndex(root, in: folder)
            let objects = folder.appendingPathComponent("Objects", isDirectory: true)
            var referenced = index.referencedObjects
            defer { pruneObjects(in: objects, keeping: referenced) }

            let blobs = contents.mapValues { Blob(digest: Self.digest($0), bytes: $0.count) }
            let label = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTitle = label.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
            if index.snapshots.first?.blobs == blobs,
               !(reason == .manual && cleanTitle != nil && cleanTitle != index.snapshots.first?.version.title) {
                return nil
            }

            try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            for (path, blob) in blobs {
                let destination = objects.appendingPathComponent(blob.digest)
                guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
                guard let data = contents[path] else { throw HistoryError.damaged }
                try data.write(to: destination, options: .atomic)
            }
            let version = WritingHistoryVersion(id: UUID(), date: Date(), reason: reason, title: cleanTitle)
            index.snapshots.insert(Snapshot(version: version, blobs: blobs), at: 0)
            index.snapshots = Array(index.snapshots.prefix(Self.maximumVersions))
            let encoder = JSONEncoder()
            var manifest = try encoder.encode(index)
            while manifest.count + index.objectBytes > Self.maximumBytes {
                guard index.snapshots.count > 1 else { throw HistoryError.sizeLimit }
                index.snapshots.removeLast()
                manifest = try encoder.encode(index)
            }
            try manifest.write(to: folder.appendingPathComponent("Index.json"), options: .atomic)
            referenced = index.referencedObjects
            return version
        } ?? nil
    }

    func snapshot(for project: URL, version: UUID) throws -> [String: Data] {
        guard let contents = try lockedProject(project, creating: false, body: { root, folder in
            let index = try readIndex(root, in: folder)
            guard let snapshot = index.snapshots.first(where: { $0.version.id == version }) else {
                throw HistoryError.missingVersion
            }
            return try snapshot.blobs.mapValues { try readObject($0, in: folder) }
        }) else { throw HistoryError.missingVersion }
        return contents
    }

    func changes(for project: URL, version: UUID) throws -> [WritingHistoryChange] {
        guard let changes = try lockedProject(project, creating: false, body: { root, folder -> [WritingHistoryChange] in
            let index = try readIndex(root, in: folder)
            guard let offset = index.snapshots.firstIndex(where: { $0.version.id == version }) else {
                throw HistoryError.missingVersion
            }
            // The oldest retained snapshot is the baseline for comparisons.
            guard offset + 1 < index.snapshots.count else { return [] }
            let current = index.snapshots[offset].blobs
            let previous = index.snapshots[offset + 1].blobs
            return try Set(current.keys).union(previous.keys).sorted().compactMap { path in
                let old = previous[path]
                let new = current[path]
                guard old != new else { return nil }
                let kind: WritingHistoryChangeKind = old == nil ? .added : (new == nil ? .removed : .modified)
                guard (old?.bytes ?? 0) + (new?.bytes ?? 0) <= HistoryDiff.maximumInputBytes else {
                    return WritingHistoryChange(path: path, kind: kind, lines: [], isTruncated: true)
                }
                let before = try old.map { try readObject($0, in: folder) } ?? Data()
                let after = try new.map { try readObject($0, in: folder) } ?? Data()
                let diff = HistoryDiff(before: before, after: after)
                return WritingHistoryChange(path: path, kind: kind, lines: diff.lines, isTruncated: diff.isTruncated)
            }
        }) else { throw HistoryError.missingVersion }
        return changes
    }

    private struct Blob: Codable, Equatable {
        let digest: String
        let bytes: Int
    }

    private struct Snapshot: Codable {
        let version: WritingHistoryVersion
        let blobs: [String: Blob]
    }

    private struct Index: Codable {
        let projectPath: String
        var snapshots: [Snapshot] = []

        var referencedObjects: Set<String> {
            Set(snapshots.flatMap { $0.blobs.values.map(\.digest) })
        }

        var objectBytes: Int {
            var seen: Set<String> = []
            return snapshots.reduce(0) { total, snapshot in
                snapshot.blobs.values.reduce(total) { count, blob in
                    seen.insert(blob.digest).inserted ? count + blob.bytes : count
                }
            }
        }
    }

    private func canonicalProject(_ project: URL) throws -> URL {
        guard project.isFileURL else { throw HistoryError.invalidSource }
        return URL(fileURLWithPath: project.standardizedFileURL.resolvingSymlinksInPath().path, isDirectory: true)
    }

    private func lockedProject<Value>(
        _ project: URL, creating: Bool, body: (URL, URL) throws -> Value
    ) throws -> Value? {
        let root = try canonicalProject(project)
        let key = Self.digest(Data(root.path.utf8))
        let folder = directory.appendingPathComponent(key, isDirectory: true)
        if creating {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } else if !FileManager.default.fileExists(atPath: folder.path) {
            return nil
        }

        let lock = folder.appendingPathComponent("Lock")
        let descriptor = Darwin.open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw HistoryError.lock }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, creating ? LOCK_EX : LOCK_SH) == 0 else { throw HistoryError.lock }
        return try body(root, folder)
    }

    private func readIndex(_ root: URL, in folder: URL) throws -> Index {
        let url = folder.appendingPathComponent("Index.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return Index(projectPath: root.path) }
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
        guard index.projectPath == root.path, index.snapshots.count <= Self.maximumVersions,
              index.snapshots.allSatisfy({ snapshot in
                  snapshot.blobs.allSatisfy { path, blob in
                      Self.isSourcePath(path) && Self.isDigest(blob.digest) && (0...Self.maximumBytes).contains(blob.bytes)
                  }
              }) else { throw HistoryError.damaged }
        return index
    }

    private func capture(_ files: [URL], in root: URL) throws -> [String: Data] {
        let prefix = root.path == "/" ? "/" : root.path + "/"
        var contents: [String: Data] = [:]
        var bytes = 0
        for file in files {
            guard file.isFileURL else { continue }
            let url = URL(fileURLWithPath: file.standardizedFileURL.path)
            guard url.path.hasPrefix(prefix), url.resolvingSymlinksInPath().path == url.path else { continue }
            let path = String(url.path.dropFirst(prefix.count))
            guard Self.isSourcePath(path), contents[path] == nil,
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true else { continue }
            guard (info.fileSize ?? 0) <= Self.maximumBytes - bytes else { throw HistoryError.sizeLimit }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch CocoaError.fileReadNoSuchFile {
                continue
            }
            guard data.count <= Self.maximumBytes - bytes else { throw HistoryError.sizeLimit }
            bytes += data.count
            contents[path] = data
        }
        return contents
    }

    private func readObject(_ blob: Blob, in folder: URL) throws -> Data {
        let object = folder.appendingPathComponent("Objects", isDirectory: true).appendingPathComponent(blob.digest)
        let size = try object.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size == blob.bytes else { throw HistoryError.damaged }
        let data = try Data(contentsOf: object)
        guard Self.digest(data) == blob.digest else { throw HistoryError.damaged }
        return data
    }

    private func pruneObjects(in folder: URL, keeping: Set<String>) {
        guard let objects = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for object in objects where Self.isDigest(object.lastPathComponent) && !keeping.contains(object.lastPathComponent) {
            try? FileManager.default.removeItem(at: object)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isSourcePath(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let name = components.last, !path.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        return WritingProjectItem.supportsEditing(URL(fileURLWithPath: String(name)))
    }
}

private struct HistoryDiff {
    static let maximumInputBytes = 384 * 1024
    private static let maximumChangedLines = 2_500
    private static let maximumOutputLines = 250
    private static let maximumLineLength = 6_000

    let lines: [WritingHistoryDiffLine]
    let isTruncated: Bool

    init(before: Data, after: Data) {
        let old = Self.split(before)
        let new = Self.split(after)
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var oldEnd = old.count
        var newEnd = new.count
        while oldEnd > prefix, newEnd > prefix, old[oldEnd - 1] == new[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        let oldCore = Array(old[prefix..<oldEnd])
        let newCore = Array(new[prefix..<newEnd])
        guard oldCore.count <= Self.maximumChangedLines, newCore.count <= Self.maximumChangedLines else {
            lines = []
            isTruncated = true
            return
        }

        let delta = newCore.difference(from: oldCore)
        if delta.isEmpty {
            lines = []
            isTruncated = false
            return
        }
        let removes = Set(delta.removals.compactMap { change -> Int? in
            if case .remove(let index, _, _) = change { return index }
            return nil
        })
        let inserts = Set(delta.insertions.compactMap { change -> Int? in
            if case .insert(let index, _, _) = change { return index }
            return nil
        })
        var rows: [WritingHistoryDiffLine] = []
        var truncated = false

        func append(_ kind: WritingHistoryDiffLine.Kind, _ line: Int, _ text: String) {
            if rows.count >= Self.maximumOutputLines {
                truncated = true
                return
            }
            let visible = String(text.prefix(Self.maximumLineLength))
            if visible != text { truncated = true }
            rows.append(WritingHistoryDiffLine(kind: kind, lineNumber: line + 1, text: visible))
        }

        for index in max(0, prefix - 2)..<prefix { append(.context, index, new[index]) }
        var oldLine = 0
        var newLine = 0
        var precedingChanges = 0
        while oldLine < oldCore.count || newLine < newCore.count {
            if removes.contains(oldLine) {
                append(.removed, prefix + oldLine, oldCore[oldLine])
                oldLine += 1
                precedingChanges = 2
            } else if inserts.contains(newLine) {
                append(.added, prefix + newLine, newCore[newLine])
                newLine += 1
                precedingChanges = 2
            } else {
                let upcoming = (1...2).contains { removes.contains(oldLine + $0) || inserts.contains(newLine + $0) }
                if precedingChanges > 0 || upcoming {
                    append(.context, prefix + newLine, newCore[newLine])
                }
                precedingChanges = max(0, precedingChanges - 1)
                oldLine += 1
                newLine += 1
            }
        }
        for index in newEnd..<min(new.count, newEnd + 2) { append(.context, index, new[index]) }
        lines = rows
        isTruncated = truncated
    }

    private static func split(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }
}

private enum HistoryError: LocalizedError {
    case invalidSource, missingVersion, damaged, lock, sizeLimit

    var errorDescription: String? {
        switch self {
        case .invalidSource: "请选择本机的 LaTeX 项目。"
        case .missingVersion: "找不到这个历史版本。"
        case .damaged: "本机版本历史不完整，暂时无法读取。"
        case .lock: "本机版本历史暂时无法访问，请重试。"
        case .sizeLimit: "此项目的源码超过版本历史的 64 MiB 上限。"
        }
    }
}
