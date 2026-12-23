import XCTest
@testable import TailVNC

@MainActor
final class ComputerStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "ComputerStoreTests"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    func testMigratesTheLastConnectionFromEarlierVersions() {
        defaults.set("mini.tailnet.ts.net", forKey: "lastHost")
        defaults.set("5901", forKey: "lastPort")
        defaults.set("macAccount", forKey: "authenticationMode")
        defaults.set("demo", forKey: "lastMacUsername")

        let store = ComputerStore(defaults: defaults)

        XCTAssertEqual(store.computers.count, 1)
        XCTAssertEqual(store.computers.first?.endpoint, "mini.tailnet.ts.net:5901")
        XCTAssertEqual(store.computers.first?.username, "demo")
        XCTAssertEqual(ComputerStore(defaults: defaults).computers, store.computers)
    }

    func testSavesEditsAndDeletes() {
        let store = ComputerStore(defaults: defaults)
        XCTAssertTrue(store.computers.isEmpty)

        var computer = SavedComputer(host: "example.test")
        store.save(computer)
        computer.name = "Studio"
        store.save(computer)
        XCTAssertEqual(ComputerStore(defaults: defaults).computers.map(\.displayName), ["Studio"])

        store.delete(computer)
        XCTAssertTrue(ComputerStore(defaults: defaults).computers.isEmpty)
    }
}
