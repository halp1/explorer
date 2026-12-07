import Combine
import ExplorerKit
import XCTest
@testable import Explorer

final class SearchResultOrderTests: XCTestCase {
    @MainActor
    func testSearchPublishesProgressWithoutRegressingAfterFinalResults() async throws {
        let prefs = Preferences(defaults: try XCTUnwrap(UserDefaults(suiteName: "ExplorerSearchOrder-\(UUID())")))
        let scope = URL(fileURLWithPath: "/synthetic-search", isDirectory: true)
        let first = scope.appendingPathComponent("first.txt", isDirectory: false)
        let second = scope.appendingPathComponent("second.txt", isDirectory: false)
        let third = scope.appendingPathComponent("third.txt", isDirectory: false)
        var emit: BrowserState.SearchUpdate?
        var complete: [@MainActor () -> Void] = []
        let state = BrowserState(
            location: .search(SearchSpec(text: "txt", scope: scope, useSpotlight: false)),
            prefs: prefs,
            searchPipeline: .init(start: { _, _, update in emit = update }, loadItems: { urls, _, loaded in
                let items = urls.map { FileItem(url: $0, name: $0.lastPathComponent, isDirectory: false) }
                complete.append { DispatchQueue.main.async { loaded(items) } }
            })
        )
        var published: [([String], Bool)] = []
        let observer = state.$items.dropFirst().sink { items in
            published.append((items.map(\.name).sorted(), state.searchGathering))
        }
        defer { observer.cancel() }

        state.reload()
        let update = try XCTUnwrap(emit)
        update([first], true)
        update([first, second], true)
        update([first, second, third], false)
        XCTAssertEqual(complete.count, 3)
        XCTAssertTrue(state.searchGathering, "The final batch has not finished loading")
        guard complete.count == 3 else { return }

        complete[0]()
        await drainMainQueue()
        XCTAssertEqual(state.items.map(\.name), ["first.txt"])
        XCTAssertTrue(state.searchGathering)

        complete[2]()
        await drainMainQueue()
        XCTAssertFalse(state.searchGathering)

        complete[1]()
        await drainMainQueue()
        XCTAssertEqual(published.map(\.0), [["first.txt"], ["first.txt", "second.txt", "third.txt"]])
        XCTAssertEqual(published.map(\.1), [true, false])
        XCTAssertEqual(state.items.map(\.name).sorted(), ["first.txt", "second.txt", "third.txt"])
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
