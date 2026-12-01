//
//  BluetoothManager.swift
//  Soundcore Utilities
//
//  CoreBluetooth front end for the Sleep A30. PacketLogger captures show the
//  official app writing Soundcore packets as ATT Write Commands (GATT) over
//  the earbuds' Bluetooth Classic link, so CoreBluetooth with transport
//  bridging is the right API.
//
//  The A30 shows up in CoreBluetooth as two peripherals: the LE identity
//  ("soundcore Sleep A30 LE", random address) and the Classic identity that
//  iOS bridges GATT over BR/EDR for. A capture of both apps side by side
//  showed identical packets on the same ATT handle, but only writes on the
//  Classic link are answered; the LE GATT server accepts them silently.
//  Transport bridging cannot join the two because the LE address is random.
//
//  No individual device identifier is hard-coded. The manager:
//    1. queries the A30 control service and gathers system-connected peripherals
//       whose name matches (non-"LE" names first), then the identity that answered
//       last time and LE advertisements,
//    2. connects to each in turn, discovers every service and characteristic,
//       subscribes to its candidate reply channel, and learns the service UUIDs
//       so the system-connected query can find the Classic identity,
//    3. ranks writable characteristics structurally (write-without-response in
//       a vendor service that also has a notify characteristic scores highest),
//    4. probes each candidate with a harmless "request state" packet; the
//       first peripheral/characteristic pair the earbuds answer wins and is
//       remembered for next time; a peripheral that never answers is dropped
//       and the next identity is tried,
//    5. tracks the earbuds' acknowledgement of every command so the UI can say
//       whether the device actually responded.
//

import AVFAudio
import CoreBluetooth
import Foundation
import Observation
import UIKit

struct DiscoveredPeripheral: Identifiable {
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
    var advertisedServices: [CBUUID]
    var manufacturerData: Data?
    var lastSeen: Date

    var id: UUID { peripheral.identifier }
}

struct LogEntry: Identifiable {
    enum Kind {
        case info, tx, rx, error
    }

    let id = UUID()
    let date = Date()
    let kind: Kind
    let message: String
}

enum ConnectionPhase: Equatable {
    case idle
    case bluetoothOff
    case unauthorized
    case searching
    case connecting
    case discovering
    case probing
    case ready
    case notFound
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .bluetoothOff: return "Bluetooth off"
        case .unauthorized: return "Bluetooth access denied"
        case .searching: return "Searching"
        case .connecting: return "Connecting"
        case .discovering: return "Discovering services"
        case .probing: return "Probing characteristics"
        case .ready: return "Ready"
        case .notFound: return "Not found"
        case .failed(let message): return "Failed: \(message)"
        }
    }
}

struct A30State: Equatable {
    var audioSource: SoundcorePacket.AudioSource?
    var noiseCancelling: Bool?
    var sleepTimer: SoundcorePacket.SleepTimerStatus?
    /// The sleep-settings flag (1 = local audio + ANC off, 0 = pause) as last reported.
    var sleepSettingsFlag: UInt8?
    /// Whether auto-switch is on. Not yet readable from the state dump, so this is
    /// only known after we set it ourselves.
    var autoSwitchEnabled: Bool?
    var firmwareLeft: String?
    var firmwareRight: String?
    var serialNumber: String?
    var batteryLevelLeft: UInt8?
    var batteryLevelRight: UInt8?
    var caseBatteryPercent: UInt8?
    var bothEarbudsConnected: Bool?
    var bluetoothAudioPlaying: Bool?
    var localAudioActive: Bool?
    /// When the last 15 03 status arrived, so the UI can count down from `remainingSeconds`.
    var sleepTimerReceivedAt: Date?
    var updatedAt: Date?

    var autoSwitch: SoundcorePacket.AutoSwitchOption? {
        guard let autoSwitchEnabled, let sleepSettingsFlag else { return nil }
        return .from(enabled: autoSwitchEnabled, flag: sleepSettingsFlag)
    }
}

/// One labelled capture of the 01 01 state dump, used to map its layout.
struct StateSnapshot: Identifiable, Codable, Equatable {
    var id = UUID()
    var date = Date()
    var label: String
    var body: Data

    /// Body offsets whose value differs from `previous`.
    func changedOffsets(from previous: StateSnapshot?) -> Set<Int> {
        guard let previous else { return [] }
        var changed: Set<Int> = []
        let count = max(body.count, previous.body.count)
        for index in 0..<count {
            let a: UInt8? = index < body.count ? body[index] : nil
            let b: UInt8? = index < previous.body.count ? previous.body[index] : nil
            if a != b { changed.insert(index) }
        }
        return changed
    }
}

struct CommandResult: Equatable {
    enum Status: Equatable {
        case sent, acknowledged, noResponse
    }

    let command: SoundcorePacket.Command
    var status: Status
    var date: Date
}

struct WriteCandidate: Identifiable {
    let characteristic: CBCharacteristic
    let score: Int
    var id: ObjectIdentifier { ObjectIdentifier(characteristic) }
}

/// Errors surfaced to Shortcuts. Each has a sentence a person can act on.
enum A30Error: Error, CustomLocalizedStringResourceConvertible {
    case bluetoothOff
    case unauthorized
    case notFound
    case connectionFailed(String)
    case noResponse(String)
    case timedOut
    case backgroundExpired

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .bluetoothOff: return "Bluetooth is off."
        case .unauthorized: return "Soundcore Utilities is not allowed to use Bluetooth. Enable it in Settings."
        case .notFound: return "No Sleep A30 is connected. Connect the earbuds in Settings › Bluetooth first."
        case .connectionFailed(let message): return "Could not connect to the Sleep A30: \(message)"
        case .noResponse(let command): return "The earbuds did not confirm \(command)."
        case .timedOut: return "Timed out waiting for the Sleep A30."
        case .backgroundExpired: return "The background action ran out of time before the earbuds could be verified. Open Headphone Control and check the connection."
        }
    }
}

@Observable
final class BluetoothManager: NSObject {
    /// One instance for the UI and for App Intents, which run inside the app process.
    static let shared = BluetoothManager()

    private(set) var state: CBManagerState = .unknown
    private(set) var isScanning = false
    var useTransportBridging = true
    var showOnlyNamed = true

    private(set) var discovered: [DiscoveredPeripheral] = []
    private(set) var systemConnected: [CBPeripheral] = []
    private(set) var playbackOutputs: [PlaybackOutput] = []
    @ObservationIgnored private var serviceMatchedIdentifiers: Set<UUID> = []

    private(set) var phase: ConnectionPhase = .idle
    private(set) var connectedPeripheral: CBPeripheral?
    private(set) var services: [CBService] = []
    private(set) var characteristics: [CBCharacteristic] = []
    private(set) var writeCandidates: [WriteCandidate] = []
    private(set) var selectedWriteCharacteristic: CBCharacteristic?
    /// nil = not probed yet, true = earbuds answered the probe, false = no candidate answered.
    private(set) var probeConfirmed: Bool?
    private(set) var deviceState = A30State()
    private(set) var lastCommandResult: CommandResult?
    private(set) var log: [LogEntry] = []
    private(set) var lastStateDump: Data?
    private(set) var snapshots: [StateSnapshot] = []

