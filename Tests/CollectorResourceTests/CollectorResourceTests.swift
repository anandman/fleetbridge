import XCTest
import FleetBridgeCore
import CollectorResources

final class CollectorResourceTests: XCTestCase {
    func testBundledCollectorExecutesAgainstAnIsolatedHome() throws {
        let collector = try CollectorResources.sourceURL()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", collector.path, "--home", home.path,
            "--state-dir", directory.appendingPathComponent("state").path,
            "snapshot", "--json", "--host-name", "Fixture Host"]
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let snapshot = try Snapshot.decode(bytes)
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(snapshot.host.name, "Fixture Host")
        XCTAssertTrue(snapshot.sessions.isEmpty)
        XCTAssertTrue(try XCTUnwrap(snapshot.collector).isValid)
    }
}
