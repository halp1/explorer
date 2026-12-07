import XCTest
@testable import ExplorerKit

final class GeneratedNameTests: XCTestCase {
    func testKeepBothAndDuplicateFitMaximumLengthNames() throws {
        let t = TempDir()
        let longFile = String(repeating: "a", count: 251) + ".txt"
        let file = t.file(longFile, "original")

        let keepBoth = FileNaming.uniqueURL(in: t.url, name: longFile)
        try Data("keep both".utf8).write(to: keepBoth, options: .withoutOverwriting)
        XCTAssertEqual(keepBoth.pathExtension, "txt")
        XCTAssertTrue(keepBoth.lastPathComponent.hasSuffix(" 2.txt"))

        let duplicate = FileNaming.duplicateURL(for: file)
        try Data("duplicate".utf8).write(to: duplicate, options: .withoutOverwriting)
        XCTAssertTrue(duplicate.lastPathComponent.hasSuffix(" copy.txt"))
        XCTAssertEqual(t.read(longFile), "original")
    }

    func testKeepBothFitsMaximumLengthUnicodeFolderName() throws {
        let t = TempDir()
        let fm = FileManager.default
        let longFolder = String(repeating: "中", count: 255)
        let folder = t.url.appendingPathComponent(longFolder, isDirectory: true)
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        catch { throw XCTSkip("This volume cannot store the 255-character Unicode test component") }
        let otherFolder = FileNaming.uniqueURL(in: t.url, name: longFolder, isDirectory: true)
        try fm.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        XCTAssertTrue(otherFolder.lastPathComponent.hasSuffix(" 2"))
    }

    func testKeepBothCanIncrementAfterLargestNumericSuffix() throws {
        let t = TempDir()
        let largest = t.file("report \(Int.max).txt", "original")
        let candidate = FileNaming.uniqueURL(in: t.url, name: largest.lastPathComponent)
        try Data("new".utf8).write(to: candidate, options: .withoutOverwriting)
        XCTAssertEqual(candidate.lastPathComponent, "report 2.txt")
        XCTAssertEqual(try String(contentsOf: largest, encoding: .utf8), "original")
    }

    func testBatchRenameAcceptsUnicodeNameThatFitsOnDisk() throws {
        let t = TempDir()
        let source = t.file("short.txt", "payload")
        let stem = String(repeating: "中", count: 100)
        let target = t.url.appendingPathComponent(stem + ".txt")
        do {
            try Data().write(to: target, options: .withoutOverwriting)
            try FileManager.default.removeItem(at: target)
        } catch {
            throw XCTSkip("The fixture volume limits this filename to fewer bytes")
        }
        let results = BatchRenamer.preview([RenameInput(url: source)],
            steps: [.replaceText(find: "short", replace: stem, caseSensitive: true, target: .name)])
        XCTAssertNil(results.first?.error)
        _ = try BatchRenamer.commit(results)
        XCTAssertFalse(t.exists("short.txt"))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "payload")
    }

    func testNameCannotContainNUL() {
        XCTAssertNotNil(FileNaming.validate("name\0suffix"))
    }
}
