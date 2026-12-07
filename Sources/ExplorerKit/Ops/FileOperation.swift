import Foundation
import Darwin

// MARK: - Conflicts

public enum ConflictDecision: Equatable, Sendable {
    case skip, keepBoth, replace, replaceOlder, merge, cancel
}

public struct Conflict: Sendable {
    public var source: URL
    public var existing: URL
    public var isFolder: Bool
    public var sourceModified: Date?
    public var existingModified: Date?
    public var sourceSize: Int64?
    public var existingSize: Int64?
    public var remaining: Int   // how many more top-level items after this one (to offer "Apply to All")
}

/// Answer from the UI; `applyToAll` makes the decision sticky for the rest of the operation
/// (separately for files and for folders).
public struct ConflictAnswer: Sendable {
    public var decision: ConflictDecision
    public var applyToAll: Bool
    public init(_ decision: ConflictDecision, applyToAll: Bool = false) { self.decision = decision; self.applyToAll = applyToAll }
}

/// Called on the operation's worker thread; may block (e.g. while a sheet is shown).
public typealias ConflictResolver = (Conflict) -> ConflictAnswer

// MARK: - Operation

public enum FileOperationKind: String, Sendable {
    case copy, move, duplicate, trash, delete, link, alias
    public var progressTitle: String {
        switch self {
        case .copy: return "Copying..."
        case .move: return "Moving..."
        case .duplicate: return "Duplicating..."
        case .trash: return "Moving to Trash..."
        case .delete: return "Deleting..."
        case .link: return "Creating symlinks..."
        case .alias: return "Creating aliases..."
        }
    }
    public var undoTitle: String {
        switch self {
        case .copy: return "Copy"; case .move: return "Move"; case .duplicate: return "Duplicate"
        case .trash: return "Move to Trash"; case .delete: return "Delete"; case .link: return "Create Symlinks"; case .alias: return "Create Aliases"
        }
    }
}

public enum OperationState: Equatable, Sendable { case preparing, running, paused, finishing, done, cancelled, failed(String) }

/// One long-running file operation with progress, pause/resume and cancellation.
/// Observable on the main thread; work happens on a private thread.
public final class FileOperation: ObservableObject, Identifiable {
    public let id = UUID()
    public let kind: FileOperationKind
    public let sources: [URL]
    public let destination: URL?

    @Published public private(set) var state: OperationState = .preparing
    @Published public private(set) var totalBytes: Int64 = 0
    @Published public private(set) var completedBytes: Int64 = 0
    @Published public private(set) var totalItems: Int = 0
    @Published public private(set) var completedItems: Int = 0
    @Published public private(set) var currentName: String = ""
    @Published public private(set) var errors: [String] = []

    public var fractionCompleted: Double {
        if totalBytes > 0 { return min(1, Double(completedBytes) / Double(totalBytes)) }
        if totalItems > 0 { return Double(completedItems) / Double(totalItems) }
        return 0
    }

    /// The resulting top-level items (for selection after completion).
    public private(set) var results: [URL] = []
    public private(set) var undo: UndoAction?

    public var resolver: ConflictResolver = { _ in ConflictAnswer(.keepBoth) }
    public var errorHandler: ((Error, URL) -> Bool)?  // return true to continue, false to abort
    public var onFinish: ((FileOperation) -> Void)?
    public lazy var trasher = Trasher()

    private var cancelled = false
    private let pauseLock = NSCondition()
    private var paused = false
    private var stickyFile: ConflictDecision?
    private var stickyFolder: ConflictDecision?
    private var bytesSinceUpdate: Int64 = 0
    private var lastUpdate = Date.distantPast
    // Later replacements can displace earlier results at the same destination.
    private var undoSteps: [UndoAction] = []

    public init(kind: FileOperationKind, sources: [URL], destination: URL?) {
        self.kind = kind
        self.sources = sources
        self.destination = destination
    }

    // MARK: Control

    public func start() {
        let t = Thread { [weak self] in self?.run() }
        t.name = "FileOperation.\(kind.rawValue)"
        t.qualityOfService = .userInitiated
        t.start()
    }

    /// Runs synchronously on the calling thread (tests, scripting).
    public func runSync() { run() }

    public func cancel() {
        pauseLock.lock()
        cancelled = true
        pauseLock.unlock()
        resume()
    }

    public func pause() {
        pauseLock.lock(); paused = true; pauseLock.unlock()
        publish { $0.state = .paused }
    }

