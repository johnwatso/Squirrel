import Foundation
import Network
import SquirrelCore
import os

/// Drives `NUTDiscovery` for the UI: one scan at a time, results in a stable
/// order, and a plain reason when a scan finds nothing.
@MainActor
final class NUTDiscoveryService: ObservableObject {
    enum State: Equatable {
        case idle
        case waitingForNetwork
        /// `fraction` is 0...1, so the UI can show real progress rather than
        /// an indeterminate spinner that never ends.
        case scanning(fraction: Double)
        case finished
        /// Discovery could not run at all — no usable network, or macOS
        /// refusing local network access.
        case unavailable(String)

        var isScanning: Bool {
            switch self {
            case .waitingForNetwork, .scanning: return true
            default: return false
            }
        }
    }

    @Published private(set) var servers: [DiscoveredNUTServer] = []
    @Published private(set) var state: State = .idle
    /// Set when macOS has denied Squirrel local network access, which makes
    /// every probe fail silently and looks exactly like an empty network.
    @Published private(set) var localNetworkDenied = false

    private let log = Logger(subsystem: "io.github.johnwatso.Squirrel", category: "Discovery")
    private var scanTask: Task<Void, Never>?
    private var authorizationBrowser: NWBrowser?
    private var scanID = UUID()
    private let browserQueue = DispatchQueue(label: "io.github.johnwatso.Squirrel.discovery-authorization")

    var hasResults: Bool { !servers.isEmpty }

    func start(port: UInt16 = NUTProtocol.defaultPort) {
        guard !state.isScanning else { return }
        servers = []
        localNetworkDenied = false

        guard !NUTDiscovery.localSubnets().isEmpty else {
            state = .unavailable("This Mac isn't on a network Squirrel can search.")
            return
        }

        // A first-run privacy prompt can leave connections waiting. Starting the
        // sweep before it is answered loses those probes permanently.
        state = .waitingForNetwork
        let id = UUID()
        scanID = id
        checkLocalNetworkAuthorization(id: id, port: port)
    }

    /// Consume an authorized scan independently of the browser lifecycle.
    func consume(_ events: AsyncStream<NUTDiscoveryEvent>) {
        guard scanTask == nil else { return }
        let id = scanID
        state = .scanning(fraction: 0)
        scanTask = Task { [weak self] in
            for await event in events {
                guard let self, self.scanID == id, !Task.isCancelled else { return }
                switch event {
                case .found(let server):
                    self.insert(server)
                case .progress(let completed, let total):
                    guard total > 0 else { continue }
                    self.state = .scanning(fraction: Double(completed) / Double(total))
                }
            }
            guard let self, self.scanID == id, !Task.isCancelled else { return }
            self.state = .finished
            self.scanTask = nil
            self.log.notice("Discovery finished with \(self.servers.count, privacy: .public) server(s)")
        }
    }

    /// Starts a scan unless one already finished, so stepping back and forth
    /// through the assistant keeps its results. Scan Again still rescans.
    func startIfNeeded(port: UInt16 = NUTProtocol.defaultPort) {
        if case .finished = state, scanTask == nil { return }
        start(port: port)
    }

    func restart(port: UInt16 = NUTProtocol.defaultPort) {
        stop()
        start(port: port)
    }

    func stop() {
        scanID = UUID()
        scanTask?.cancel()
        scanTask = nil
        authorizationBrowser?.cancel()
        authorizationBrowser = nil
        localNetworkDenied = false
        servers = []
        state = .idle
    }

    /// Keeps the list sorted by address so rows do not jump around as replies
    /// arrive out of order.
    private func insert(_ server: DiscoveredNUTServer) {
        guard !servers.contains(where: { $0.id == server.id }) else { return }
        servers.append(server)
        servers.sort { $0.host.compare($1.host, options: .numeric) == .orderedAscending }
    }

    /// Keep the browser alive while macOS waits for the privacy decision. It
    /// becomes ready automatically if access is subsequently granted.
    private func checkLocalNetworkAuthorization(id: UUID, port: UInt16) {
        let browser = NWBrowser(for: .bonjour(type: "_nut._tcp", domain: nil), using: .tcp)
        authorizationBrowser = browser
        browser.stateUpdateHandler = { [weak self] browserState in
            Task { @MainActor [weak self] in
                guard let self, self.scanID == id else { return }
                switch browserState {
                case .ready:
                    self.localNetworkDenied = false
                    if case .waitingForNetwork = self.state {
                        self.consume(NUTDiscovery.scan(port: port))
                    }
                case .waiting(let error):
                    if case .dns(let code) = error, code == -65_570 {
                        self.localNetworkDenied = true
                        self.scanTask?.cancel()
                        self.scanTask = nil
                        self.servers = []
                        self.state = .waitingForNetwork
                    }
                case .failed:
                    self.scanTask?.cancel()
                    self.scanTask = nil
                    self.state = .unavailable("Squirrel couldn't start a network search.")
                    self.authorizationBrowser?.cancel()
                    self.authorizationBrowser = nil
                default:
                    break
                }
            }
        }
        browser.start(queue: browserQueue)
    }
}
