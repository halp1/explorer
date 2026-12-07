import XCTest
@testable import ExplorerKit

final class ProtectedCopyTests: XCTestCase {
    private func chmod(_ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/chmod")
        p.arguments = arguments
        try p.run()
        p.waitUntilExit()
    }

    private func run(_ op: FileOperation) -> FileOperation {
        let exp = expectation(description: "op")
        op.onFinish = { _ in exp.fulfill() }
        op.start()
        wait(for: [exp], timeout: 20)
        return op
    }

    private func hasDenyDeleteACL(_ url: URL) -> Bool {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var length = 0
        guard let text = acl_to_text(acl, &length) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(text)) }
        return String(cString: text).contains("deny") && String(cString: text).contains("delete")
    }

    private func permissions(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    // macOS puts "everyone deny delete" on ~/Desktop, ~/Documents and ~/Downloads, and an unwritable
    // folder cannot move to a new parent. copyfile carries both to the staged copy, which must
    // still be published with the same metadata.
    func testCopyPublishesItemsWhoseMetadataBlocksRenaming() throws {
        let fm = FileManager.default
        let t = TempDir()
        defer { try? chmod(["-R", "-N", t.url.path]); try? chmod(["-R", "u+w", t.url.path]) }

        let aclFolder = t.dir("src/Documents")
        t.file("src/Documents/notes.txt", "notes")
        try chmod(["+a", "everyone deny delete", aclFolder.path])
        let aclFile = t.file("src/receipt.pdf", "receipt")
        try chmod(["+a", "everyone deny delete", aclFile.path])
        let readOnlyFolder = t.dir("src/Volume")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyFolder.path)

        let cases: [(source: URL, child: String?, acl: Bool, mode: mode_t?)] = [
            (aclFolder, "notes.txt", true, nil),
            (aclFile, nil, true, nil),
            (readOnlyFolder, nil, false, 0o555),
        ]
        for c in cases {
            let name = c.source.lastPathComponent
            let dest = t.dir("dest-" + name)
            let op = run(FileOperation(kind: .copy, sources: [c.source], destination: dest))
            let copy = dest.appendingPathComponent(name)
            XCTAssertEqual(op.errors, [], name)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [name], name)
            if let child = c.child {
                XCTAssertTrue(fm.fileExists(atPath: copy.appendingPathComponent(child).path), name)
            }
            XCTAssertEqual(hasDenyDeleteACL(copy), c.acl, name)
            if let mode = c.mode { XCTAssertEqual(permissions(copy), mode, name) }
        }
    }

    func testFailedCopyOfProtectedFolderLeavesNoStagingFolder() throws {
        let fm = FileManager.default
        let t = TempDir()
        defer { try? chmod(["-R", "-N", t.url.path]); try? chmod(["-R", "u+rw", t.url.path]) }
        let documents = t.dir("src/Documents")
        t.file("src/Documents/a.txt", "a")
        let unreadable = t.file("src/Documents/z.txt", "z")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        guard !fm.isReadableFile(atPath: unreadable.path) else { throw XCTSkip("The test user can read mode 000 files") }
        try chmod(["+a", "everyone deny delete", documents.path])
        let dest = t.dir("dest")

        let op = run(FileOperation(kind: .copy, sources: [documents], destination: dest))
        XCTAssertEqual(op.errors.count, 1)
        XCTAssertNil(op.undo)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [])
    }
}