    public func resume() {
        pauseLock.lock(); paused = false; pauseLock.broadcast(); pauseLock.unlock()
        publish { if $0.state == .paused { $0.state = .running } }
    }

    public var isFinished: Bool {
        switch state { case .done, .cancelled, .failed: return true; default: return false }
    }

    private func checkpoint() throws {
        pauseLock.lock()
        defer { pauseLock.unlock() }
        while paused && !cancelled { pauseLock.wait() }
        if cancelled { throw OpError.cancelled }
    }

    // MARK: Publishing

    private func publish(_ f: @escaping (FileOperation) -> Void) {
        if Thread.isMainThread { f(self) } else { DispatchQueue.main.async { f(self) } }
    }

    private func publishProgress(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastUpdate) > 0.1 else { return }
        lastUpdate = now
        let b = bytesSinceUpdate
        bytesSinceUpdate = 0
        publish { $0.completedBytes += b }
    }

    // MARK: Run

    private func run() {
        do {
            // Reject remote identities before measuring sources or touching any destination.
            try LocalFileBoundary.require(sources + (destination.map { [$0] } ?? []))
            try prepare()
            publish { $0.state = .running }
            switch kind {
            case .copy: try transfer(move: false)
            case .move: try transfer(move: true)
            case .duplicate: try duplicate()
            case .trash: try trashAll()
            case .delete: try deleteAll()
            case .link, .alias: try link(alias: kind == .alias)
            }
            publishProgress(force: true)
            finish(.done)
        } catch OpError.cancelled {
            finish(.cancelled)
        } catch {
            finish(.failed(error.localizedDescription))
        }
    }

    private func finish(_ s: OperationState) {
        undo = undoSteps.count > 1 ? .composite(undoSteps) : undoSteps.first
        let r = results
        DispatchQueue.main.async {
            self.results = r
            self.state = s
            self.onFinish?(self)
        }
    }

    private func prepare() throws {
        var bytes: Int64 = 0
        var items = 0
        if kind == .copy || kind == .duplicate || (kind == .move && !sameVolumeForAll()) {
            for s in sources {
                try checkpoint()
                let (b, n) = Self.measure(s)
                bytes += b; items += n
            }
        } else {
            items = sources.count
        }
        let b = bytes, n = items
        publish { $0.totalBytes = b; $0.totalItems = n }
    }

    private func sameVolumeForAll() -> Bool {
        guard let d = destination else { return true }
        return sources.allSatisfy { Self.sameVolume($0, d) }
    }

    public static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard LocalFileBoundary.accepts(a), LocalFileBoundary.accepts(b) else { return false }
        var sa = stat(), sb = stat()
        guard lstat(a.path, &sa) == 0 else { return false }
        // Nearest existing ancestor of the destination decides its volume.
        guard b.selfAndAncestors.contains(where: { stat($0.path, &sb) == 0 }) else { return false }
        return sa.st_dev == sb.st_dev
    }

    /// Total bytes and item count under `url` (no symlink following).
    public static func measure(_ url: URL) -> (Int64, Int) {
        guard LocalFileBoundary.accepts(url) else { return (0, 0) }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return (0, 0) }
        if (st.st_mode & S_IFMT) != S_IFDIR { return (Int64(st.st_size), 1) }
        var bytes: Int64 = 0, n = 1
        if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: []) {
            for case let u as URL in e {
                n += 1
                if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                    bytes += Int64(v.fileSize ?? 0)
                }
            }
        }
        return (bytes, n)
    }

    // MARK: Copy / Move

    private func transfer(move: Bool) throws {
        guard let dest = destination else { return }
        for (i, src) in sources.enumerated() {
            try checkpoint()
            let sourceIsDirectory = isDir(src)
            if sourceIsDirectory,
               dest.resolvingSymlinksInPath().selfAndAncestors.contains(where: { Self.sameDirectory(src, $0) }) {
                if !reportError(OpError.intoItself(src), src) { throw OpError.cancelled }
                continue
            }
            var target = dest.appendingPathComponent(src.lastPathComponent)
            publish { $0.currentName = src.lastPathComponent }
            if Self.sameDirectory(src.deletingLastPathComponent(), dest) {
                if move { continue }  // moving onto itself is a no-op
                target = FileNaming.uniqueURL(in: dest, name: src.lastPathComponent, isDirectory: sourceIsDirectory)
            }
            if let placed = try place(src, at: target, move: move, remaining: sources.count - i - 1) {
                results.append(placed)
            }
        }
    }

    private static func sameDirectory(_ a: URL, _ b: URL) -> Bool {
        var first = stat(), second = stat()
        return stat(a.path, &first) == 0 && stat(b.path, &second) == 0 &&
            (first.st_mode & S_IFMT) == S_IFDIR && (second.st_mode & S_IFMT) == S_IFDIR &&
            first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// Places `src` at `target` resolving conflicts. Returns the final URL or nil if skipped.
    private func place(_ src: URL, at target: URL, move: Bool, remaining: Int) throws -> URL? {
        var target = target
        var replacing: stat?
        var existing = stat()
        if lstat(target.path, &existing) == 0 {
            let srcIsDir = isDir(src), dstIsDir = isDir(target)
            let decision = try decide(src: src, existing: target, folder: srcIsDir && dstIsDir, remaining: remaining)
            switch decision {
            case .skip:
                countSkipped(src)
                return nil
            case .cancel:
                throw OpError.cancelled
            case .keepBoth:
                target = FileNaming.uniqueURL(in: target.deletingLastPathComponent(), name: target.lastPathComponent, isDirectory: srcIsDir)
            case .replaceOlder:
                let sm = modDate(src), dm = modDate(target)
                if let sm, let dm, dm >= sm { countSkipped(src); return nil }
                replacing = existing
            case .replace:
                replacing = existing
            case .merge:
                if srcIsDir && dstIsDir {
                    return try merge(src, into: target, move: move) ? target : nil
                }
                replacing = existing
            }
        }
        if move {
            guard try moveItem(src, to: target, replacing: replacing) else { return nil }
        } else {
            guard try copyItem(src, to: target, replacing: replacing) else { return nil }
            undoSteps.append(.created([target]))
        }
        return target
    }

    private func merge(_ srcDir: URL, into dstDir: URL, move: Bool) throws -> Bool {
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil)
        } catch {
            if !reportError(error, srcDir) { throw OpError.cancelled }
            return false
        }
        for c in children {
            try checkpoint()
            _ = try place(c, at: dstDir.appendingPathComponent(c.lastPathComponent), move: move, remaining: 1)
        }
        if move, ((try? FileManager.default.contentsOfDirectory(atPath: srcDir.path)) ?? ["x"]).isEmpty {
            try? FileManager.default.removeItem(at: srcDir)
        }
        return true
    }

    private func decide(src: URL, existing: URL, folder: Bool, remaining: Int) throws -> ConflictDecision {
        if folder, let s = stickyFolder { return s }
        if !folder, let s = stickyFile { return s }
        let c = Conflict(source: src, existing: existing, isFolder: folder,
                         sourceModified: modDate(src), existingModified: modDate(existing),
                         sourceSize: Self.measure(src).0, existingSize: Self.measure(existing).0, remaining: remaining)
        let a = resolver(c)
        if a.applyToAll { if folder { stickyFolder = a.decision } else { stickyFile = a.decision } }
        return a.decision
    }

    private func replaceExisting(_ url: URL, expected: stat) throws -> MovePair? {
        var current = stat()
        if lstat(url.path, &current) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard current.st_dev == expected.st_dev, current.st_ino == expected.st_ino else {
            throw POSIXError(.EEXIST)
        }
        return MovePair(from: url, to: try trasher.trash(url))
    }

    private func countSkipped(_ src: URL) {
        let (b, n) = Self.measure(src)
        bytesSinceUpdate += b
        publish { $0.completedItems += n }
    }

    private func moveItem(_ src: URL, to dst: URL, replacing: stat?) throws -> Bool {
        let fm = FileManager.default
        if Self.sameVolume(src, dst.deletingLastPathComponent()) {
            var replacement: MovePair?
            do {
                if let replacing { replacement = try replaceExisting(dst, expected: replacing) }
                if let replacement { undoSteps.append(.trashed([replacement])) }
                try fm.moveItem(at: src, to: dst)
            } catch {
                var failure = error
                if let replacement {
                    do {
                        try fm.moveItem(at: replacement.to, to: replacement.from)
                        undoSteps.removeLast()
                    } catch {
                        failure = OpError.message("\(failure.localizedDescription) The original destination remains in Trash at “\(replacement.to.path)”.")
                    }
                }
                if !reportError(failure, src) { throw OpError.cancelled }
                return false
            }
            undoSteps.append(.moved([MovePair(from: src, to: dst)]))
            publish { $0.completedItems += 1 }
        } else {
            // Cross-volume: copy then remove source.
            guard try copyItem(src, to: dst, replacing: replacing) else { return false }
            do {
                try fm.removeItem(at: src)
                undoSteps.append(.moved([MovePair(from: src, to: dst)]))
            } catch {
                undoSteps.append(.created([dst]))
                if !reportError(error, src) { throw OpError.cancelled }
            }
        }
        return true
    }

    // MARK: copyfile with progress

    private final class CopyContext {
        weak var op: FileOperation?
        var lastCopied: off_t = 0
        var error: NSError?
        init(_ op: FileOperation) { self.op = op }
    }

    private static let copyBlockingFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    private func copyItem(_ src: URL, to dst: URL, replacing: stat? = nil) throws -> Bool {
        try checkpoint()
        // Stage on the destination volume. A failed or cancelled copy only owns its staging folder.
        let stage = dst.deletingLastPathComponent().appendingPathComponent(".explorer-copy-" + UUID().uuidString, isDirectory: true)
        do {
            guard mkdir(stage.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { discardCopyStage(stage) }
            let payload = stage.appendingPathComponent("item")
            try copyContents(src, to: payload)
            try checkpoint()
            try publishCopy(payload, to: dst, replacing: replacing)
            return true
        } catch OpError.cancelled {
            throw OpError.cancelled
        } catch {
            if !reportError(error, src) { throw OpError.cancelled }
            return false
        }
    }

    private func discardCopyStage(_ stage: URL) {
        let fm = FileManager.default
        if (try? fm.removeItem(at: stage)) != nil { return }
        // A failed copy or publication may have left items with the source's flags, modes and ACLs.
        _ = Self.removeExtendedACL(stage)
        guard let items = fm.enumerator(at: stage, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in items {
            var info = stat()
            guard lstat(item.path, &info) == 0 else { continue }
            let removableFlags = info.st_flags & ~Self.copyBlockingFlags
            if removableFlags != info.st_flags { _ = lchflags(item.path, removableFlags) }
            _ = Self.removeExtendedACL(item)
            if (info.st_mode & S_IFMT) == S_IFDIR { _ = chmod(item.path, 0o700) }
        }
        try? fm.removeItem(at: stage)
    }

    /// Clears an item's extended ACL. A "deny delete" entry, as on ~/Documents, blocks renaming and removing it.
    @discardableResult
    private static func removeExtendedACL(_ url: URL) -> Bool {
        guard let empty = acl_init(0) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        return acl_set_link_np(url.path, ACL_TYPE_EXTENDED, empty) == 0
    }

    private func publishCopy(_ payload: URL, to dst: URL, replacing: stat?) throws {
        func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard lstat(payload.path, &info) == 0 else { throw posixError() }
        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR

        // Moving the payload out of the staging folder needs the copied metadata held back:
        // locks and deny-delete ACLs block any rename, and an unwritable folder cannot change parents.
        let flags = info.st_flags
        let movableFlags = flags & ~Self.copyBlockingFlags
        if flags != movableFlags {
            guard lchflags(payload.path, movableFlags) == 0 else { throw posixError() }
        }
        let acl = acl_get_link_np(payload.path, ACL_TYPE_EXTENDED)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        if acl != nil, !Self.removeExtendedACL(payload) { throw posixError() }
        let mode = info.st_mode & 0o7777
        let movableMode = isDirectory ? mode | S_IRWXU : mode
        if movableMode != mode {
            guard chmod(payload.path, movableMode) == 0 else { throw posixError() }
        }

        if let replacing, let replacement = try replaceExisting(dst, expected: replacing) {
            undoSteps.append(.trashed([replacement]))
        }
        if renamex_np(payload.path, dst.path, UInt32(RENAME_EXCL)) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            guard code == .ENOTSUP else { throw POSIXError(code) }
            try FileManager.default.moveItem(at: payload, to: dst)
        }

        // The copy is published. Restore its metadata, locks last since they block the other changes.
        var restored = true
        if movableMode != mode, chmod(dst.path, mode) != 0 { restored = false }
        if restored, let acl, acl_set_link_np(dst.path, ACL_TYPE_EXTENDED, acl) != 0 { restored = false }
        if restored, flags != movableFlags, lchflags(dst.path, flags) != 0 { restored = false }
        if !restored {
            let error = posixError()
            undoSteps.append(.created([dst]))
            throw error
        }
    }

    private func copyContents(_ src: URL, to dst: URL) throws {
        try checkpoint()
        guard let state = copyfile_state_alloc() else { throw OpError.message("copyfile_state_alloc failed") }
        defer { copyfile_state_free(state) }
        let ctx = CopyContext(self)
        let ctxPtr = Unmanaged.passRetained(ctx)
        defer { ctxPtr.release() }
        let cb: copyfile_callback_t = { what, stage, state, src, dst, ctxRaw in
            guard let ctxRaw else { return COPYFILE_CONTINUE }
            let ctx = Unmanaged<CopyContext>.fromOpaque(ctxRaw).takeUnretainedValue()
            guard let op = ctx.op else { return COPYFILE_QUIT }
            if stage == COPYFILE_ERR {
                let code = errno == 0 ? EIO : errno
                let source = src.map { String(cString: $0) }
                ctx.error = NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                                    userInfo: source.map { [NSFilePathErrorKey: $0] })
                return COPYFILE_QUIT
            }
            do { try op.checkpoint() } catch { return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                op.bytesSinceUpdate += Int64(copied - ctx.lastCopied)
                ctx.lastCopied = copied
                op.publishProgress()
            } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START {
                ctx.lastCopied = 0
                if let src { let n = (String(cString: src) as NSString).lastPathComponent; DispatchQueue.main.async { op.currentName = n } }
            } else if (what == COPYFILE_RECURSE_FILE || what == COPYFILE_RECURSE_DIR) && stage == COPYFILE_FINISH {
                DispatchQueue.main.async { op.completedItems += 1 }
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(cb, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), ctxPtr.toOpaque())
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_CLONE | COPYFILE_EXCL)
        let r = copyfile(src.path, dst.path, state, flags)
        let errorCode = errno
        try checkpoint()
        if let error = ctx.error { throw error }
        if r != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errorCode), userInfo: [NSFilePathErrorKey: src.path])
        }
        if !isDir(src) { publish { $0.completedItems += 1 } }
        publishProgress(force: true)
    }

    // MARK: Duplicate

    private func duplicate() throws {
        for s in sources {
            try checkpoint()
            let d = FileNaming.duplicateURL(for: s)
            publish { $0.currentName = s.lastPathComponent }
            guard try copyItem(s, to: d) else { continue }
            undoSteps.append(.created([d]))
            results.append(d)
        }
    }

    // MARK: Trash / delete

    private func trashAll() throws {
        var receipts: [MovePair] = []
        // Keep a single receipt batch for Cut via Trash and retain it if cancelled.
        defer { if !receipts.isEmpty { undoSteps.append(.trashed(receipts)) } }
        for s in sources {
            try checkpoint()
            publish { $0.currentName = s.lastPathComponent }
            do {
                let t = try trasher.trash(s)
                receipts.append(MovePair(from: s, to: t))
                results.append(t)
            } catch {
                if !reportError(error, s) { break }
            }
            publish { $0.completedItems += 1 }
        }
    }

    private func deleteAll() throws {
        for s in sources {
            try checkpoint()
            publish { $0.currentName = s.lastPathComponent }
            do { try FileManager.default.removeItem(at: s) } catch { if !reportError(error, s) { break } }
            publish { $0.completedItems += 1 }
        }
    }

    // MARK: Links

    private func link(alias: Bool) throws {
        guard let dest = destination else { return }
        for s in sources {
            try checkpoint()
            let name = alias ? s.lastPathComponent + " alias" : s.lastPathComponent
            let target = FileNaming.uniqueURL(in: dest, name: name, isDirectory: false)
            do {
                if alias {
                    let data = try s.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
                    try URL.writeBookmarkData(data, to: target)
                } else {
                    guard FileNaming.defaultExists(s) else {
                        throw OpError.message(String(format: "Couldn’t not create the symbolic link because the file “%@” doesn’t exist", s.lastPathComponent))
                    }
                    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: s)
                }
                undoSteps.append(.created([target]))
                results.append(target)
            } catch {
                if !reportError(error, s) { break }
            }
            publish { $0.completedItems += 1 }
        }
    }

    // MARK: Helpers

    private func reportError(_ e: Error, _ u: URL) -> Bool {
        let msg = e.localizedDescription
        publish { $0.errors.append(msg) }
        return errorHandler?(e, u) ?? true
    }

    private func isDir(_ u: URL) -> Bool {
        var st = stat()
        return lstat(u.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private func modDate(_ u: URL) -> Date? {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