    /// Service UUIDs seen on any peripheral identified as a Sleep A30. Persisted
    /// so `retrieveConnectedPeripherals` can find the Classic identity on launch.
    private(set) var learnedServiceUUIDs: [CBUUID] = []
    /// Identifier of the peripheral that last answered the probe. Persisted.
    private(set) var knownGoodIdentifier: UUID?
    /// Identities tried during the current auto-connect attempt that did not answer.
    private(set) var triedIdentifiers: Set<UUID> = []

    @ObservationIgnored private var central: CBCentralManager!
    @ObservationIgnored private var pendingServiceDiscovery = 0
    @ObservationIgnored private var stateReplyCount = 0
    @ObservationIgnored private var pendingCommand: SoundcorePacket.Command?
    @ObservationIgnored private var pendingSnapshotLabel: String?
    @ObservationIgnored private var wantsAutoConnect = false
    @ObservationIgnored private var continueAfterDisconnect = false
    @ObservationIgnored private var searchTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var connectTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var ackTask: Task<Void, Never>?
    @ObservationIgnored private lazy var sessionOwnership = ControlSessionOwnership { [weak self] in
        self?.releaseControlSession()
    }
    @ObservationIgnored private var releasingPeripherals: Set<UUID> = []
    @ObservationIgnored private var pendingManualConnection: CBPeripheral?
    private(set) var shortcutInProgress = false
    @ObservationIgnored private var shortcutDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var shortcutExpired = false
    @ObservationIgnored private var shortcutBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    static let searchTimeout: Duration = .seconds(12)
    static let connectTimeout: Duration = .seconds(10)
    static let learnedServicesKey = "learnedServiceUUIDs"
    static let knownGoodIdentifierKey = "knownGoodPeripheralIdentifier"
    static let snapshotsKey = "stateSnapshots"
    static let lastShortcutReportKey = "lastShortcutReport"
    static let probeTimeout: Duration = .seconds(4)
    static let ackTimeout: Duration = .seconds(6)

    /// Model-level control service from the captures in PROTOCOL.md, shared by
    /// A30 units. Include it before learning anything on this phone: the bridged
    /// Classic identity may not expose any of the generic services below.
    static let a30ControlServiceUUID = CBUUID(string: "0209F5DA-0000-1000-8000-00805F9B34FB")

    /// Services to ask the system about for "already connected" peripherals.
    /// The standard profiles and vendor services provide discovery fallbacks.
    static let candidateServiceUUIDs: [CBUUID] = [
        a30ControlServiceUUID,
        CBUUID(string: "1800"), CBUUID(string: "1801"), CBUUID(string: "180A"), CBUUID(string: "180F"),
        CBUUID(string: "FF00"), CBUUID(string: "FF01"), CBUUID(string: "FF10"), CBUUID(string: "FFC0"),
        CBUUID(string: "FFE0"), CBUUID(string: "FFE5"), CBUUID(string: "FFF0"), CBUUID(string: "FEE7"),
        CBUUID(string: "FE2C"), CBUUID(string: "FD2D"),
    ]

