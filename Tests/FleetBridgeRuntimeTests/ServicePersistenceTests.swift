import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

final class ServicePersistenceTests:XCTestCase {
    func temporaryDirectory()throws->URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("fleetbridge-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);return url
    }
    func testPrivateStateRoundTripsWithoutChangingViewIdentity()throws {
        let root=try temporaryDirectory();defer {try? FileManager.default.removeItem(at:root)}
        let store=FileServiceStateStore(directory:root)
        XCTAssertNil(try store.load())
        var state=FleetBridgeState();state.configuration.publishing.enabled=true
        try store.save(state)
        XCTAssertEqual(try store.load(),state)
        let file=root.appendingPathComponent("state.json")
        let permissions=try XCTUnwrap(FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o777,0o600)
    }
    func testOversizedWriteLeavesPreviousStateIntact()throws {
        let root=try temporaryDirectory();defer {try? FileManager.default.removeItem(at:root)}
        let store=FileServiceStateStore(directory:root);let original=FleetBridgeState();try store.save(original)
        let before=try Data(contentsOf:root.appendingPathComponent("state.json"))
        var changed=original;changed.configuration.publishing.enabled=true
        XCTAssertThrowsError(try FileServiceStateStore(directory:root,maximumBytes:32).save(changed))
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("state.json")),before)
    }
    func testStateSymlinkCannotReadOrReplaceAnotherFile()throws {
        let root=try temporaryDirectory();defer {try? FileManager.default.removeItem(at:root)}
        let target=root.appendingPathComponent("other-private-file")
        let original=Data("private fixture".utf8);try original.write(to:target)
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("state.json"),withDestinationURL:target)
        let store=FileServiceStateStore(directory:root)
        XCTAssertThrowsError(try store.load());XCTAssertThrowsError(try store.save(FleetBridgeState()))
        XCTAssertEqual(try Data(contentsOf:target),original)
    }
    func testUnsupportedStateVersionIsNotOverwritten()throws {
        let root=try temporaryDirectory();defer {try? FileManager.default.removeItem(at:root)}
        var state=FleetBridgeState();state.version=99
        let path=root.appendingPathComponent("state.json");let data=try JSONEncoder().encode(state)
        XCTAssertTrue(FileManager.default.createFile(atPath:path.path,contents:data,attributes:[.posixPermissions:0o600]))
        let store=FileServiceStateStore(directory:root)
        XCTAssertThrowsError(try store.load());XCTAssertEqual(try Data(contentsOf:path),data)
    }
}
