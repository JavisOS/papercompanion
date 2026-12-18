import Darwin
import Foundation

struct ProjectFileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    private let modified: Int
    private let modifiedNanoseconds: Int
    private let changed: Int
    private let changedNanoseconds: Int

    private init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }

    func sameFile(as other: Self) -> Bool { device == other.device && inode == other.inode }

    static func read(_ file: URL, directory: Bool = false) throws -> Self? {
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw WorkspaceError("无法检查「\(file.lastPathComponent)」。请检查文件权限。")
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(directory ? S_IFDIR : S_IFREG) else {
            throw WorkspaceError("「\(file.lastPathComponent)」的类型不符合要求。请拖入普通文件，不能替换文件夹或链接。")
        }
        return Self(info)
    }
}

/// A confirmation authorizes only these files in this particular directory.
struct WritingImport: Identifiable, Sendable {
    struct Entry: Sendable {
        let source: URL
        let target: URL
        let incoming: ProjectFileStamp
        let existing: ProjectFileStamp?
        var renameFlags: UInt32 { UInt32(existing == nil ? RENAME_EXCL : RENAME_SWAP) }
    }

    let id = UUID()
    let session: UUID
    let directory: URL
    let entries: [Entry]
    private let directoryIdentity: ProjectFileStamp
    var replacements: [URL] { entries.filter { $0.existing != nil }.map(\.target) }

    init(files: [URL], destination: URL, project: URL, session: UUID) throws {
        let folder = destination.standardizedFileURL
        guard folder.isFileURL, folder.path == project.path || folder.path.hasPrefix(project.path + "/"),
              folder.resolvingSymlinksInPath().path == folder.path,
              let identity = try ProjectFileStamp.read(folder, directory: true) else {
            throw WorkspaceError("请选择当前项目内的文件夹。")
        }
        self.session = session
        directory = folder
        directoryIdentity = identity
        var names = Set<String>()
        var planned: [Entry] = []
        for url in files {
            let source = url.standardizedFileURL
            let name = source.lastPathComponent
            guard source.isFileURL, !name.hasPrefix("."), !name.isEmpty,
                  let incoming = try ProjectFileStamp.read(source) else {
                throw WorkspaceError("请选择本机可读取的普通文件。")
            }
            let target = folder.appendingPathComponent(name, isDirectory: false)
            let existing = try ProjectFileStamp.read(target)
            if let existing, existing.sameFile(as: incoming) { continue }
            guard names.insert(name.lowercased()).inserted else {
                throw WorkspaceError("拖入的文件里有多份「\(name)」。请分开添加。")
            }
            planned.append(Entry(source: source, target: target, incoming: incoming, existing: existing))
        }
        guard !planned.isEmpty else { throw WorkspaceError("文件已经在这个文件夹中。") }
        entries = planned
    }

    private func validateFolder() throws {
        guard directory.resolvingSymlinksInPath().path == directory.path,
              let identity = try ProjectFileStamp.read(directory, directory: true),
              directoryIdentity.sameFile(as: identity) else {
            throw WorkspaceError("目标文件夹已改变，请重新拖入。")
        }
    }

    private func validate(_ entry: Entry) throws {
        try validateFolder()
        guard try ProjectFileStamp.read(entry.source) == entry.incoming,
              try ProjectFileStamp.read(entry.target) == entry.existing else {
            throw WorkspaceError("「\(entry.target.lastPathComponent)」在导入期间有变化，请核对后重新拖入。")
        }
    }

    // Copy on a worker thread. No project file changes until all copies succeed.
    func stage() throws -> URL {
        try validateFolder()
        let staging = directory.appendingPathComponent(".zhijian-import-" + id.uuidString, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for entry in entries {
                try validate(entry)
                let copy = staging.appendingPathComponent(entry.target.lastPathComponent)
                try manager.copyItem(at: entry.source, to: copy)
                guard try ProjectFileStamp.read(copy) != nil else { throw WorkspaceError("复制文件失败。") }
                if WritingProjectItem.supportsEditing(copy), String(data: try Data(contentsOf: copy), encoding: .utf8) == nil {
                    throw WorkspaceError("「\(entry.target.lastPathComponent)」无法用 UTF-8 打开。请转换编码后再导入。")
                }
            }
            return staging
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    // All renames stay on the same volume. Preserve the previous files until
    // the last rename succeeds so an interrupted batch can be rolled back.
    func install(from staging: URL) throws {
        var installed: [(Entry, URL, ProjectFileStamp)] = []
        do {
            for entry in entries {
                try validate(entry)
                let copy = staging.appendingPathComponent(entry.target.lastPathComponent)
                guard let stamp = try ProjectFileStamp.read(copy),
                      renamex_np(copy.path, entry.target.path, entry.renameFlags) == 0 else {
                    throw WorkspaceError("未能写入「\(entry.target.lastPathComponent)」。请检查权限和文件夹内容。")
                }
                installed.append((entry, copy, stamp))
                if let old = entry.existing, try ProjectFileStamp.read(copy)?.sameFile(as: old) != true {
                    throw WorkspaceError("目标文件已改变，请核对后重新拖入。")
                }
            }
        } catch {
            var restored = true
            for (entry, copy, stamp) in installed.reversed() {
                guard let current = try? ProjectFileStamp.read(entry.target), stamp.sameFile(as: current),
                      renamex_np(entry.target.path, copy.path, entry.renameFlags) == 0 else {
                    restored = false
                    continue
                }
            }
            if !restored {
                throw WorkspaceError("导入中断，无法完全恢复。请检查备份文件夹 \(staging.path)。")
            }
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        try? FileManager.default.removeItem(at: staging)
    }
}
