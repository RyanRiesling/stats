// Directory analysis adapted from exelban/space (MIT, Copyright © 2025 Serhiy Mytrovtsiy).
import Foundation
import Darwin

final class SpaceEntry: NSObject {
    enum Note {
        case unreadable, anotherVolume, alreadyCounted
    }

    let name: String
    let modified: Date?
    var bytes: Int64 = 0
    var children: [SpaceEntry]?
    var note: Note?

    init(name: String, info: stat? = nil) {
        self.name = name
        self.modified = info.map { Date(timeIntervalSince1970: Double($0.st_mtimespec.tv_sec)) }
    }
}

struct SpaceScan {
    let root: SpaceEntry
    let files: Int
    let folders: Int
    let unreadable: Int
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        self.device = info.st_dev
        self.inode = info.st_ino
    }
}

enum SpaceScanner {
    static func scan(_ rootPath: String, includeHidden: Bool, cancelled: () -> Bool = { false },
                     progress: (Int) -> Void = { _ in }) throws -> SpaceScan {
        var rootInfo = stat()
        guard lstat(rootPath, &rootInfo) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: rootPath])
        }
        guard rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: [NSFilePathErrorKey: rootPath,
                NSLocalizedDescriptionKey: NSLocalizedString("Choose a directory to scan.", comment: "")])
        }

        var devices: Set<dev_t> = [rootInfo.st_dev]
        if rootPath == "/" {
            // The writable part of the startup disk is mounted separately on modern macOS.
            var data = stat()
            if lstat("/System/Volumes/Data", &data) == 0 { devices.insert(data.st_dev) }
        }

        var visited = Set<FileIdentity>()
        var folders = 0
        var files = 0
        var unreadable = 0
        var lastUpdate = ProcessInfo.processInfo.systemUptime

        func visit(_ path: String, name: String, info: stat) throws -> SpaceEntry {
            let node = SpaceEntry(name: name, info: info)
            let directory = info.st_mode & S_IFMT == S_IFDIR
            if directory { folders += 1 } else { files += 1 }
            let count = folders + files
            if count.isMultiple(of: 256) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastUpdate >= 0.25 {
                    progress(count)
                    lastUpdate = now
                }
            }

            if !devices.contains(info.st_dev) {
                node.note = .anotherVolume
                return node
            }
            if directory || info.st_nlink > 1 {
                guard visited.insert(FileIdentity(info)).inserted else {
                    node.note = .alreadyCounted
                    return node
                }
            }

            // Count allocated blocks, including sparse files. lstat keeps symbolic links as leaves.
            node.bytes = Int64(info.st_blocks) * 512
            guard directory else { return node }
            let names: [String]
            do {
                names = try autoreleasepool { try FileManager.default.contentsOfDirectory(atPath: path) }
            } catch {
                if path == rootPath { throw error }
                unreadable += 1
                node.note = .unreadable
                return node
            }
            node.children = []
            // Prefer user-facing paths such as /Users before visiting their APFS aliases in /System.
            var ordered = names
            if path == "/", let index = ordered.firstIndex(of: "System") {
                ordered.append(ordered.remove(at: index))
            }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            for name in ordered {
                if cancelled() { throw CancellationError() }
                if !includeHidden && name.hasPrefix(".") { continue }
                let childPath = prefix + name
                var childInfo = stat()
                guard lstat(childPath, &childInfo) == 0 else {
                    unreadable += 1
                    let missing = SpaceEntry(name: name)
                    missing.note = .unreadable
                    node.children?.append(missing)
                    continue
                }
                if !includeHidden && childInfo.st_flags & UInt32(UF_HIDDEN) != 0 { continue }
                let child = try visit(childPath, name: name, info: childInfo)
                node.children?.append(child)
                node.bytes += child.bytes
            }
            return node
        }

        if cancelled() { throw CancellationError() }
        let root = try visit(rootPath, name: rootPath, info: rootInfo)
        return SpaceScan(root: root, files: files, folders: folders - 1, unreadable: unreadable)
    }
}
