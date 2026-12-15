import SwiftUI
import XCTest
@testable import Squirrel
import SquirrelCore

private actor RecordingPublisher: PowerSourcePublishing {
    nonisolated let isSupported: Bool
    private(set) var snapshots: [PowerSourceSnapshot] = []
    private(set) var publishedSnapshot: PowerSourceSnapshot?
    var isPublishing: Bool { publishedSnapshot != nil }

    init(supported: Bool) { isSupported = supported }

    nonisolated func systemUPS(named name: String) -> SystemPowerSources.Entry? { nil }

    func publish(_ snapshot: PowerSourceSnapshot) throws -> Bool {
        guard isSupported else { throw PowerSourcePublisher.PublishError.symbolsUnavailable }
        snapshots.append(snapshot)
        publishedSnapshot = snapshot
        return true
    }

    func withdraw() { publishedSnapshot = nil }
}

@MainActor
private struct MonitorFixture {
    let suite = "SquirrelTests.Reliability.\(UUID())"
    let settings: SettingsStore
    let publisher: RecordingPublisher
    let monitor: UPSMonitor

    init(supported: Bool = true) throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings = SettingsStore(defaults: defaults, credentialStore: TestCredentials())
        settings.preferences.showNotifications = false
        settings.preferences.preventSleepDuringOutage = false
        publisher = RecordingPublisher(supported: supported)
        monitor = UPSMonitor(settings: settings, publisher: publisher, sleepAssertion: SleepAssertionService(),
                             notifications: NotificationService(settings: settings), history: PowerHistory(inMemory: true))
    }

    func assistant() -> ConnectionAssistantModel {
        ConnectionAssistantModel(settings: settings, monitor: monitor, discovery: NUTDiscoveryService())
    }

    func cleanUp() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private struct TestCredentials: CredentialStoring {
        func password(forAccount account: String) -> String? { nil }
        func setPassword(_ password: String?, forAccount account: String) {}
    }
}

final class ReliabilityTests: XCTestCase {
    @MainActor
    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the loopback monitor")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    func testConfirmedOutageSurvivesRefreshAndPauseClearsLiveData() async throws {
        let server = try DroppingNUTServer(firstConnection: .onBattery)
        let port = try await server.start()
        defer { server.stop() }
        let fixture = try MonitorFixture()
        defer { fixture.cleanUp() }
        let device = UPSDevice(displayName: "Test-\(UUID())", host: "127.0.0.1", port: port, upsName: "rack", pollInterval: 0.05)
        fixture.settings.upsert(device)
        fixture.settings.preferences.onBatteryDebounce = 0.15
        let monitor = fixture.monitor
        monitor.start()
        try await waitUntil { await fixture.publisher.publishedSnapshot?.state == .batteryPower }
        let initial = await fixture.publisher.snapshots
        XCTAssertEqual(initial.first?.state, .acPower)

        monitor.restart()
        try await waitUntil { await fixture.publisher.snapshots.count >= initial.count + 2 }
        let refreshed = await fixture.publisher.snapshots
        XCTAssertTrue(refreshed.dropFirst(initial.count).allSatisfy { $0.state == .batteryPower })
        XCTAssertNotNil(monitor.state(for: device).reading)
        await monitor.pause()
        let publishing = await fixture.publisher.isPublishing
        XCTAssertFalse(publishing)
        XCTAssertNil(monitor.state(for: device).reading)
        XCTAssertNil(monitor.lastReading(for: device))
        XCTAssertEqual(MenuBarPresentation.powerStatus(for: monitor.state(for: device), isPaused: monitor.isPaused).title, "Paused")

