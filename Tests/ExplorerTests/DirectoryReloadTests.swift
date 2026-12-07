import Combine
import ExplorerKit
import XCTest
@testable import Explorer

final class DirectoryReloadTests: XCTestCase {
    func testOlderDirectoryListingCannotOverwriteNewerListing() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("Explorer-watch-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let old = directory.appendingPathComponent("old.txt")
        try Data("old".utf8).write(to: old)

        let oldListReady = expectation(description: "old directory snapshot taken")
        let newListPublished = expectation(description: "new directory snapshot published")
        let staleListPublished = expectation(description: "stale directory snapshot published")
        staleListPublished.isInverted = true
        let releaseOldList = DispatchSemaphore(value: 0)
        defer { releaseOldList.signal() }

        let state = BrowserState(location: .directory(directory)) { url, hidden, preferPath in
            let snapshot = try FileItemLoader.list(url, includeHidden: hidden, preferPathNames: preferPath)
            if snapshot.map(\.name) == ["old.txt"] {
                oldListReady.fulfill()
                _ = releaseOldList.wait(timeout: .now() + 5)
            }
            return snapshot
        }
        let observation = state.$items.sink { items in
            switch items.map(\.name) {
            case ["new.txt"]: newListPublished.fulfill()
            case ["old.txt"]: staleListPublished.fulfill()
            default: break
            }
        }
        defer { observation.cancel() }

        state.softReload()
        wait(for: [oldListReady], timeout: 5)
        try fm.removeItem(at: old)
        try Data("new".utf8).write(to: directory.appendingPathComponent("new.txt"))
        state.softReload()
        wait(for: [newListPublished], timeout: 5)
        releaseOldList.signal()
        wait(for: [staleListPublished], timeout: 0.5)
        XCTAssertEqual(state.items.map(\.name), ["new.txt"])
    }
}
