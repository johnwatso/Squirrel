import Foundation
import SquirrelCore
import os

/// Polls each configured UPS and keeps macOS's picture of the UPS up to date.
@MainActor
final class UPSMonitor: ObservableObject {
    @Published private(set) var states: [UUID: UPSConnectionState] = [:]
    @Published private(set) var lastUpdated: [UUID: Date] = [:]
    /// The most recent good reading, kept after the connection drops so the
    /// window can show the last known values as last known, not as nothing.
    @Published private(set) var lastReadings: [UUID: UPSReading] = [:]
    /// When macOS was last seen running the Mac from this UPS during an
    /// outage. The only real proof the integration works end to end, so it is
    /// recorded rather than inferred from the power source being present.
    @Published private(set) var protectionVerifiedAt: [UUID: Date] = [:]
    /// Instant commands the server advertises for each UPS, from `LIST CMD`.
    /// Actions are only offered when the UPS actually supports them.
    @Published private(set) var availableCommands: [UUID: [String]] = [:]
    @Published private(set) var isPaused = false
    /// Set when macOS no longer exposes the power source API, so the UI can say
    /// so plainly rather than silently degrading.
    @Published private(set) var systemIntegrationUnavailable = false
    @Published private(set) var busyDeviceIDs: Set<UUID> = []

    private let settings: SettingsStore
    let publisher: any PowerSourcePublishing
    private let sleepAssertion: SleepAssertionService
    private let notifications: NotificationService
    private let history: PowerHistory
    private let log = Logger(subsystem: "io.github.johnwatso.Squirrel", category: "Monitor")

    private var restartGeneration = 0
    /// Edits can point the same saved device ID at a different physical UPS.
    private struct Owner: Equatable {
        let id: UUID
        let endpoint: String
    }
    private var publicationOwner: Owner?
    private var configuredOwner: Owner? {
        guard settings.preferences.publishPowerSource, let device = settings.systemDevice else { return nil }
        return Owner(id: device.id, endpoint: device.keychainAccount)
    }
    private var pollTasks: [UUID: Task<Void, Never>] = [:]
    private var watchdog: Task<Void, Never>?
    private var clients: [UUID: NUTClient] = [:]
    /// A transport refresh must not restart an outage or undo a critical report.
    private enum Outage {
        case pending(ContinuousClock.Instant)
        case confirmed
    }
    private var outage: Outage?

    /// The last condition announced for each UPS, so notifications and events
    /// fire on a change and never on a poll.
    private var lastCondition: [UUID: NotificationService.Condition] = [:]
    /// The last power condition seen while connected. Kept through a lost
    /// connection, so an outage that started while Squirrel could not see the
    /// UPS is still recorded when it comes back, and one that did not is not.
    private var lastPowerCondition: [UUID: NotificationService.Condition] = [:]
    private var connectionLost: Set<UUID> = []
    /// When polling started failing, so one dropped packet is not an event.
    private var failingSince: [UUID: Date] = [:]
    /// Failures that recovered inside the grace period, so a connection
    /// that keeps dropping is noticed even though no single drop counts.
    private var briefDrops: [UUID: [Date]] = [:]
    private var unstableRecordedAt: [UUID: Date] = [:]
    static let unstableWindow: TimeInterval = 10 * 60
    static let unstableDropCount = 3

    private static let verifiedKey = "protectionVerifiedAt"

