import AppKit
import ExplorerKit
import XCTest
@testable import Explorer

final class RenameFileOpsTests: XCTestCase {
    func testCaseOnlyRenameConflictKeepsBothFiles() throws {
        guard let volume = ProcessInfo.processInfo.environment["EXPLORER_TEST_CASE_SENSITIVE_VOLUME"] else {
            throw XCTSkip("Set EXPLORER_TEST_CASE_SENSITIVE_VOLUME to a writable directory on a case-sensitive volume")
        }
        let fm = FileManager.default
        let directory = URL(fileURLWithPath: volume, isDirectory: true)
            .appendingPathComponent("Explorer-rename-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let source = directory.appendingPathComponent("report.txt")
        let destination = directory.appendingPathComponent("REPORT.txt")
        try Data("original".utf8).write(to: source, options: .withoutOverwriting)
        try Data("occupant".utf8).write(to: destination, options: .withoutOverwriting)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let ops = FileOps(pasteboard: pasteboard)
        var errors = 0
        XCTAssertNil(ops.rename(source, to: "REPORT.txt", window: nil) { _, _, _ in errors += 1 })
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: directory.path)), ["report.txt", "REPORT.txt"])
        XCTAssertEqual(try? String(contentsOf: source, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "occupant")
        XCTAssertNil(ops.history.undoTitle)
    }

    func testCaseOnlyRenameOfSingleFileCanBeUndone() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("Explorer-rename-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let source = directory.appendingPathComponent("report.txt")
        try Data("original".utf8).write(to: source)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let ops = FileOps(pasteboard: pasteboard)
        let renamed = try XCTUnwrap(ops.rename(source, to: "REPORT.txt", window: nil) { _, message, _ in XCTFail(message) })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), ["REPORT.txt"])
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "original")
        try ops.history.undo()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), ["report.txt"])
    }
}