    override init() {
        super.init()
        let defaults = UserDefaults.standard
        learnedServiceUUIDs = (defaults.stringArray(forKey: Self.learnedServicesKey) ?? []).map { CBUUID(string: $0) }
        knownGoodIdentifier = defaults.string(forKey: Self.knownGoodIdentifierKey).flatMap(UUID.init)
        if let data = defaults.data(forKey: Self.snapshotsKey),
           let saved = try? JSONDecoder().decode([StateSnapshot].self, from: data) {
            snapshots = saved
        }
        central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: - State snapshots (developer tool)

    /// Requests the state dump and files the reply under `label`.
    func captureSnapshot(label: String) {
        guard canSend else {
            append(.error, "Cannot capture snapshot: not ready")
            return
        }
        pendingSnapshotLabel = label.isEmpty ? "Snapshot \(snapshots.count + 1)" : label
        send(SoundcorePacket.requestState)
    }

    func deleteSnapshots(at offsets: IndexSet) {
        snapshots = snapshots.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        persistSnapshots()
    }

    func clearSnapshots() {
        snapshots.removeAll()
        persistSnapshots()
    }

    private func persistSnapshots() {
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: Self.snapshotsKey)
        }
    }

    /// Plain-text export: every snapshot as an offset-labelled hex dump plus the bytes that changed.
    func exportSnapshots() -> String {
        var lines: [String] = ["Sleep A30 state snapshots (01 01 reply body, offsets from body start)", ""]
        var previous: StateSnapshot?
        for (index, snapshot) in snapshots.enumerated() {
            lines.append("## \(index + 1). \(snapshot.label)  (\(snapshot.date.formatted(date: .abbreviated, time: .standard)), \(snapshot.body.count) bytes)")
            let bytes = [UInt8](snapshot.body)
            for row in stride(from: 0, to: bytes.count, by: 16) {
                let slice = bytes[row..<min(row + 16, bytes.count)]
                lines.append(String(format: "%03d: ", row) + slice.map { String(format: "%02X", $0) }.joined(separator: " "))
            }
            let changed = snapshot.changedOffsets(from: previous).sorted()
            if let previous {
                if changed.isEmpty {
                    lines.append("changed vs previous: none")
                } else {
                    let details = changed.map { offset -> String in
                        let old = offset < previous.body.count ? String(format: "%02X", previous.body[offset]) : "--"
                        let new = offset < snapshot.body.count ? String(format: "%02X", snapshot.body[offset]) : "--"
                        return "\(offset): \(old)->\(new)"
                    }
                    lines.append("changed vs previous: " + details.joined(separator: ", "))
                }
            }
            lines.append("")
            previous = snapshot
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Device identification

    /// Matches "soundcore Sleep A30" and "soundcore Sleep A30 LE" without
    /// depending on a specific unit.
    nonisolated static func looksLikeA30(_ name: String?) -> Bool {
        guard let name = name?.lowercased() else { return false }
        return name.contains("a30") && (name.contains("soundcore") || name.contains("sleep"))
    }

    /// The LE identity advertises with an " LE" suffix; the Classic identity does not.
    nonisolated static func isLEIdentityName(_ name: String?) -> Bool {
        guard let name = name?.lowercased().trimmingCharacters(in: .whitespaces) else { return false }
        return name.hasSuffix(" le") || name.hasSuffix("-le") || name.hasSuffix("_le")
    }

    var connectedDeviceName: String? {
        connectedPeripheral.map(Self.displayName)
    }

    var hasSupportedControls: Bool {
        phase == .ready && probeConfirmed == true
    }

    static func isSupportedDevice(name: String?, serviceUUIDs: [CBUUID]) -> Bool {
        looksLikeA30(name) || serviceUUIDs.contains(a30ControlServiceUUID)
    }

    private func isA30Candidate(_ peripheral: CBPeripheral) -> Bool {
        Self.isSupportedDevice(name: peripheral.name, serviceUUIDs: peripheral.services?.map(\.uuid) ?? [])
            || serviceMatchedIdentifiers.contains(peripheral.identifier)
            || discovered.contains { $0.id == peripheral.identifier && Self.isSupportedDevice(name: $0.name, serviceUUIDs: $0.advertisedServices) }
    }

    /// Reads the route without activating an audio session or interrupting playback.
    func refreshPlaybackRoute() {
        guard sessionOwnership.hasDemand else { return }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map {
            PlaybackOutput(id: $0.uid, name: $0.portName, isBluetooth: [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType))
        }
        if outputs != playbackOutputs {
            playbackOutputs = outputs
            append(.info, "Playback route: \(outputs.map(\.name).joined(separator: ", "))")
        }
    }

    func refreshDevices() {
        guard sessionOwnership.foregroundActive else { return }
        refreshPlaybackRoute()
        refreshSystemConnected()
        autoConnect()
    }

    /// A user may inspect any visible peripheral. Services must identify an A30
    /// before we subscribe or send any Soundcore packets.
    func inspectDevice(_ peripheral: CBPeripheral) {
        guard sessionOwnership.foregroundActive, !shortcutInProgress else { return }
        cancelAutoConnect()
        continueAfterDisconnect = false
        connect(peripheral)
    }

    func setForegroundActive(_ active: Bool) {
        sessionOwnership.setForegroundActive(active)
        if active, !shortcutInProgress { refreshDevices() }
    }

    /// Releases only this central manager's local connection. No unpairing,
    /// Bluetooth power changes, or audio-route changes are requested.
    private func releaseControlSession() {
        cancelAutoConnect()
        continueAfterDisconnect = false
        pendingManualConnection = nil
        if isScanning { stopScan() }
        let peripheral = connectedPeripheral
        if let peripheral {
            if peripheral.state == .connected {
                for characteristic in characteristics where characteristic.isNotifying {
                    peripheral.setNotifyValue(false, for: characteristic)
                }
            }
            if peripheral.state != .disconnected {
                releasingPeripherals.insert(peripheral.identifier)
                central.cancelPeripheralConnection(peripheral)
            }
        }
        connectedPeripheral = nil
        resetPeripheralState(clearReadings: false)
        systemConnected = []
        discovered = []
        phase = .idle
        append(.info, "Released app-local control session; no idle monitoring")
    }

    /// All service UUIDs worth asking the system about: the generic net plus whatever we have learned.
    private var connectedQueryUUIDs: [CBUUID] {
        Self.connectedQueryUUIDs(learned: learnedServiceUUIDs)
    }

    static func connectedQueryUUIDs(learned: [CBUUID]) -> [CBUUID] {
        var set = Self.candidateServiceUUIDs
        for uuid in learned where !set.contains(uuid) { set.append(uuid) }
        return set
    }

    private func learnServices(_ uuids: [CBUUID]) {
        var merged = learnedServiceUUIDs
        for uuid in uuids where !merged.contains(uuid) { merged.append(uuid) }
        guard merged.count != learnedServiceUUIDs.count else { return }
        learnedServiceUUIDs = merged
        UserDefaults.standard.set(merged.map(\.uuidString), forKey: Self.learnedServicesKey)
        append(.info, "Learned service UUIDs: \(merged.map(\.uuidString).joined(separator: ", "))")
    }

    private func remember(knownGood identifier: UUID?) {
        knownGoodIdentifier = identifier
        UserDefaults.standard.set(identifier?.uuidString, forKey: Self.knownGoodIdentifierKey)
    }

    /// Clears everything learned about the earbuds (developer screen).
    func forgetLearnedDevice() {
        learnedServiceUUIDs = []
        remember(knownGood: nil)
        UserDefaults.standard.removeObject(forKey: Self.learnedServicesKey)
        append(.info, "Forgot learned services and known-good identity")
    }

    // MARK: - Automatic flow

    /// Finds a Sleep A30, connects, discovers, and probes. Safe to call repeatedly.
    func autoConnect() {
        guard sessionOwnership.hasDemand else { return }
        refreshPlaybackRoute()
        wantsAutoConnect = true
        guard releasingPeripherals.isEmpty else { return }
        switch state {
        case .poweredOn:
            break
        case .unauthorized:
            phase = .unauthorized
            return
        case .unknown, .resetting:
            // Wait for centralManagerDidUpdateState to call back in.
            return
        default:
            phase = .bluetoothOff
            return
        }
        if let peripheral = connectedPeripheral, peripheral.state == .connected {
            if phase == .ready || phase == .discovering || phase == .probing { return }
        }
        if phase == .connecting || phase == .searching { return }

        triedIdentifiers = []
        append(.info, "Auto-connect: searching for a Sleep A30")
        tryNextCandidate()
    }

    /// Candidate identities in the order worth trying, excluding ones that already failed this attempt.
    private func nextCandidate() -> CBPeripheral? {
        var ordered: [CBPeripheral] = []
        let named = systemConnected.filter { isA30Candidate($0) }
        ordered += named.filter { !Self.isLEIdentityName($0.name) }
        ordered += named.filter { Self.isLEIdentityName($0.name) }
        // A restored identifier can belong to the old phone/pairing. Prefer
        // identities iOS reports as connected now, even if we have never used them.
        if let identifier = knownGoodIdentifier {
            ordered += central.retrievePeripherals(withIdentifiers: [identifier])
        }
        ordered += discovered.filter { Self.isSupportedDevice(name: $0.name, serviceUUIDs: $0.advertisedServices) }.map(\.peripheral)
        var seen: Set<UUID> = []
        return ordered.first { peripheral in
            guard !triedIdentifiers.contains(peripheral.identifier), !seen.contains(peripheral.identifier) else { return false }
            seen.insert(peripheral.identifier)
            return true
        }
    }

    private func tryNextCandidate() {
        guard sessionOwnership.hasDemand else { return }
        phase = .searching
        refreshSystemConnected()
        if let candidate = nextCandidate() {
            append(.info, "Auto-connect: trying \(Self.displayName(candidate)) (\(candidate.identifier.uuidString))")
            connect(candidate)
            return
        }
        startScan()
        searchTimeoutTask?.cancel()
        searchTimeoutTask = Task { [weak self] in
            let deadline = ContinuousClock.now + Self.searchTimeout
            // The Classic connection may appear after the search starts without
            // any LE advertisement. Re-query it throughout the search window.
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.phase == .searching else { return }
                self.refreshSystemConnected()
                if let candidate = self.nextCandidate() {
                    self.connect(candidate)
                    return
                }
            }
            guard !Task.isCancelled, let self, self.phase == .searching else { return }
            self.stopScan()
            self.wantsAutoConnect = false
            if self.triedIdentifiers.isEmpty {
                self.phase = .notFound
                self.append(.error, "Auto-connect: no Sleep A30 found within \(Self.searchTimeout)")
            } else {
                self.phase = .failed("Found a Sleep A30 but it did not answer on any connection")
                self.append(.error, "Auto-connect: \(self.triedIdentifiers.count) identit(ies) tried, none answered")
            }
        }
    }

    /// Gives up on the current peripheral and moves on to the next candidate identity.
    private func dropCurrentAndContinue(reason: String) {
        guard let peripheral = connectedPeripheral else {
            tryNextCandidate()
            return
        }
        triedIdentifiers.insert(peripheral.identifier)
        append(.info, "Auto-connect: dropping \(Self.displayName(peripheral)): \(reason)")
        if peripheral.state == .connected || peripheral.state == .connecting {
            continueAfterDisconnect = true
            central.cancelPeripheralConnection(peripheral)
        } else {
            connectedPeripheral = nil
            resetPeripheralState()
            tryNextCandidate()
        }
    }

    func cancelAutoConnect() {
        wantsAutoConnect = false
        searchTimeoutTask?.cancel()
        connectTimeoutTask?.cancel()
        if phase == .searching {
            stopScan()
            phase = .idle
        }
    }

    /// Re-runs the characteristic probe on the current connection.
    func probeAgain() {
        guard connectedPeripheral?.state == .connected, !writeCandidates.isEmpty else { return }
        probeTask?.cancel()
        probeTask = Task { [weak self] in await self?.runProbe() }
    }

    // MARK: - Manual actions (developer screen)

    func startScan() {
        guard sessionOwnership.hasDemand else { return }
        guard state == .poweredOn else {
            append(.error, "Cannot scan: Bluetooth is \(Self.describe(state))")
            return
        }
        discovered.removeAll()
        let background = shortcutInProgress || UIApplication.shared.applicationState != .active
        central.scanForPeripherals(withServices: background ? connectedQueryUUIDs : nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: !background])
        isScanning = true
        append(.info, background ? "Scanning for known services in background" : "Scanning for LE advertisements")
    }

    func stopScan() {
        central.stopScan()
        isScanning = false
    }

    func refreshSystemConnected() {
        guard sessionOwnership.hasDemand, state == .poweredOn else { return }
        let serviceMatches = central.retrieveConnectedPeripherals(withServices: [Self.a30ControlServiceUUID])
        serviceMatchedIdentifiers = Set(serviceMatches.map(\.identifier))
        var seen: Set<UUID> = []
        let peripherals = central.retrieveConnectedPeripherals(withServices: connectedQueryUUIDs)
            + serviceMatches
        systemConnected = peripherals.filter { seen.insert($0.identifier).inserted }
        append(.info, "System reports \(systemConnected.count) connected peripheral(s): \(systemConnected.map(Self.displayName).joined(separator: ", "))")
    }

    func connect(_ peripheral: CBPeripheral) {
        guard sessionOwnership.hasDemand else { return }
        guard releasingPeripherals.isEmpty else {
            pendingManualConnection = peripheral
            return
        }
        searchTimeoutTask?.cancel()
        if isScanning { stopScan() }
        if let current = connectedPeripheral, current != peripheral {
            central.cancelPeripheralConnection(current)
        }
        resetPeripheralState()
        connectedPeripheral = peripheral
        peripheral.delegate = self
        var options: [String: Any] = [:]
        if useTransportBridging {
            options[CBConnectPeripheralOptionEnableTransportBridgingKey] = true
        }
        phase = .connecting
        append(.info, "Connecting to \(Self.displayName(peripheral)) (\(peripheral.identifier.uuidString)) bridging=\(useTransportBridging)")
        central.connect(peripheral, options: options)
        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.connectTimeout)
            guard !Task.isCancelled, let self, [.connecting, .discovering].contains(self.phase), self.connectedPeripheral == peripheral else { return }
            self.append(.error, "Connect to \(Self.displayName(peripheral)) timed out")
            self.central.cancelPeripheralConnection(peripheral)
            self.connectedPeripheral = nil
            self.resetPeripheralState()
            if self.wantsAutoConnect {
                self.triedIdentifiers.insert(peripheral.identifier)
                self.tryNextCandidate()
            } else {
                self.phase = .failed("Connection timed out")
            }
        }
    }

    func releaseConnection() {
        guard !shortcutInProgress else { return }
        releaseControlSession()
    }

    func select(writeCharacteristic characteristic: CBCharacteristic) {
        selectedWriteCharacteristic = characteristic
        append(.info, "Write target: \(characteristic.uuid) in service \(characteristic.service?.uuid.uuidString ?? "?")")
    }

    func toggleNotify(_ characteristic: CBCharacteristic) {
        guard let peripheral = connectedPeripheral else { return }
        peripheral.setNotifyValue(!characteristic.isNotifying, for: characteristic)
    }

    func read(_ characteristic: CBCharacteristic) {
        guard let peripheral = connectedPeripheral else { return }
        peripheral.readValue(for: characteristic)
    }

    var canSend: Bool {
        connectedPeripheral?.state == .connected && selectedWriteCharacteristic != nil
    }

    // MARK: - Sending

    /// Sends a known command and tracks whether the earbuds acknowledge it.
    func send(command: SoundcorePacket.Command) {
        guard !shortcutInProgress else {
            append(.info, "A Shortcut is using the control channel; ignoring overlapping UI command")
            return
        }
        Task {
            do { _ = try await perform(command) }
            catch {
                lastCommandResult = CommandResult(command: command, status: .noResponse, date: Date())
                append(.error, "UI command failed: \(error)")
            }
        }
    }

    private func sendTrackedCommand(_ command: SoundcorePacket.Command) {
        guard canSend else {
            append(.error, "Cannot send \(command.title): not ready")
            return
        }
        ackTask?.cancel()
        pendingCommand = command
        lastCommandResult = CommandResult(command: command, status: .sent, date: Date())
        send(command.data)
        ackTask = Task { [weak self] in
            try? await Task.sleep(for: Self.ackTimeout)
            guard !Task.isCancelled, let self, self.pendingCommand == command else { return }
            self.pendingCommand = nil
            self.lastCommandResult = CommandResult(command: command, status: .noResponse, date: Date())
            self.append(.error, "No acknowledgement for \(command.title) within \(Self.ackTimeout)")
        }
    }

    /// Sets the once-asleep behaviour. The official app writes only the byte that
    /// changed; we write both so the result does not depend on prior state.
    func setAutoSwitch(_ option: SoundcorePacket.AutoSwitchOption) {
        guard !shortcutInProgress else { return }
        Task {
            do { try await performAutoSwitch(option) }
            catch {
                lastCommandResult = CommandResult(command: .autoSwitch(option.enabled ? 1 : 0), status: .noResponse, date: Date())
                append(.error, "UI once-asleep command failed: \(error)")
            }
        }
    }

    // MARK: - Async API (App Intents)

    /// Connects if needed and returns once commands can be sent, or throws with a reason.
    func ensureReady(timeout: Duration = .seconds(15)) async throws {
        try checkShortcutLifetime()
        let releaseDeadline = ContinuousClock.now + .seconds(3)
        while !releasingPeripherals.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
            try checkShortcutLifetime()
            guard ContinuousClock.now < releaseDeadline else {
                throw A30Error.connectionFailed("The previous control session has not finished releasing")
            }
        }
        if hasSupportedControls, canSend { return }
        autoConnect()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            try checkShortcutLifetime()
            switch phase {
            case .ready where canSend: return
            case .bluetoothOff: throw A30Error.bluetoothOff
            case .unauthorized: throw A30Error.unauthorized
            case .notFound: throw A30Error.notFound
            case .failed(let message): throw A30Error.connectionFailed(message)
            default: continue
            }
        }
        throw A30Error.timedOut
    }

    /// Sends a command and waits for the earbuds' acknowledgement.
    @discardableResult
    func perform(_ command: SoundcorePacket.Command) async throws -> CommandResult {
        try await withShortcutSession {
            if case .audioSource(let source) = command {
                try await AudioSourceChange.run(to: source, read: {
                    _ = try await self.performCommand(.requestState)
                    return self.deviceState.audioSource
                }, write: { value in
                    _ = try await self.performCommand(.audioSource(value))
                }, reconnect: {
                    try await self.reconnectForShortcut()
                })
                let result = CommandResult(command: command, status: .acknowledged, date: Date())
                lastCommandResult = result
                append(.info, "Shortcut verified audio source: \(source.title)")
                return result
            }
            return try await performCommand(command)
        }
    }

    private func performCommand(_ command: SoundcorePacket.Command) async throws -> CommandResult {
        try await ensureReady()
        try await waitForNotifications()
        try await waitForWriteCapacity()
        sendTrackedCommand(command)
        defer {
            ackTask?.cancel()
            pendingCommand = nil
        }
        let deadline = ContinuousClock.now + Self.ackTimeout + .milliseconds(500)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            try checkShortcutLifetime()
            guard canSend else { throw A30Error.connectionFailed("Control connection closed during the command") }
            if let result = lastCommandResult, result.command == command {
                switch result.status {
                case .acknowledged: return result
                case .noResponse: throw A30Error.noResponse(command.title)
                case .sent: continue
                }
            }
        }
        throw A30Error.noResponse(command.title)
    }

    /// Sets the once-asleep behaviour and waits for both writes to be acknowledged.
    func performAutoSwitch(_ option: SoundcorePacket.AutoSwitchOption) async throws {
        try await withShortcutSession {
            _ = try await performCommand(.sleepSettingsFlag(option.flag))
            _ = try await performCommand(.autoSwitch(option.enabled ? 1 : 0))
        }
    }

    func performSleepTimer(enabled: Bool, minutes: UInt16? = nil) async throws {
        try await withShortcutSession {
            _ = try await performCommand(.requestState)
            _ = try await performCommand(.sleepTimer(
                enabled: enabled,
                minutes: minutes ?? deviceState.sleepTimer?.minutes ?? 30,
                flag: deviceState.sleepSettingsFlag ?? 0
            ))
        }
    }

    /// Refreshes everything the earbuds report: the state dump and the timer countdown.
    func refreshStatus() async throws -> A30State {
        try await withShortcutSession {
            _ = try await performCommand(.requestState)
            _ = try await performCommand(.querySleepTimer)
            return deviceState
        }
    }

    func readSleepTimer() async throws -> SoundcorePacket.SleepTimerStatus? {
        try await withShortcutSession {
            _ = try await performCommand(.querySleepTimer)
            return deviceState.sleepTimer
        }
    }

    /// Serialize Shortcuts and hold a bounded execution assertion. Neither the
    /// assertion nor bluetooth-central grants unlimited background execution.
    private func withShortcutSession<T>(_ operation: () async throws -> T) async throws -> T {
        let lease = sessionOwnership.acquireAction()
        var reportStart: Date?
        defer {
            // A cancelled/timed-out waiter must not clear the running action's state.
            if reportStart != nil {
                ackTask?.cancel()
                pendingCommand = nil
                shortcutDeadline = nil
                shortcutInProgress = false
            }
            sessionOwnership.releaseAction(lease)
            if let reportStart {
                let recent = log.filter { $0.date >= reportStart }.map { "\($0.date.ISO8601Format()) \($0.message)" }
                UserDefaults.standard.set(recent.joined(separator: "\n"), forKey: Self.lastShortcutReportKey)
                endShortcutBackgroundTask()
            }
        }
        let queueDeadline = ContinuousClock.now + .seconds(30)
        while shortcutInProgress {
            try await Task.sleep(for: .milliseconds(100))
            guard ContinuousClock.now < queueDeadline else { throw A30Error.timedOut }
        }
        try Task.checkCancellation()
        shortcutInProgress = true
        reportStart = Date()
        shortcutExpired = false
        shortcutDeadline = .now + .seconds(30)
        if isScanning {
            stopScan()
            startScan()
        }
        ackTask?.cancel()
        pendingCommand = nil
        shortcutBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Sleep A30 Action") { [weak self] in
            guard let self else { return }
            self.shortcutExpired = true
            self.releaseControlSession()
            self.append(.error, "Action background execution expired")
            self.endShortcutBackgroundTask()
        }
        append(.info, "Action started; app state=\(UIApplication.shared.applicationState.rawValue)")
        do {
            let result = try await operation()
            append(.info, "Action completed")
            return result
        } catch {
            cancelAutoConnect()
            probeTask?.cancel()
            if phase != .ready {
                releaseControlSession()
                phase = .failed("Action could not verify the earbuds. Try connecting in the app.")
            }
            append(.error, "Action failed: \(error)")
            throw error
        }
    }

    private func endShortcutBackgroundTask() {
        if shortcutBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(shortcutBackgroundTask)
            shortcutBackgroundTask = .invalid
        }
    }

    private func checkShortcutLifetime() throws {
        try Task.checkCancellation()
        if shortcutInProgress, shortcutExpired || shortcutDeadline.map({ .now >= $0 }) == true {
            throw A30Error.backgroundExpired
        }
    }

    private func reconnectForShortcut() async throws {
        try checkShortcutLifetime()
        append(.info, "Shortcut: reconnecting control channel before one retry")
        cancelAutoConnect()
        continueAfterDisconnect = false
        probeTask?.cancel()
        if let peripheral = connectedPeripheral {
            central.cancelPeripheralConnection(peripheral)
            let deadline = ContinuousClock.now + .seconds(3)
            while connectedPeripheral != nil {
                try await Task.sleep(for: .milliseconds(50))
                try checkShortcutLifetime()
                guard ContinuousClock.now < deadline else { throw A30Error.connectionFailed("Disconnect did not finish") }
            }
        }
        resetPeripheralState()
        phase = .idle
        try await ensureReady()
    }

    private func waitForNotifications() async throws {
        guard let peripheral = connectedPeripheral, let service = selectedWriteCharacteristic?.service else {
            throw A30Error.connectionFailed("No control channel")
        }
        let replies = (service.characteristics ?? []).filter {
            $0.properties.contains(.notify) || $0.properties.contains(.indicate) || $0.uuid == CBUUID(string: "8888")
        }
        guard !replies.isEmpty else { throw A30Error.connectionFailed("No reply characteristic") }
        for previous in characteristics where previous.isNotifying && !replies.contains(previous) {
            peripheral.setNotifyValue(false, for: previous)
        }
        for reply in replies where !reply.isNotifying { peripheral.setNotifyValue(true, for: reply) }
        let deadline = ContinuousClock.now + .seconds(4)
        while !replies.contains(where: \.isNotifying) {
            try await Task.sleep(for: .milliseconds(50))
            try checkShortcutLifetime()
            guard connectedPeripheral == peripheral, peripheral.state == .connected else {
                throw A30Error.connectionFailed("Disconnected while enabling replies")
            }
            guard ContinuousClock.now < deadline else { throw A30Error.connectionFailed("Reply notifications did not become active") }
        }
    }

    private func waitForWriteCapacity() async throws {
        guard let peripheral = connectedPeripheral, let characteristic = selectedWriteCharacteristic else {
            throw A30Error.connectionFailed("No write channel")
        }
        guard characteristic.properties.contains(.writeWithoutResponse) else { return }
        let deadline = ContinuousClock.now + .seconds(3)
        while !peripheral.canSendWriteWithoutResponse {
            try await Task.sleep(for: .milliseconds(50))
            try checkShortcutLifetime()
            guard peripheral.state == .connected, connectedPeripheral == peripheral else {
                throw A30Error.connectionFailed("Disconnected while waiting to write")
            }
            guard ContinuousClock.now < deadline else { throw A30Error.connectionFailed("Bluetooth write queue did not become ready") }
        }
    }

    /// Writes raw bytes to the selected characteristic.
    func send(_ data: Data) {
        guard sessionOwnership.hasDemand else { return }
        if shortcutInProgress, (try? checkShortcutLifetime()) == nil { return }
        guard let peripheral = connectedPeripheral, peripheral.state == .connected else {
            append(.error, "Not connected")
            return
        }
        guard let characteristic = selectedWriteCharacteristic else {
            append(.error, "No write characteristic selected")
            return
        }
        let type: CBCharacteristicWriteType
        if characteristic.properties.contains(.writeWithoutResponse) {
            type = .withoutResponse
        } else if characteristic.properties.contains(.write) {
            type = .withResponse
        } else {
            append(.error, "Characteristic \(characteristic.uuid) is not writable")
            return
        }
        let limit = peripheral.maximumWriteValueLength(for: type)
        if data.count > limit {
            append(.error, "Packet is \(data.count) bytes but the write limit is \(limit)")
            return
        }
        let description = SoundcorePacket.describe(data)
        append(.tx, "\(data.hexString)\(description.isEmpty ? "" : "  [\(description)]") via \(characteristic.uuid) (\(type == .withoutResponse ? "no response" : "with response"))")
        peripheral.writeValue(data, for: characteristic, type: type)
    }

    func clearLog() {
        log.removeAll()
    }

    /// The whole log as plain text, one entry per line.
    func exportLog() -> String {
        log.map { entry in
            let time = entry.date.formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3)))
            let kind: String
            switch entry.kind {
            case .info: kind = "INFO"
            case .tx: kind = "TX"
            case .rx: kind = "RX"
            case .error: kind = "ERR"
            }
            return "\(time) \(kind) \(entry.message)"
        }.joined(separator: "\n")
    }

    /// Environment and connection facts worth including with a bug report.
    func diagnosticsSummary() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var lines = [
            "App: Headphone Control \(version) (\(build))",
            "iOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Device: \(Self.deviceModelIdentifier)",
            "Bluetooth: \(Self.describe(state))",
            "Phase: \(phase.label)",
        ]
        if let name = connectedDeviceName { lines.append("Earbuds: \(name)") }
        lines.append("Playback: \(playbackOutputs.map(\.name).joined(separator: ", "))")
        lines.append("System-connected: \(systemConnected.map(Self.displayName).joined(separator: ", "))")
        lines.append("Nearby: \(discovered.map(\.name).joined(separator: ", "))")
        if let firmware = deviceState.firmwareLeft { lines.append("Firmware: \(firmware) / \(deviceState.firmwareRight ?? "?")") }
        if let probeConfirmed { lines.append("Probe answered: \(probeConfirmed)") }
        if let target = selectedWriteCharacteristic { lines.append("Write target: \(target.uuid.uuidString)") }
        if !learnedServiceUUIDs.isEmpty { lines.append("Learned services: \(learnedServiceUUIDs.map(\.uuidString).joined(separator: ", "))") }
        if let report = UserDefaults.standard.string(forKey: Self.lastShortcutReportKey) {
            lines.append("Last Shortcut run (saved on this phone):\n\(report)")
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static var deviceModelIdentifier: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
    }

    // MARK: - Helpers

    nonisolated static func displayName(_ peripheral: CBPeripheral) -> String {
        peripheral.name ?? "Unnamed"
    }

    static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "powered on"
        case .poweredOff: return "powered off"
        case .resetting: return "resetting"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    static func describe(_ properties: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if properties.contains(.read) { parts.append("read") }
        if properties.contains(.write) { parts.append("write") }
        if properties.contains(.writeWithoutResponse) { parts.append("write-no-rsp") }
        if properties.contains(.notify) { parts.append("notify") }
        if properties.contains(.indicate) { parts.append("indicate") }
        if properties.contains(.broadcast) { parts.append("broadcast") }
        if properties.contains(.authenticatedSignedWrites) { parts.append("signed-write") }
        if properties.contains(.extendedProperties) { parts.append("ext") }
        return parts.joined(separator: ", ")
    }

    private func append(_ kind: LogEntry.Kind, _ message: String) {
        log.append(LogEntry(kind: kind, message: message))
        if log.count > 500 {
            log.removeFirst(log.count - 500)
        }
    }

    private func resetPeripheralState(clearReadings: Bool = true) {
        probeTask?.cancel()
        ackTask?.cancel()
        services = []
        characteristics = []
        writeCandidates = []
        selectedWriteCharacteristic = nil
        probeConfirmed = nil
        if clearReadings {
            deviceState = A30State()
            lastCommandResult = nil
        }
        pendingCommand = nil
        pendingSnapshotLabel = nil
        pendingServiceDiscovery = 0
        stateReplyCount = 0
    }

    private static func isStandardService(_ uuid: CBUUID) -> Bool {
        guard uuid.data.count == 2 else { return false }
        let value = uuid.data.withUnsafeBytes { UInt16(bigEndian: $0.load(as: UInt16.self)) }
        return value < 0xFF00
    }

    /// Ranks writable characteristics by how much they resemble the Soundcore
    /// control channel: write-without-response, inside a vendor service that
    /// also carries a notify characteristic for responses.
    private func rankWriteCandidates() {
        let ranked = characteristics.compactMap { characteristic -> WriteCandidate? in
            var score = 0
            if characteristic.properties.contains(.writeWithoutResponse) { score += 3 }
            if characteristic.properties.contains(.write) { score += 1 }
            guard score > 0 else { return nil }
            if let service = characteristic.service {
                if service.uuid == Self.a30ControlServiceUUID, characteristic.uuid == CBUUID(string: "7777") { score += 100 }
                if !Self.isStandardService(service.uuid) { score += 2 }
                let siblings = service.characteristics ?? []
                if siblings.contains(where: { $0 != characteristic && ($0.properties.contains(.notify) || $0.properties.contains(.indicate)) }) {
                    score += 2
                }
            }
            return WriteCandidate(characteristic: characteristic, score: score)
        }
        writeCandidates = ranked.sorted { $0.score > $1.score }
        append(.info, "Write candidates: \(writeCandidates.map { "\($0.characteristic.uuid) (\($0.score))" }.joined(separator: ", "))")
    }

    private func runProbe() async {
        guard !Task.isCancelled, sessionOwnership.hasDemand, connectedPeripheral?.state == .connected else { return }
        guard !writeCandidates.isEmpty else {
            probeConfirmed = false
            phase = .failed("No writable characteristic found")
            append(.error, "Probe: nothing to probe")
            return
        }
        phase = .probing
        probeConfirmed = nil
        logSubscriptionState()
        for candidate in writeCandidates {
            guard !Task.isCancelled, connectedPeripheral?.state == .connected else { return }
            selectedWriteCharacteristic = candidate.characteristic
            do {
                try await waitForNotifications()
                try await waitForWriteCapacity()
            } catch {
                if Task.isCancelled { return }
                append(.error, "Probe channel not ready: \(error)")
                continue
            }
            let before = stateReplyCount
            append(.info, "Probe: trying \(candidate.characteristic.uuid)")
            send(SoundcorePacket.requestState)
            let deadline = ContinuousClock.now + Self.probeTimeout
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
                if stateReplyCount > before {
                    probeConfirmed = true
                    phase = .ready
                    wantsAutoConnect = false
                    remember(knownGood: connectedPeripheral?.identifier)
                    append(.info, "Probe: earbuds answered on \(candidate.characteristic.uuid)")
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled, canSend, !shortcutInProgress, pendingCommand == nil {
                        send(SoundcorePacket.Command.querySleepTimer.data)
                    }
                    return
                }
            }
        }
        probeConfirmed = false
        if wantsAutoConnect {
            // A silent LE identity is not a working connection. Keep searching
            // for the bridged identity, including one that appears later.
            dropCurrentAndContinue(reason: "no answer to probe")
            return
        }
        phase = .failed("The device is connected, but its Soundcore controls did not respond. Try reconnecting the earbuds in Settings › Bluetooth.")
        append(.error, "Probe: no candidate answered")
    }

    // MARK: - Delegate handlers (run on the main actor)

    private func handleStateUpdate() {
        state = central.state
        append(.info, "Bluetooth \(Self.describe(state))")
        if state == .poweredOn {
            if sessionOwnership.hasDemand { refreshSystemConnected() }
            if wantsAutoConnect { autoConnect() }
        } else {
            isScanning = false
            systemConnected = []
            discovered = []
            releasingPeripherals = []
            pendingManualConnection = nil
            serviceMatchedIdentifiers = []
            connectedPeripheral = nil
            resetPeripheralState()
            if wantsAutoConnect {
                phase = state == .unauthorized ? .unauthorized : .bluetoothOff
            }
        }
    }

    private func handleDiscovery(_ peripheral: CBPeripheral, advertisement: [String: Any], rssi: NSNumber) {
        guard sessionOwnership.hasDemand, isScanning else { return }
        let advertisedName = advertisement[CBAdvertisementDataLocalNameKey] as? String
        let name = advertisedName ?? peripheral.name ?? "Unnamed"
        let servicesAdvertised = advertisement[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let manufacturerData = advertisement[CBAdvertisementDataManufacturerDataKey] as? Data
        if let index = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            discovered[index].rssi = rssi.intValue
            discovered[index].lastSeen = Date()
            if name != "Unnamed" { discovered[index].name = name }
            if !servicesAdvertised.isEmpty { discovered[index].advertisedServices = servicesAdvertised }
            if manufacturerData != nil { discovered[index].manufacturerData = manufacturerData }
        } else {
            discovered.append(DiscoveredPeripheral(
                peripheral: peripheral,
                name: name,
                rssi: rssi.intValue,
                advertisedServices: servicesAdvertised,
                manufacturerData: manufacturerData,
                lastSeen: Date()
            ))
            if name.localizedCaseInsensitiveContains("soundcore") || name.localizedCaseInsensitiveContains("a30") {
                append(.info, "Found \(name) rssi=\(rssi) services=\(servicesAdvertised.map(\.uuidString).joined(separator: ","))")
            }
        }
        if wantsAutoConnect, phase == .searching, Self.isSupportedDevice(name: name, serviceUUIDs: servicesAdvertised), !triedIdentifiers.contains(peripheral.identifier) {
            append(.info, "Auto-connect: found \(name) by advertisement")
            learnServices(servicesAdvertised)
            refreshSystemConnected()
            // Prefer the system's bridged identity to the plain LE scan result.
            if let candidate = nextCandidate() { connect(candidate) }
        }
    }

    private func handleConnected(_ peripheral: CBPeripheral) {
        guard sessionOwnership.hasDemand, connectedPeripheral == peripheral else { return }
        phase = .discovering
        append(.info, "Connected to \(Self.displayName(peripheral)); MTU no-rsp=\(peripheral.maximumWriteValueLength(for: .withoutResponse)) rsp=\(peripheral.maximumWriteValueLength(for: .withResponse))")
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    private func handleConnectFailure(_ peripheral: CBPeripheral, error: Error?) {
        if finishReleasing(peripheral) { return }
        let message = error?.localizedDescription ?? "unknown error"
        append(.error, "Failed to connect to \(Self.displayName(peripheral)): \(message)")
        guard connectedPeripheral == peripheral else { return }
        connectTimeoutTask?.cancel()
        connectedPeripheral = nil
        resetPeripheralState()
        if wantsAutoConnect {
            triedIdentifiers.insert(peripheral.identifier)
            tryNextCandidate()
        } else {
            phase = .failed(message)
        }
    }

    private func handleDisconnect(_ peripheral: CBPeripheral, error: Error?) {
        if finishReleasing(peripheral) { return }
        guard peripheral.state == .disconnected else { return }
        append(error == nil ? .info : .error, "Disconnected from \(Self.displayName(peripheral))\(error.map { ": \($0.localizedDescription)" } ?? "")")
        guard connectedPeripheral == peripheral else { return }
        connectTimeoutTask?.cancel()
        connectedPeripheral = nil
        resetPeripheralState()
        if continueAfterDisconnect {
            continueAfterDisconnect = false
            tryNextCandidate()
        } else {
            phase = .idle
            wantsAutoConnect = false
        }
    }

    private func finishReleasing(_ peripheral: CBPeripheral) -> Bool {
        guard releasingPeripherals.remove(peripheral.identifier) != nil else { return false }
        append(.info, "App-local release finished for \(Self.displayName(peripheral))")
        if sessionOwnership.hasDemand {
            if let pending = pendingManualConnection {
                pendingManualConnection = nil
                connect(pending)
            } else if wantsAutoConnect {
                autoConnect()
            }
        }
        return true
    }

    private func handleServices(_ peripheral: CBPeripheral, error: Error?) {
        guard connectedPeripheral == peripheral, phase == .discovering else { return }
        if let error {
            phase = .failed("Service discovery failed")
            append(.error, "Service discovery failed: \(error.localizedDescription)")
            return
        }
        services = peripheral.services ?? []
        append(.info, "Discovered \(services.count) service(s): \(services.map(\.uuid.uuidString).joined(separator: ", "))")
        guard Self.isSupportedDevice(name: peripheral.name, serviceUUIDs: services.map(\.uuid))
                || discovered.contains(where: { $0.id == peripheral.identifier && Self.looksLikeA30($0.name) }) else {
            if wantsAutoConnect {
                dropCurrentAndContinue(reason: "Device does not identify as a Sleep A30")
            } else {
                connectedPeripheral = nil
                central.cancelPeripheralConnection(peripheral)
                resetPeripheralState()
                phase = .failed("This device has no supported Soundcore Sleep A30 controls.")
            }
            return
        }
        pendingServiceDiscovery = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
        if services.isEmpty {
            phase = .failed("No GATT services found")
        }
    }

    private func handleCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        guard connectedPeripheral == peripheral, phase == .discovering, services.contains(service) else { return }
        if let error {
            append(.error, "Characteristic discovery failed for \(service.uuid): \(error.localizedDescription)")
        }
        let found = service.characteristics ?? []
        characteristics = services.flatMap { $0.characteristics ?? [] }
        let vendorService = !Self.isStandardService(service.uuid)
        for characteristic in found {
            append(.info, "  \(service.uuid) / \(characteristic.uuid): \(Self.describe(characteristic.properties))")
            // Reply subscriptions are enabled by waitForNotifications for the
            // selected control channel, not every discovered service.
            if vendorService {
                peripheral.discoverDescriptors(for: characteristic)
            }
        }
        pendingServiceDiscovery -= 1
        if pendingServiceDiscovery <= 0 {
            connectTimeoutTask?.cancel()
            learnServices(services.map(\.uuid))
            rankWriteCandidates()
            probeTask?.cancel()
            probeTask = Task { [weak self] in
                // Give the notification subscriptions a moment to settle before probing.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await self?.runProbe()
            }
        }
    }

    private func handleValue(_ characteristic: CBCharacteristic, error: Error?) {
        guard sessionOwnership.hasDemand, characteristic.service?.peripheral == connectedPeripheral,
              characteristics.contains(characteristic) else { return }
        if let error {
            append(.error, "Read/notify error on \(characteristic.uuid): \(error.localizedDescription)")
            return
        }
        let data = characteristic.value ?? Data()
        let parsed = SoundcorePacket.parse(data)
        append(.rx, "\(data.hexString)\(parsed.map { "  [\($0.summary)]" } ?? "") from \(characteristic.uuid)")
        guard let parsed, parsed.direction == .inbound, parsed.checksumValid else { return }
        if SoundcorePacket.response(parsed, confirms: .requestState) { stateReplyCount += 1 }
        applyState(from: parsed)
        if let pending = pendingCommand, SoundcorePacket.response(parsed, confirms: pending) {
            ackTask?.cancel()
            pendingCommand = nil
            lastCommandResult = CommandResult(command: pending, status: .acknowledged, date: Date())
            switch pending {
            case .autoSwitch(let value):
                deviceState.autoSwitchEnabled = value != 0
            case .sleepSettingsFlag(let flag):
                deviceState.sleepSettingsFlag = flag
            default:
                break
            }
        }
    }

    private func applyState(from parsed: SoundcorePacket.Parsed) {
        switch parsed.command {
        case SoundcorePacket.CommandID.audioSourceState, SoundcorePacket.CommandID.setAudioSource:
            if let value = parsed.body.first, let source = SoundcorePacket.AudioSource(rawValue: value) {
                deviceState.audioSource = source
                deviceState.updatedAt = Date()
            }
        case SoundcorePacket.CommandID.noiseCancellingState, SoundcorePacket.CommandID.setNoiseCancelling:
            if let value = parsed.body.first {
                deviceState.noiseCancelling = value != 0
                deviceState.updatedAt = Date()
            }
        case SoundcorePacket.CommandID.sleepTimerStatus:
            if let status = SoundcorePacket.SleepTimerStatus(body: parsed.body) {
                deviceState.sleepTimer = status
                deviceState.sleepSettingsFlag = status.flag
                deviceState.sleepTimerReceivedAt = Date()
                deviceState.updatedAt = Date()
            }
        case SoundcorePacket.CommandID.requestState:
            lastStateDump = Data(parsed.body)
            if let dump = SoundcorePacket.StateDump(body: parsed.body) {
                deviceState.audioSource = dump.audioSource
                deviceState.noiseCancelling = dump.noiseCancelling
                deviceState.sleepSettingsFlag = dump.sleepSettingsFlag
                deviceState.firmwareLeft = dump.firmwareLeft
                deviceState.firmwareRight = dump.firmwareRight
                deviceState.serialNumber = dump.serialNumber
                deviceState.batteryLevelLeft = dump.batteryLevelLeft
                deviceState.batteryLevelRight = dump.batteryLevelRight
                deviceState.caseBatteryPercent = dump.caseBatteryPercent
                deviceState.bothEarbudsConnected = dump.bothEarbudsConnected
                deviceState.bluetoothAudioPlaying = dump.bluetoothAudioPlaying
                deviceState.localAudioActive = dump.localAudioActive
                if deviceState.sleepTimer == nil {
                    // The dump has no remaining-time field; a 15 03 query follows the probe for that.
                    deviceState.sleepTimer = SoundcorePacket.SleepTimerStatus(body: [
                        dump.sleepTimerEnabled ? 1 : 0, UInt8(dump.sleepTimerMinutes & 0xFF), UInt8(dump.sleepTimerMinutes >> 8),
                        dump.sleepSettingsFlag, 0, 0, 0, 0,
                    ])
                }
                deviceState.updatedAt = Date()
                append(.info, "State dump: fw \(dump.firmwareLeft)/\(dump.firmwareRight), serial \(dump.serialNumber), source \(dump.audioSource?.title ?? "?"), ANC \(dump.noiseCancelling ? "on" : "off"), timer \(dump.sleepTimerEnabled ? "on" : "off") \(dump.sleepTimerMinutes) min, flag \(dump.sleepSettingsFlag), battery L \(dump.batteryLevelLeft.map(String.init) ?? "case") R \(dump.batteryLevelRight.map(String.init) ?? "case") case \(dump.caseBatteryPercent)%, bt playing \(dump.bluetoothAudioPlaying), local \(dump.localAudioActive), b144 \(dump.unknown144) b148 \(dump.unknown148)")
            }
            if let label = pendingSnapshotLabel {
                pendingSnapshotLabel = nil
                snapshots.append(StateSnapshot(label: label, body: Data(parsed.body)))
                persistSnapshots()
                append(.info, "Snapshot \"\(label)\" captured (\(parsed.body.count) bytes)")
            }
        default:
            break
        }
    }

    private func handleDescriptors(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard sessionOwnership.hasDemand, connectedPeripheral == peripheral,
              characteristics.contains(characteristic) else { return }
        if let error {
            append(.error, "Descriptor discovery failed for \(characteristic.uuid): \(error.localizedDescription)")
            return
        }
        let descriptors = characteristic.descriptors ?? []
        append(.info, "  \(characteristic.uuid) descriptors: \(descriptors.map(\.uuid.uuidString).joined(separator: ", "))")
    }

    /// Developer action: ask for notifications on every characteristic and log what CoreBluetooth says.
    func subscribeToEverything() {
        guard let peripheral = connectedPeripheral, peripheral.state == .connected else { return }
        append(.info, "Subscribing to all \(characteristics.count) characteristic(s)")
        for characteristic in characteristics {
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    /// Developer action: dump the subscription state of every characteristic.
    func logSubscriptionState() {
        for characteristic in characteristics {
            append(.info, "  \(characteristic.service?.uuid.uuidString ?? "?") / \(characteristic.uuid): notifying=\(characteristic.isNotifying) props=[\(Self.describe(characteristic.properties))]")
        }
    }

    private func handleWriteResult(_ characteristic: CBCharacteristic, error: Error?) {
        if let error {
            append(.error, "Write to \(characteristic.uuid) failed: \(error.localizedDescription)")
        } else {
            append(.info, "Write to \(characteristic.uuid) acknowledged by GATT")
        }
    }

    private func handleNotifyState(_ characteristic: CBCharacteristic, error: Error?) {
        if let error {
            append(.error, "Notify on \(characteristic.uuid) refused: \(error.localizedDescription) [props: \(Self.describe(characteristic.properties))]")
            return
        }
        append(.info, "Notifications \(characteristic.isNotifying ? "on" : "off") for \(characteristic.uuid)")
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated { handleStateUpdate() }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated { handleDiscovery(peripheral, advertisement: advertisementData, rssi: RSSI) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated { handleConnected(peripheral) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { handleConnectFailure(peripheral, error: error) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { handleDisconnect(peripheral, error: error) }
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated { handleServices(peripheral, error: error) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated { handleCharacteristics(peripheral, service: service, error: error) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { handleValue(characteristic, error: error) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { handleWriteResult(characteristic, error: error) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { handleNotifyState(characteristic, error: error) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { handleDescriptors(peripheral, characteristic: characteristic, error: error) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        MainActor.assumeIsolated {
            append(.info, "Descriptor \(descriptor.uuid) on \(descriptor.characteristic?.uuid.uuidString ?? "?") = \(String(describing: descriptor.value))")
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        MainActor.assumeIsolated {
            guard sessionOwnership.hasDemand, connectedPeripheral == peripheral else { return }
            append(.info, "Peripheral modified services; rediscovering")
            resetPeripheralState()
            phase = .discovering
            peripheral.discoverServices(nil)
        }
    }
}