        fixture.settings.preferences.onBatteryDebounce = 60
        monitor.resume()
        try await waitUntil { await fixture.publisher.publishedSnapshot != nil }
        let resumed = await fixture.publisher.publishedSnapshot
        XCTAssertEqual(resumed?.state, .acPower, "A new monitoring session starts a fresh debounce")
        await monitor.pause()
    }

    @MainActor
    func testSetupStartsPollingWhenSharingIsOffOrUnsupported() async throws {
        let server = try DroppingNUTServer(firstConnection: .normal)
        let port = try await server.start()
        defer { server.stop() }
        for supported in [true, false] {
            let fixture = try MonitorFixture(supported: supported)
            defer { fixture.cleanUp() }
            fixture.settings.preferences.publishPowerSource = !supported
            fixture.monitor.start()
            let assistant = fixture.assistant()
            await assistant.use(.init(host: "127.0.0.1", port: port, hostName: "fixture"))
            await assistant.connect()
            guard case .connectedOnly = assistant.outcome else { return XCTFail("Expected monitoring only") }
            let device = try XCTUnwrap(assistant.connectedDevice)
            try await waitUntil { fixture.monitor.state(for: device).reading?.batteryCharge == 42 }
            let published = await fixture.publisher.isPublishing
            XCTAssertFalse(published)
            await fixture.monitor.pause()
        }
    }

    @MainActor
    func testSecondarySetupSkipsPublicationAndKeepsPrimary() async throws {
        let primary = try DroppingNUTServer(firstConnection: .normal)
        let primaryPort = try await primary.start()
        defer { primary.stop() }
        let secondary = try DroppingNUTServer(firstConnection: .normal)
        let port = try await secondary.start()
        defer { secondary.stop() }
        let fixture = try MonitorFixture()
        defer { fixture.cleanUp() }
        let device = UPSDevice(displayName: "Primary", host: "127.0.0.1", port: primaryPort, upsName: "rack")
        fixture.settings.upsert(device)
        fixture.monitor.start()
        try await waitUntil { await fixture.publisher.isPublishing }
        let assistant = fixture.assistant()
        await assistant.use(.init(host: "127.0.0.1", port: port, hostName: "fixture"))
        await assistant.connect()
        XCTAssertEqual(assistant.outcome, .monitoringOnly)
        XCTAssertEqual(fixture.settings.systemDevice, device)
        let added = try XCTUnwrap(assistant.connectedDevice)
        try await waitUntil { fixture.monitor.state(for: added).reading != nil }
        let published = await fixture.publisher.publishedSnapshot
        XCTAssertEqual(published?.name, device.displayName)
        await fixture.monitor.pause()
    }

    @MainActor
    func testFindScreenSelectsNewResultsWithoutUnrelatedUIChanges() async throws {
        let fixture = try MonitorFixture()
        defer { fixture.cleanUp() }
        let assistant = fixture.assistant()
        assistant.step = .find
        let (events, continuation) = AsyncStream<NUTDiscoveryEvent>.makeStream()
        assistant.discovery.consume(events)
        defer { continuation.finish(); assistant.discovery.stop() }
        let host = NSHostingView(rootView: ConnectionAssistantView(assistant: assistant, onFinish: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let server = DiscoveredNUTServer(host: "fixture.invalid", port: 3493)
        continuation.yield(.found(server))
        try await waitUntil { assistant.selectedServerID == server.id }
        // Changing the only result should also invalidate the old selection.
        assistant.discovery.stop()
        let replacement = DiscoveredNUTServer(host: "replacement.invalid", port: 3493)
        assistant.discovery.consume(AsyncStream { stream in
            stream.yield(.found(replacement))
            stream.finish()
        })
        try await waitUntil { assistant.selectedServerID == replacement.id }
    }

    @MainActor
    func testAssistantClearsCredentialsAcrossServerAndPortChanges() async throws {
        let fixture = try MonitorFixture()
        defer { fixture.cleanUp() }
        let assistant = fixture.assistant()
        await assistant.use(.init(host: "one.invalid", port: 3493, requiresAuthentication: true))
        assistant.username = "user"
        assistant.password = "fixture"
        assistant.back()
        await assistant.use(.init(host: "two.invalid", port: 3493, requiresAuthentication: true))
        XCTAssertTrue(assistant.username.isEmpty)
        XCTAssertTrue(assistant.password.isEmpty)
        assistant.username = "user"
        assistant.password = "fixture"
        assistant.port = "3494"
        XCTAssertTrue(assistant.username.isEmpty)
        XCTAssertTrue(assistant.password.isEmpty)
    }

    func testResponseLimitsDiscardSocketAndAllowReconnect() async throws {
        for mode in [DroppingNUTServer.FirstConnection.oversized, .trickle] {
            let server = try DroppingNUTServer(firstConnection: mode)
            let port = try await server.start()
            defer { server.stop() }
            let client = NUTClient(configuration: .init(host: "127.0.0.1", port: port, timeout: 0.45))
            try await client.connect()
            do {
                _ = try await client.reading(ups: "rack")
                XCTFail("Expected a bounded failure for \(mode)")
            } catch {
                XCTAssertEqual(error as? NUTError, mode == .oversized ? .responseTooLarge : .timedOut)
            }
            let connected = await client.isConnected
            XCTAssertFalse(connected)
            try await client.connect()
            let recovered = try await client.reading(ups: "rack")
            XCTAssertEqual(recovered.batteryCharge, 42)
            await client.abort()
        }
    }
}
