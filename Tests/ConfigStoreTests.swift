import XCTest

/// `ConfigStore.onUpstreamChange` decides when the relay drops open connections,
/// so it must fire on every route change and only then.
final class ConfigStoreTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var store: ConfigStore!
    private var changes = 0

    override func setUp() {
        super.setUp()
        // A throwaway defaults domain, so the tests never touch real settings.
        suiteName = "SwitchProxyTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        store = ConfigStore(defaults: defaults)
        changes = 0
        store.onUpstreamChange = { [weak self] in self?.changes += 1 }
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        defaults = nil
        super.tearDown()
    }

    private func makeConfig(_ name: String, port: Int) -> ProxyConfig {
        ProxyConfig(name: name, kind: .socks5, host: "10.0.0.1", port: port)
    }

    func testSwitchingBetweenDirectAndConfigsFires() {
        let a = makeConfig("A", port: 1080)
        let b = makeConfig("B", port: 1081)
        store.add(a)
        store.add(b)
        XCTAssertEqual(changes, 0, "adding configs doesn't change the active route")

        store.setActive(a.id)
        XCTAssertEqual(changes, 1, "direct → A")
        store.setActive(b.id)
        XCTAssertEqual(changes, 2, "A → B")
        store.setActive(nil)
        XCTAssertEqual(changes, 3, "B → direct")
    }

    func testReselectingTheSameRouteDoesNotFire() {
        let a = makeConfig("A", port: 1080)
        store.add(a)
        store.setActive(a.id)
        changes = 0

        store.setActive(a.id)
        XCTAssertEqual(changes, 0, "same config again")

        let twin = makeConfig("A copy", port: 1080)
        store.add(twin)
        store.setActive(twin.id)
        XCTAssertEqual(changes, 0, "different config, identical route")
    }

    func testBindingANetworkDoesNotFire() {
        let a = makeConfig("A", port: 1080)
        store.add(a)
        store.setActive(a.id)
        changes = 0

        store.bindNetwork("wifi:Home", to: a.id)
        XCTAssertEqual(changes, 0)
    }

    func testEditingTheActiveConfigRouteFires() {
        var a = makeConfig("A", port: 1080)
        store.add(a)
        store.setActive(a.id)
        changes = 0

        a.name = "Renamed"
        store.update(a)
        XCTAssertEqual(changes, 0, "renaming keeps the route")

        a.port = 2080
        store.update(a)
        XCTAssertEqual(changes, 1, "new port is a new route")

        a.password = "secret"
        store.update(a)
        XCTAssertEqual(changes, 2, "new credentials too")
    }

    func testEditingAnInactiveConfigDoesNotFire() {
        let a = makeConfig("A", port: 1080)
        var b = makeConfig("B", port: 1081)
        store.add(a)
        store.add(b)
        store.setActive(a.id)
        changes = 0

        b.port = 9999
        store.update(b)
        XCTAssertEqual(changes, 0)
    }

    func testRemovingTheActiveConfigFires() {
        let a = makeConfig("A", port: 1080)
        store.add(a)
        store.setActive(a.id)
        changes = 0

        store.remove(id: a.id)
        XCTAssertEqual(changes, 1, "falls back to direct")
        XCTAssertNil(store.activeUpstream)
    }
}
