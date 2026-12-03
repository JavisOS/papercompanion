import Darwin
import Dispatch
import Foundation

@MainActor
final class PaperFileWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []

    init(url: URL, changed: @escaping @MainActor () -> Void) {
        // Editors may finish a save by renaming a new file into place, so watch the directory as well as the open file.
        let watched: [(URL, DispatchSource.FileSystemEvent)] = [
            (url, [.write, .extend, .attrib, .rename, .delete, .revoke]),
            (url.deletingLastPathComponent(), [.write, .rename, .delete, .revoke])
        ]
        for (location, events) in watched {
            let descriptor = open(location.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { changed() } }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources.append(source)
        }
    }

    deinit {
        for source in sources { source.cancel() }
    }
}
