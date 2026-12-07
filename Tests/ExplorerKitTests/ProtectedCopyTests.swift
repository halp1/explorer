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

    // macOS puts "everyone deny delete" on ~/Desktop, ~/Documents and ~/Downloads.
    // copyfile carries the ACL to the copy, which must still land at its destination.
    func testCopyOfFolderWithDenyDeleteACLIsPublished() throws {
        let fm = FileManager.default
        let t = TempDir()
        let documents = t.dir("home/Documents")
        t.file("home/Documents/notes.txt", "notes")
        try chmod(["+a", "everyone deny delete", documents.path])
        let dest = t.dir("backup")
        defer { try? chmod(["-R", "-N", t.url.path]) }

        let op = run(FileOperation(kind: .copy, sources: [documents], destination: dest))
        XCTAssertEqual(op.errors, [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), ["Documents"])
        XCTAssertEqual(t.read("backup/Documents/notes.txt"), "notes")
    }
}
