import Darwin
import XCTest
@testable import ExplorerKit

final class CLILauncherTests: XCTestCase {
    func testPathsArePassedToOpenWithoutShellInterpretation() throws {
        let t = TempDir()
        let stub = t.file("bin/open", "#!/bin/bash\nprintf '%s\\n' \"$1\"\n")
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        t.dir("-folder")
        t.file("-file.txt")
        t.file("line\n/café #%\n")
        let other = t.dir("other")
        t.dir("other/local")
        t.dir("local")
        try fm.createSymbolicLink(atPath: t.url.appendingPathComponent("dangling").path, withDestinationPath: "missing")

        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/explorer")
        let resolved = try XCTUnwrap(realpath(t.url.path, nil))
        defer { free(resolved) }
        let cwd = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let cases: [(String, AppURLScheme.Request)] = [
            ("-folder", .open(cwd.appendingPathComponent("-folder", isDirectory: true))),
            ("-file.txt", .reveal(cwd.appendingPathComponent("-file.txt"))),
            ("line\n", .open(cwd.appendingPathComponent("line\n", isDirectory: true))),
            ("line\n/café #%\n", .reveal(cwd.appendingPathComponent("line\n/café #%\n"))),
            ("local", .open(cwd.appendingPathComponent("local", isDirectory: true))),
            ("dangling", .reveal(cwd.appendingPathComponent("dangling"))),
        ]
        for (argument, expected) in cases {
            let p = Process()
            p.executableURL = script
            p.arguments = [argument]
            p.currentDirectoryURL = cwd
            p.environment = ["PATH": stub.deletingLastPathComponent().path + ":/usr/bin:/bin", "CDPATH": other.path]
            let stdout = Pipe()
            p.standardOutput = stdout
            try p.run()
            p.waitUntilExit()
            let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .newlines)
            XCTAssertEqual(p.terminationStatus, 0, "Argument: \(argument.debugDescription)")
            XCTAssertEqual(URL(string: output).flatMap(AppURLScheme.parse), expected, "Argument: \(argument.debugDescription)")
        }
    }
}
