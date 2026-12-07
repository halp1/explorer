import XCTest
@testable import ExplorerKit

final class BatchRenameRollbackTests: XCTestCase {
    func testLateFinalizationFailureRestoresPublishedAndStagedSources() throws {
        let t = TempDir()
        let a = t.file("A", "original A")
        let child = t.file("B/child", "original child")
        let b = t.dir("B")
        let results = [
            RenameResult(url: a, newName: "B"),
            RenameResult(url: child, newName: "renamed-child"),
            RenameResult(url: b, newName: "C"),
        ]

        // Staging B carries the staged child with it. Once A is published at B,
        // the child's final move fails because B is now a regular file.
        XCTAssertThrowsError(try BatchRenamer.commit(results)) { error in
            let source = (error as NSError).userInfo["NSSourceFilePathErrorKey"] as? String
            XCTAssertTrue(source?.hasPrefix(b.path + "/.explorer-rename-") == true)
        }
        XCTAssertEqual(t.read("A"), "original A")
        XCTAssertEqual(t.read("B/child"), "original child")
        let fm = FileManager.default
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: t.url.path)), ["A", "B"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: b.path), ["child"])
    }
}