    init(
        settings: SettingsStore,
        publisher: any PowerSourcePublishing,
        sleepAssertion: SleepAssertionService,
        notifications: NotificationService,
        history: PowerHistory
    ) {
        self.settings = settings
        self.publisher = publisher
        self.sleepAssertion = sleepAssertion
        self.notifications = notifications
        self.history = history
        self.systemIntegrationUnavailable = !publisher.isSupported
        let stored = UserDefaults.standard.dictionary(forKey: Self.verifiedKey) as? [String: Double] ?? [:]
        self.protectionVerifiedAt = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
            UUID(uuidString: key).map { ($0, Date(timeIntervalSince1970: value)) }
        })
    }

    func start() {
        guard !isPaused else { return }
        publicationOwner = configuredOwner
        for device in settings.devices where pollTasks[device.id] == nil {
            startPolling(device)
        }
        startWatchdog()
    }

    func restart() {
        let ownerChanged = publicationOwner != configuredOwner
        if ownerChanged { outage = nil }
        stopAll()
        let generation = restartGeneration
        Task {
            guard generation == restartGeneration else { return }
            if ownerChanged {
                sleepAssertion.endHoldingAwake()
                await publisher.withdraw()
            }
            guard generation == restartGeneration, !isPaused else { return }
            start()
        }
    }

    /// Pausing withdraws the power source too: a paused monitor must not keep
    /// asserting a healthy UPS that nobody is watching.
    func pause() async {
        let wasPaused = isPaused
        isPaused = true
        stopAll()
        states.removeAll()
        availableCommands.removeAll()
        outage = nil
        publicationOwner = nil
        sleepAssertion.endHoldingAwake()
        await publisher.withdraw()
        await history.finishWriting(recording: wasPaused ? nil : .monitoringPaused, for: settings.devices.map(\.id))
    }

    func resume() {
        if isPaused {
            for device in settings.devices { history.record(.monitoringResumed, for: device.id) }
        }
        isPaused = false
        start()
    }

    func state(for device: UPSDevice) -> UPSConnectionState {
        states[device.id] ?? .idle
    }

    /// The live reading if there is one, otherwise the last one Squirrel had.
    func lastReading(for device: UPSDevice) -> UPSReading? {
        isPaused ? nil : (state(for: device).reading ?? lastReadings[device.id])
    }

    /// Clears live monitoring state and writes the last pending history sample.
    func forget(_ device: UPSDevice) {
        lastReadings[device.id] = nil
        lastUpdated[device.id] = nil
        states[device.id] = nil
        protectionVerifiedAt[device.id] = nil
        lastPowerCondition[device.id] = nil
        availableCommands[device.id] = nil
        briefDrops[device.id] = nil
        unstableRecordedAt[device.id] = nil
        connectionLost.remove(device.id)
        saveVerification()
        history.flushPendingSample(for: device.id)
    }

    func commands(for device: UPSDevice) -> [String] {
        availableCommands[device.id] ?? []
    }

    func isBusy(_ device: UPSDevice) -> Bool {
        busyDeviceIDs.contains(device.id)
    }

    /// Runs a NUT instant command, such as `test.battery.start.quick`. A
    /// refusal is thrown to the caller rather than recorded as the UPS's
    /// state: the server turning down a command says nothing about whether
    /// the UPS itself is reachable, and polling carries on regardless.
    func runInstantCommand(_ name: String, on device: UPSDevice) async throws {
        guard let client = clients[device.id] else { throw NUTError.notConnected }
        busyDeviceIDs.insert(device.id)
        defer { busyDeviceIDs.remove(device.id) }
        do {
            try await client.instantCommand(name, ups: device.upsName)
            log.notice("Ran \(name, privacy: .public) on \(device.displayName, privacy: .public)")
        } catch {
            log.error("\(name, privacy: .public) on \(device.displayName, privacy: .public) was refused: \(Self.describe(error), privacy: .public)")
            throw error
        }
    }

    private func stopAll() {
        restartGeneration &+= 1
        // A restart is not a power event: forget the last condition so
        // reconnecting does not announce a change that never happened.
        lastCondition.removeAll()
        failingSince.removeAll()
        pollTasks.values.forEach { $0.cancel() }
        pollTasks.removeAll()
        watchdog?.cancel()
        watchdog = nil
        for client in clients.values { Task { await client.abort() } }
        clients.removeAll()
        busyDeviceIDs.removeAll()
    }

    private func startPolling(_ device: UPSDevice) {
        let interval = device.pollInterval
        states[device.id] = .connecting

        pollTasks[device.id] = Task { [weak self] in
            // A locked Keychain is a retryable error, not an anonymous login.
            let client: NUTClient
            while true {
                guard let self, !Task.isCancelled else { return }
                do {
                    let password = try self.settings.password(for: device)
                    client = NUTClient(configuration: device.clientConfiguration(password: password))
                    self.clients[device.id] = client
                    break
                } catch {
                    await self.handle(error: error, for: device)
                    try? await Task.sleep(for: .seconds(interval))
                }
            }
            defer { Task { await client.abort() } }
            var haveCommands = false
            while !Task.isCancelled {
                do {
                    try await client.connect()
                    let reading = try await client.reading(ups: device.upsName)
                    guard !Task.isCancelled else { break }
                    await self?.handle(reading: reading, for: device)
                    if !haveCommands {
                        let commands = (try? await client.listCommands(ups: device.upsName)) ?? []
                        guard !Task.isCancelled else { break }
                        self?.store(commands: commands, for: device)
                        haveCommands = true
                    }
                } catch {
                    // connect() reuses an existing transport. Discard the failed
                    // one so the next poll opens a fresh, authenticated socket.
                    await client.abort()
                    haveCommands = false
                    guard !Task.isCancelled else { break }
                    await self?.handle(error: error, for: device)
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func store(commands: [String], for device: UPSDevice) {
        availableCommands[device.id] = commands
    }

    private func handle(reading: UPSReading, for device: UPSDevice) async {
        let wasOnline = states[device.id]?.reading != nil
        if let since = failingSince[device.id] {
            // UPSTelemetry.duration rounds to minutes, which would call most
            // drops "0 min".
            let seconds = max(1, Int(Date().timeIntervalSince(since)))
            let outage = seconds < 60 ? "\(seconds) s" : UPSTelemetry.duration(seconds: seconds)
            log.notice("\(device.displayName, privacy: .public): reconnected after \(outage, privacy: .public)")
            if lastCondition[device.id]?.isConnectionProblem != true {
                noteBriefDrop(for: device)
            }
        } else if !wasOnline {
            log.notice("\(device.displayName, privacy: .public): connected to \(device.host, privacy: .public)")
        }
        states[device.id] = .online(reading)
        lastUpdated[device.id] = reading.observedAt
        lastReadings[device.id] = reading
        failingSince[device.id] = nil
        history.record(reading, for: device.id)
        // An unknown status must never announce that mains power returned.
        if reading.status.hasKnownPowerState || reading.status.isCritical {
            transition(to: Self.condition(for: reading), for: device, reading: reading)
        }
        await updateSystem(with: reading, for: device)
    }

    // MARK: - Events

    private func noteBriefDrop(for device: UPSDevice) {
        let now = Date()
        var drops = (briefDrops[device.id] ?? []).filter { now.timeIntervalSince($0) < Self.unstableWindow }
        drops.append(now)
        briefDrops[device.id] = drops
        let recentlyRecorded = unstableRecordedAt[device.id].map { now.timeIntervalSince($0) < Self.unstableWindow } ?? false
        guard drops.count >= Self.unstableDropCount, !recentlyRecorded else { return }
        unstableRecordedAt[device.id] = now
        briefDrops[device.id] = nil
        let minutes = Int((now.timeIntervalSince(drops[0]) / 60).rounded(.up))
        let detail = "Dropped \(drops.count) times in \(max(1, minutes)) min, recovering each time"
        log.error("\(device.displayName, privacy: .public): connection unstable. \(detail, privacy: .public)")
        history.record(.connectionUnstable, for: device.id, detail: detail)
    }

    /// The single place a change of condition is noticed. Both the event log
    /// and notifications hang off it, so they can never disagree.
    private func transition(to condition: NotificationService.Condition, for device: UPSDevice, reading: UPSReading?) {
        let previous = lastCondition[device.id]
        lastCondition[device.id] = condition
        recordEvents(for: condition, device: device, reading: reading)
        // Nothing to announce on the very first reading: the user has just
        // opened the app, and the window already says what is going on.
        guard let previous, previous != condition else { return }
        notifications.notify(from: previous, to: condition, for: device, reading: reading)
    }

    /// Connection and power are logged as two separate stories: losing sight
    /// of the UPS is not a power cut, and regaining it is not mains returning.
    private func recordEvents(for condition: NotificationService.Condition, device: UPSDevice, reading: UPSReading?) {
        let id = device.id
        if condition.isConnectionProblem {
            // Only a loss if there was a connection to lose.
            guard lastPowerCondition[id] != nil, !connectionLost.contains(id) else { return }
            connectionLost.insert(id)
            let detail = condition == .upsUnavailable
                ? "The NUT server lost contact with the UPS"
                : "The NUT server could not be reached"
            history.record(.communicationLost, for: id, detail: detail)
            return
        }

        let detail = reading.flatMap(Self.eventDetail)
        if connectionLost.remove(id) != nil {
            history.record(.communicationRestored, for: id)
        }
        let before = lastPowerCondition[id]
        lastPowerCondition[id] = condition
        guard let before, before != condition else { return }

        switch (before, condition) {
        case (.normal, .onBattery):
            history.record(.powerLost, for: id, detail: detail)
        case (.normal, .lowBattery):
            history.record(.powerLost, for: id, detail: detail)
            history.record(.lowBattery, for: id, detail: detail)
        case (.onBattery, .lowBattery):
            history.record(.lowBattery, for: id, detail: detail)
        case (.onBattery, .normal), (.lowBattery, .normal):
            history.record(.powerRestored, for: id, detail: detail)
        default:
            break
        }
    }

    private static func eventDetail(_ reading: UPSReading) -> String? {
        var parts: [String] = []
        if let charge = reading.batteryCharge { parts.append("\(charge)%") }
        if let runtime = reading.batteryRuntime, reading.status.isRunningOnBattery {
            parts.append("\(UPSTelemetry.duration(seconds: runtime)) left")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the user would want to be told about, as opposed to every flag the
    /// UPS reports.
    private static func condition(for reading: UPSReading) -> NotificationService.Condition {
        if reading.status.contains(.lowBattery) || reading.status.contains(.forcedShutdown) {
            return .lowBattery
        }
        return reading.status.isRunningOnBattery ? .onBattery : .normal
    }

    private func handle(error: Error, for device: UPSDevice) async {
        states[device.id] = .failed(Self.describe(error))
        let since = failingSince[device.id] ?? Date()
        failingSince[device.id] = since
        // One failed poll on a busy network is not worth a banner. Wait for
        // the problem to persist, unless there was never a connection at all.
        let grace = max(15, device.pollInterval * 2)
        if lastCondition[device.id] == nil || Date().timeIntervalSince(since) >= grace {
            transition(to: Self.connectionCondition(for: error), for: device, reading: nil)
        }
        log.error("\(device.displayName, privacy: .public): \(Self.describe(error), privacy: .public)")

        // Never leave macOS believing a stale reading. If this is the UPS the
        // Mac depends on, say "not present" rather than something reassuring.
        guard !Task.isCancelled, settings.systemDevice?.id == device.id, settings.preferences.publishPowerSource else { return }
        _ = try? await publisher.publish(.unavailable(name: device.displayName))
    }

    /// Only a new reading used to change what macOS had been told, so a poll
    /// loop that stalled left its last reading standing indefinitely: "on
    /// mains, 100%" through an outage the Mac never heard about. This expires
    /// it on a clock of its own, however polling is doing.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.expireStaleReading()
            }
        }
    }

    private func expireStaleReading() async {
        guard !Task.isCancelled, settings.preferences.publishPowerSource,
              let device = settings.systemDevice,
              let updated = lastUpdated[device.id],
              Self.readingHasExpired(updated, maxAge: max(settings.preferences.readingMaxAge, device.pollInterval * 3)),
              await publisher.isPublishing else { return }
        let wasPresent = await publisher.publishedSnapshot?.isPresent == true
        // A pause or a new reading can overtake the watchdog at either await.
        guard !Task.isCancelled, !isPaused, lastUpdated[device.id] == updated else { return }
        if wasPresent {
            log.error("\(device.displayName, privacy: .public): no reading for too long; telling macOS the UPS is unavailable")
        }
        _ = try? await publisher.publish(.unavailable(name: device.displayName))
    }

    /// A UPS that has never been read has nothing to expire.
    nonisolated static func readingHasExpired(_ updated: Date?, now: Date = Date(), maxAge: TimeInterval) -> Bool {
        guard let updated else { return false }
        return now.timeIntervalSince(updated) > maxAge
    }

    /// Applies the debounce and hands the result to macOS.
    private func updateSystem(with reading: UPSReading, for device: UPSDevice) async {
        guard !Task.isCancelled, settings.systemDevice?.id == device.id, settings.preferences.publishPowerSource else { return }

        var snapshot = PowerSourceSnapshot.from(
            reading: reading,
            displayName: device.displayName,
            maxAge: settings.preferences.readingMaxAge
        )

        if reading.status.isRunningOnBattery {
            if outage == nil { outage = .pending(.now) }
            if case .pending(let start) = outage,
               reading.status.isCritical || start.duration(to: .now) >= .seconds(settings.preferences.onBatteryDebounce) {
                outage = .confirmed
            }
            if case .pending = outage {
                snapshot.state = .acPower
            } else if settings.preferences.preventSleepDuringOutage {
                sleepAssertion.beginHoldingAwake(reason: "\(device.displayName) is running on battery")
            } else {
                sleepAssertion.endHoldingAwake()
            }
        } else if reading.status.hasKnownPowerState {
            outage = nil
            sleepAssertion.endHoldingAwake()
        }

        do {
            try await publisher.publish(snapshot)
            guard !Task.isCancelled else { return }
            systemIntegrationUnavailable = false
            if snapshot.state == .batteryPower {
                confirmProtection(for: device)
            }
        } catch PowerSourcePublisher.PublishError.symbolsUnavailable {
            systemIntegrationUnavailable = true
        } catch {
            log.error("Could not publish power source: \(String(describing: error), privacy: .public)")
        }
    }

    /// "The server is fine but has lost the UPS" and "the server is gone"
    /// need different fixes, so they are told apart.
    private static func connectionCondition(for error: Error) -> NotificationService.Condition {
        switch error as? NUTError {
        case .dataStale, .driverNotConnected, .unknownUPS: return .upsUnavailable
        default: return .serverUnavailable
        }
    }

    // MARK: - Verification

    /// Asks macOS, not Squirrel's own bookkeeping, whether the Mac is now
    /// running from this UPS. Only then has the integration been shown to
    /// work: macOS has accepted the outage and its shutdown rules are live.
    private func confirmProtection(for device: UPSDevice) {
        guard let entry = publisher.systemUPS(named: device.displayName),
              entry.state == PSValue.batteryPower else { return }
        // Once a minute is plenty; the date only needs to say which outage.
        if let last = protectionVerifiedAt[device.id], Date().timeIntervalSince(last) < 60 { return }
        protectionVerifiedAt[device.id] = Date()
        saveVerification()
    }

    private func saveVerification() {
        let stored = Dictionary(uniqueKeysWithValues: protectionVerifiedAt.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) })
        UserDefaults.standard.set(stored, forKey: Self.verifiedKey)
    }

    nonisolated static func describe(_ error: Error) -> String {
        guard let error = error as? NUTError else { return error.localizedDescription }
        return error.friendlyDescription
    }
}
