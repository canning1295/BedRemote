import Foundation
import CoreBluetooth
import Combine
import os
import CloudKit
import UIKit

private let log = Logger(subsystem: "com.sleepcontroller", category: "BLE")

// MARK: - Discovered Bed

struct DiscoveredBed: Identifiable, Hashable {
    let id: UUID          // CoreBluetooth peripheral identifier (stable on this Mac)
    let name: String      // BLE advertised name (usually the MAC address)
    let rssi: Int

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: DiscoveredBed, rhs: DiscoveredBed) -> Bool { lhs.id == rhs.id }
}

// MARK: - Custom Preset

struct CustomPreset: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var icon: String = "moon.stars.fill"
    var leftFirmness: Int = 50
    var rightFirmness: Int = 50
    var leftHead: Int = 0
    var leftFoot: Int = 0
    var rightHead: Int = 0
    var rightFoot: Int = 0
    var appliesLeft: Bool = true
    var appliesRight: Bool = true
}

// MARK: - Preset Positions

struct PresetPositions: Codable, Equatable {
    var leftHead: Int
    var rightHead: Int
    var bothHead: Int
    var foot: Int
}

struct MotionCalibrationSample: Identifiable, Codable, Hashable {
    var id = UUID()
    var requestedDelta: Int? = nil
    var duration: Double
    var startPosition: Int
    var endPosition: Int
    var delta: Int
    var hitBoundary: Bool
    var capturedAt: Date = Date()
}

struct MotionCalibrationFit: Codable, Equatable {
    var sampleCount: Int
    var rate: Double
    var leadTime: Double
    var intercept: Double
    var updatedAt: Date = Date()
}

struct FineTuneMatrix: Codable, Equatable {
    var bucketDurations: [Int: [Int: Int]] = [:]
}

struct FirmnessCalibration: Codable, Equatable {
    var offset: Double = 0
    var lastRequested: Int? = nil
}

enum MotionCalibrationAxis: String, CaseIterable, Identifiable, Codable {
    case leftHead
    case rightHead
    case sharedFoot

    var id: String { rawValue }
}

struct BedProfile: Codable, Equatable {
    var displayName: String = ""
    var leftSideName: String = "Left"
    var rightSideName: String = "Right"
    var bedType: BedType = .flexTop
    var preferredUserSide: BedSide = .left
    var customPresets: [CustomPreset] = []
    var presetPositions: [String: PresetPositions] = [:]
    var commandNotes: [String: String] = [:]
    var motionRates: [String: Double] = [:]
    var motionLeadTimes: [String: Double] = [:]
    var motionCalibrationSamples: [String: [MotionCalibrationSample]] = [:]
    var motionCalibrationFits: [String: MotionCalibrationFit] = [:]
    var fineTuneMatrices: [String: FineTuneMatrix] = [:]
    var leftFirmnessCalibration: FirmnessCalibration = FirmnessCalibration()
    var rightFirmnessCalibration: FirmnessCalibration = FirmnessCalibration()
}

// MARK: - Bed Type

enum BedType: String, CaseIterable, Identifiable, Codable {
    case flexTop = "FlexTop (Split)"
    case splitKing = "Split King"
    case standard = "Standard"
    var id: String { rawValue }

    var usesSplitHeadLayout: Bool {
        self != .standard
    }
}

// MARK: - Connection State

enum ConnectionState: Equatable {
    case disconnected
    case scanning
    case connecting
    case initializing   // connected, running MCR init handshake
    case connected
    case error(String)
}

// MARK: - BLE Manager

@MainActor
final class BLEManager: NSObject, ObservableObject {

    private enum MotionAxis: String {
        case head
        case foot
    }

    // Published state
    @Published var connectionState: ConnectionState = .disconnected
    @Published var discoveredBeds: [DiscoveredBed] = []
    @Published var bedStatus: BedStatus = BedStatus() {
        didSet { persistPositions() }
    }
    @Published var bedAddress: UInt16 = 0
    @Published var connectedBedName: String = ""
    @Published var lastPositionDebug: String = ""
    @Published var activeMotionTitle: String = ""
    @Published var activeMotionDetail: String = ""
    @Published var activeMotionProgress: Double = 0
    @Published private(set) var hasLostFoundationPositioning: Bool = false
    @Published private(set) var isReturningToFlatForRecalibration: Bool = false
    @Published var probeResults: String = ""
    @Published var isProbing: Bool = false
    @Published var isCalibrating: Bool = false
    @Published var calibrationStatus: String = ""
    @Published var calibrationProgress: Double = 0
    @Published var calibrationLog: String = ""
    @Published private(set) var cloudSyncEnabled: Bool
    @Published private(set) var cloudSyncAccountStatusText: String
    @Published private(set) var cloudSyncLastSyncText: String
    @Published private(set) var cloudSyncLastWriter: String
    @Published private(set) var cloudSyncErrorText: String
    @Published private(set) var isCloudSyncing: Bool
    @Published private(set) var cloudSyncModeText: String
    @Published private(set) var sleepDataStatusText: String
    @Published private(set) var sleepDataDetailText: String
    @Published private(set) var sleepDataWindowCount: Int
    @Published private(set) var sleepNightSummaryCount: Int
    @Published private(set) var sleepDataLatestCaptureText: String
    @Published private(set) var controlCoordinationStatusText: String
    @Published private(set) var controlCoordinationDetailText: String
    @Published private(set) var bedNavigationTitle: String

    // Side names (configurable)
    @Published var leftSideName: String {
        didSet { persistCurrentProfile() }
    }
    @Published var rightSideName: String {
        didSet { persistCurrentProfile() }
    }
    @Published var preferredUserSide: BedSide {
        didSet { persistCurrentProfile() }
    }
    // Bed type
    @Published var bedType: BedType {
        didSet { persistCurrentProfile() }
    }

    // Published moving state for UI
    @Published var isMoving: Bool = false {
        didSet {
            if isMoving {
                idleDisconnectTask?.cancel()
                idleDisconnectTask = nil
            } else {
                scheduleIdleDisconnectIfNeeded()
            }
            updateCommandBackgroundExecution(reason: activeMotionTitle.isEmpty ? "bed command" : activeMotionTitle)
        }
    }

    // MCR position calibration (verified via probe_presets.py)
    // flat = MCR 0, max raised = MCR 83 (Favorite target). Same for both sides.
    private static let mcrFlat = 0
    private static let mcrRaised = 83

    // Preset MCR targets for head (verified). Used to choose the right preset for a given target.
    // Per-side presets (only move the specified side): Flat(4)→0, Snore(6)→15
    // Whole-bed presets (move both sides): ZeroG(5)→45, WatchTV(3)→60, Read(2)→78, Favorite(1)→83
    private static let presetTargets: [(preset: BedPreset, target: Int, perSide: Bool)] = [
        (.flat, 0, true),
        (.snore, 15, true),
        (.zeroG, 45, false),
        (.watchTV, 60, false),
        (.read, 78, false),
        (.favorite, 83, false),
    ]

    private static let lostFoundationPositioningWireSignature: [UInt8] = [
        0x62, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x55
    ]

    private static let lostFoundationPositioningParsedPayloadSignature: [UInt8] = [
        0x62, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    ]

    private static let lostFoundationPositioningParsedPayloadSignatureWith40: [UInt8] = [
        0x62, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40
    ]

    /// Convert MCR raw value to percentage (0=flat, 100=max raised)
    static func mcrToPercent(_ mcr: Int, side: BedSide) -> Int {
        let range = mcrRaised - mcrFlat  // 83
        guard range > 0 else { return 0 }
        return max(0, min(100, (mcr - mcrFlat) * 100 / range))
    }

    /// Convert percentage (0=flat, 100=max raised) to MCR raw value
    static func percentToMCR(_ percent: Int, side: BedSide) -> Int {
        let p = max(0, min(100, percent))
        let range = mcrRaised - mcrFlat  // 83
        return mcrFlat + p * range / 100
    }

    /// Choose a preset whose target is past the desired MCR value in the given direction.
    /// For upward (delta > 0): pick the lowest-target preset that's still above our target.
    /// For downward (delta < 0): use Flat (always per-side, target 0).
    private static func choosePreset(for targetMCR: Int, delta: Int) -> BedPreset {
        if delta < 0 { return .flat }
        // Going up: find the preset with the lowest target that's >= our target
        for entry in presetTargets where entry.target >= targetMCR {
            return entry.preset
        }
        return .favorite // fallback: highest target
    }

    // Internals
    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var rxCharacteristic: CBCharacteristic?
    private var txCharacteristic: CBCharacteristic?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]

    private var notifications: [Data] = []
    private var notifyContinuation: CheckedContinuation<[Data], Never>?
    private var notifyRequestID: UInt64 = 0
    private var nudgeSessionID: UInt64 = 0
    private var initContinuation: CheckedContinuation<Bool, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshSuspensionCount: Int = 0
    private var nudgeTask: Task<Void, Never>?
    private var manualHoldWatchdogTask: Task<Void, Never>?
    private var calibrationTask: Task<Void, Never>?
    private var cloudSyncTask: Task<Void, Never>?
    private var cloudRefreshTask: Task<Void, Never>?
    private var wakeReconnectTask: Task<Void, Never>?
    private var idleDisconnectTask: Task<Void, Never>?
    private var scanFallbackConnectTask: Task<Void, Never>?
    private var connectingTitleTask: Task<Void, Never>?
    private var commandBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var isApplyingProfile = false
    private var appIsActive = true
    private var lastFoundationStatusPayload: [UInt8] = []
    private var lastFoundationStatusSnapshot: (Int, Int, Int, Int)?
    private var foundationStatusGeneration: UInt64 = 0
    private var lastManualHoldHeartbeatAt = Date.distantPast
    private var recentFirmnessSamples: [BedSide: [Int]] = [:]
    private var firmnessCandidateBySide: [BedSide: Int] = [:]
    private var firmnessCandidateCountBySide: [BedSide: Int] = [:]
    private var lastControlInteractionAt = Date()
    private let cloudSyncStore = CloudKitSharedSettingsStore()
    private let sharedControlDeviceID: String
    private var sharedSleepData: SharedSleepDataPayload?
    private var activeControlLeases: [SharedControlScope: SharedControlLeasePayload] = [:]
    private var heldControlScopes: Set<SharedControlScope> = []
    private var controlLeaseRefreshTask: Task<Void, Never>?

    private let fineTuneTargets = [1, 2, 3, 5, 10]

    // Saved bed identifier
    @Published var savedBedID: UUID? {
        didSet {
            if let id = savedBedID {
                UserDefaults.standard.set(id.uuidString, forKey: "savedBedID")
            } else {
                UserDefaults.standard.removeObject(forKey: "savedBedID")
            }
        }
    }
    @Published var savedBedMAC: String {
        didSet {
            UserDefaults.standard.set(savedBedMAC, forKey: "savedBedMAC")
        }
    }

    private var bedProfiles: [String: BedProfile] = [:]
    private var cloudRecordLocators: [String: CloudSettingsRecordLocator] = [:]

    override init() {
        let defaults = UserDefaults.standard
        let restoredSavedBedID = defaults.string(forKey: "savedBedID").flatMap { UUID(uuidString: $0) }
        let restoredSavedBedMAC = defaults.string(forKey: "savedBedMAC") ?? ""
        let restoredCloudSyncEnabled = defaults.bool(forKey: "cloudSyncEnabled")
        if let storedSharedControlDeviceID = defaults.string(forKey: "sharedControlDeviceID") {
            sharedControlDeviceID = storedSharedControlDeviceID
        } else {
            let newSharedControlDeviceID = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
            defaults.set(newSharedControlDeviceID, forKey: "sharedControlDeviceID")
            sharedControlDeviceID = newSharedControlDeviceID
        }

        savedBedID = restoredSavedBedID
        savedBedMAC = restoredSavedBedMAC
        cloudSyncEnabled = restoredCloudSyncEnabled
        cloudSyncAccountStatusText = restoredCloudSyncEnabled ? "Checking iCloud account..." : "Sync is off"
        cloudSyncLastSyncText = "Never"
        cloudSyncLastWriter = ""
        cloudSyncErrorText = ""
        isCloudSyncing = false
        cloudSyncModeText = restoredCloudSyncEnabled ? "Private iCloud only" : "Sync is off"
        sleepDataStatusText = restoredCloudSyncEnabled ? "Waiting for processed sleep data" : "Sleep data sync is off"
        sleepDataDetailText = restoredCloudSyncEnabled
            ? "Processed sleep summaries and signal windows will appear here after the first upload."
            : "Turn on iCloud sync to keep processed sleep data with this bed."
        sleepDataWindowCount = 0
        sleepNightSummaryCount = 0
        sleepDataLatestCaptureText = "None"
        controlCoordinationStatusText = restoredCloudSyncEnabled ? "No active shared control session" : "Shared control coordination is off"
        controlCoordinationDetailText = restoredCloudSyncEnabled
            ? "If another phone moves the bed, the app will show which controls are temporarily reserved."
            : "Turn on iCloud sync to coordinate shared-bed controls across phones."
        bedNavigationTitle = "Sleep Controller"
        if let data = defaults.data(forKey: "bedProfiles"),
           let decoded = try? JSONDecoder().decode([String: BedProfile].self, from: data) {
            bedProfiles = decoded
        }
        if let data = defaults.data(forKey: "cloudRecordLocators"),
           let decoded = try? JSONDecoder().decode([String: CloudSettingsRecordLocator].self, from: data) {
            cloudRecordLocators = decoded
        }

        let initialProfileKey = Self.profileKey(savedBedMAC: restoredSavedBedMAC, savedBedID: restoredSavedBedID) ?? ""
        let initialProfile = bedProfiles[initialProfileKey] ?? BedProfile()
        savedBedDisplayName = initialProfile.displayName
        leftSideName = initialProfile.leftSideName
        rightSideName = initialProfile.rightSideName
        preferredUserSide = initialProfile.preferredUserSide
        bedType = initialProfile.bedType
        customPresets = initialProfile.customPresets
        presetPositions = initialProfile.presetPositions
        commandNotes = initialProfile.commandNotes
        super.init()
        restorePositions()
        centralManager = CBCentralManager(delegate: self, queue: nil)
        updateCloudSyncModeText()
        updateBedNavigationTitle()
    }

    // MARK: - Persistent Position Storage

    private func persistPositions() {
        let ud = UserDefaults.standard
        ud.set(bedStatus.leftHeadPosition, forKey: "pos_leftHead")
        ud.set(bedStatus.leftFootPosition, forKey: "pos_leftFoot")
        ud.set(bedStatus.rightHeadPosition, forKey: "pos_rightHead")
        ud.set(bedStatus.rightFootPosition, forKey: "pos_rightFoot")
    }

    private func restorePositions() {
        let ud = UserDefaults.standard
        bedStatus.leftHeadPosition = ud.integer(forKey: "pos_leftHead")
        bedStatus.leftFootPosition = ud.integer(forKey: "pos_leftFoot")
        bedStatus.rightHeadPosition = ud.integer(forKey: "pos_rightHead")
        bedStatus.rightFootPosition = ud.integer(forKey: "pos_rightFoot")
    }

    var hasSavedBedConfiguration: Bool {
        savedBedID != nil || !savedBedMAC.isEmpty
    }

    // MARK: - Public API

    func startScan() {
        discoveredBeds = []
        discoveredPeripherals = [:]
        scanFallbackConnectTask?.cancel()
        scanFallbackConnectTask = nil
        connectionState = .scanning
        centralManager.scanForPeripherals(withServices: [BLEUUID.service], options: nil)
        log.info("Scanning for beds...")
    }

    func stopScan() {
        scanFallbackConnectTask?.cancel()
        scanFallbackConnectTask = nil
        centralManager.stopScan()
        if connectionState == .scanning {
            connectionState = .disconnected
        }
    }

    func connectToBed(_ bed: DiscoveredBed) {
        stopScan()
        let peripheral = discoveredPeripherals[bed.id] ?? centralManager.retrievePeripherals(withIdentifiers: [bed.id]).first
        guard let peripheral else {
            connectionState = .error("Peripheral not found")
            return
        }
        connectPeripheral(peripheral, mac: bed.name)
    }

    func connectToSavedBed() {
        guard hasSavedBedConfiguration else { return }

        if let savedID = savedBedID {
            let peripherals = centralManager.retrievePeripherals(withIdentifiers: [savedID])
            if let peripheral = peripherals.first {
                log.info("Reconnecting to saved bed by identifier: \(savedID)")
                connectPeripheral(peripheral, mac: savedBedMAC)
                return
            }
        }

        log.info("Saved bed not cached by identifier; scanning for \(self.savedBedMAC, privacy: .public)")
        startScan()
        scheduleScanFallbackAutoConnect()
    }

    func disconnect() {
        releaseRadioConnection(reason: "manual disconnect")
    }

    func forgetBed() {
        disconnect()
        savedBedID = nil
        savedBedMAC = ""
        applyProfile(BedProfile())
        clearSharedSleepDataState()
        clearControlCoordinationState()
        updateCloudSyncModeText()
    }

    func setCloudSyncEnabled(_ enabled: Bool) {
        guard cloudSyncEnabled != enabled else { return }

        cloudSyncEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "cloudSyncEnabled")
        cloudSyncErrorText = ""
        cloudSyncTask?.cancel()

        if enabled {
            cloudSyncAccountStatusText = "Checking iCloud account..."
            cloudSyncLastSyncText = "Waiting for first sync"
            cloudSyncTask = Task { @MainActor in
                await refreshCloudSyncAccountStatus()
                let restored = await loadProfileFromCloud(reason: "enable", allowMissingRemote: true, manual: false)
                if !restored {
                    await syncCurrentProfileToCloud(reason: "enable")
                }
                _ = await loadSleepDataFromCloud(reason: "enable", allowMissingRemote: true)
                await refreshControlLeases(reason: "enable")
                self.startCloudRefreshLoop()
            }
        } else {
            cloudSyncAccountStatusText = "Sync is off"
            cloudSyncLastWriter = ""
            stopCloudRefreshLoop()
            clearSharedSleepDataState()
            clearControlCoordinationState()
        }

        updateCloudSyncModeText()
    }

    func refreshCloudSyncAccountStatus() async {
        let status = await cloudSyncStore.accountStatus()
        cloudSyncAccountStatusText = Self.cloudAccountStatusText(status)
    }

    func handleAppDidBecomeActive() async {
        appIsActive = true
        endCommandBackgroundExecutionIfNeeded()
        scheduleIdleDisconnectIfNeeded()

        guard cloudSyncEnabled else { return }
        await refreshCloudSyncAccountStatus()
        _ = await loadProfileFromCloud(reason: "app active", allowMissingRemote: true, manual: false)
        _ = await loadSleepDataFromCloud(reason: "app active", allowMissingRemote: true)
        await refreshControlLeases(reason: "app active")
        startCloudRefreshLoop()

        if hasSavedBedConfiguration {
            _ = await ensureConnectionReady(trigger: "app active", timeout: 8.0)
        }
    }

    func handleAppDidEnterBackground() {
        appIsActive = false
        stopCloudRefreshLoop()
        if hasInFlightBedCommand {
            beginCommandBackgroundExecution(reason: activeMotionTitle.isEmpty ? "Finishing bed command" : activeMotionTitle)
            log.info("Keeping BLE connection alive while command finishes in background")
            return
        }
        releaseRadioConnection(reason: "app backgrounded")
    }

    func noteUserInteraction() {
        lastControlInteractionAt = Date()
        guard appIsActive else { return }

        scheduleIdleDisconnectIfNeeded()

        guard hasSavedBedConfiguration, centralManager.state == .poweredOn else { return }

        switch connectionState {
        case .connected, .connecting, .initializing, .scanning:
            return
        case .disconnected, .error:
            break
        }

        guard wakeReconnectTask == nil else { return }
        wakeReconnectTask = Task { @MainActor in
            defer { self.wakeReconnectTask = nil }
            _ = await self.ensureConnectionReady(trigger: "screen interaction", timeout: 6.0)
        }
    }

    func reconnectForVisibleControlScreen() {
        guard appIsActive, hasSavedBedConfiguration else { return }

        lastControlInteractionAt = Date()
        scheduleIdleDisconnectIfNeeded()

        switch connectionState {
        case .connected, .connecting, .initializing, .scanning:
            return
        case .disconnected, .error:
            break
        }

        guard wakeReconnectTask == nil else { return }
        wakeReconnectTask = Task { @MainActor in
            defer { self.wakeReconnectTask = nil }
            _ = await self.ensureConnectionReady(trigger: "control screen visible", timeout: 8.0)
        }
    }

    func prepareCloudShareInviteURL() async -> URL? {
        guard cloudSyncEnabled else {
            cloudSyncErrorText = "Turn on iCloud sync before creating an invite"
            return nil
        }

        let status = await cloudSyncStore.accountStatus()
        cloudSyncAccountStatusText = Self.cloudAccountStatusText(status)
        guard status == .available else {
            cloudSyncErrorText = "iCloud is not available for sharing on this device"
            return nil
        }
        guard currentCloudLocator()?.scope != .sharedDatabase else {
            cloudSyncErrorText = "This device already uses a shared iCloud bed profile"
            return nil
        }
        guard let payload = currentSharedProfilePayload() else {
            cloudSyncErrorText = "Connect to a bed before creating an invite"
            return nil
        }

        isCloudSyncing = true
        defer { isCloudSyncing = false }

        do {
            let (shareURL, locator) = try await cloudSyncStore.prepareShare(for: payload, locator: currentCloudLocator())
            persistCloudLocator(locator, for: payload.bedKey)
            cloudSyncLastSyncText = Self.cloudSyncTimestampText(Date())
            cloudSyncLastWriter = payload.updatedBy
            cloudSyncErrorText = ""
            updateCloudSyncModeText()
            return shareURL
        } catch {
            cloudSyncErrorText = error.localizedDescription
            log.error("iCloud share creation failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func acceptCloudShare(_ metadata: CKShare.Metadata) async {
        if !cloudSyncEnabled {
            cloudSyncEnabled = true
            UserDefaults.standard.set(true, forKey: "cloudSyncEnabled")
        }

        isCloudSyncing = true
        defer {
            isCloudSyncing = false
            updateCloudSyncModeText()
            startCloudRefreshLoop()
        }

        do {
            let (payload, locator) = try await cloudSyncStore.acceptShare(metadata: metadata)
            persistCloudLocator(locator, for: payload.bedKey)
            applyRemoteSharedProfile(payload, locator: locator)
            _ = await loadSleepDataFromCloud(reason: "accepted share", allowMissingRemote: true)
            await refreshControlLeases(reason: "accepted share")
            cloudSyncErrorText = ""
            log.info("Accepted CloudKit share for \(payload.bedKey, privacy: .public)")
        } catch {
            cloudSyncErrorText = error.localizedDescription
            log.error("CloudKit share acceptance failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func handleIncomingCloudShareURL(_ url: URL) async {
        guard let host = url.host?.lowercased(), host.contains("icloud.com") else { return }

        cloudSyncErrorText = ""
        isCloudSyncing = true
        defer { isCloudSyncing = false }

        do {
            let metadata = try await cloudSyncStore.fetchShareMetadata(for: url)
            await acceptCloudShare(metadata)
        } catch {
            cloudSyncErrorText = error.localizedDescription
            log.error("CloudKit share URL handling failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // Saved bed display name
    @Published var savedBedDisplayName: String {
        didSet {
            persistCurrentProfile()
            updateBedNavigationTitle()
        }
    }

    // Custom presets
    @Published var customPresets: [CustomPreset] {
        didSet { persistCurrentProfile() }
    }

    // Preset positions (custom head/foot per preset)
    @Published var presetPositions: [String: PresetPositions] = [:] {
        didSet { persistCurrentProfile() }
    }
    @Published var commandNotes: [String: String] = [:] {
        didSet { persistCurrentProfile() }
    }

    func defaultPositions(for preset: BedPreset) -> PresetPositions {
        PresetPositions(
            leftHead: preset.estimatedPosition.head,
            rightHead: preset.estimatedPosition.head,
            bothHead: preset.estimatedPosition.head,
            foot: preset.estimatedPosition.foot
        )
    }

    func positions(for preset: BedPreset) -> PresetPositions {
        presetPositions[preset.name] ?? defaultPositions(for: preset)
    }

    var foundationControlsLocked: Bool {
        hasLostFoundationPositioning && !isReturningToFlatForRecalibration
    }

    var foundationRecoveryTitle: String {
        "Return Bed To Flat"
    }

    var foundationRecoveryMessage: String {
        "The bed lost its positioning data. Return it to flat before using lift controls or presets. If the bed is already flat and the warning remains, the base may need another recalibration attempt."
    }

    var shouldShowControlCoordinationBanner: Bool {
        activeControlLeases.values.contains { lease in
            lease.expiresAt > Date() && !leaseOwnedByCurrentDevice(lease)
        }
    }

    func airControlScope(for side: BedSide) -> SharedControlScope {
        side == .left ? .leftAir : .rightAir
    }

    func foundationControlScope(for side: BedSide) -> SharedControlScope {
        side == .left ? .leftFoundation : .rightFoundation
    }

    func isControlBlocked(for scopes: [SharedControlScope]) -> Bool {
        blockingControlLease(for: scopes) != nil
    }

    private var hasInFlightBedCommand: Bool {
        isMoving || isReturningToFlatForRecalibration
    }

    func usesDefaultPositions(for preset: BedPreset) -> Bool {
        guard let stored = presetPositions[preset.name] else { return true }
        return stored == defaultPositions(for: preset)
    }

    func resetPositions(for preset: BedPreset) {
        presetPositions.removeValue(forKey: preset.name)
    }

    func displayName(for bed: DiscoveredBed) -> String? {
        if let macKey = Self.profileKey(savedBedMAC: bed.name, savedBedID: nil),
           let name = bedProfiles[macKey]?.displayName,
           !name.isEmpty {
            return name
        }

        if let idKey = Self.profileKey(savedBedMAC: "", savedBedID: bed.id),
           let name = bedProfiles[idKey]?.displayName,
           !name.isEmpty {
            return name
        }

        return nil
    }

    var storedBedDisplayName: String {
        let trimmedCurrent = savedBedDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCurrent.isEmpty {
            return trimmedCurrent
        }

        if let key = currentProfileKey(),
           let profile = bedProfiles[key] {
            let name = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name
            }
        }

        if let macKey = Self.profileKey(savedBedMAC: savedBedMAC, savedBedID: nil),
           let profile = bedProfiles[macKey] {
            let name = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name
            }
        }

        if let idKey = Self.profileKey(savedBedMAC: "", savedBedID: savedBedID),
           let profile = bedProfiles[idKey] {
            let name = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name
            }
        }

        return ""
    }

    var availableCalibrationAxes: [MotionCalibrationAxis] {
        bedType.usesSplitHeadLayout ? [.leftHead, .rightHead, .sharedFoot] : [.sharedFoot]
    }

    func calibrationLabel(for axis: MotionCalibrationAxis) -> String {
        switch axis {
        case .leftHead:
            return "\(leftSideName) Head"
        case .rightHead:
            return "\(rightSideName) Head"
        case .sharedFoot:
            return "Shared Foot"
        }
    }

    func preferredSideOrder() -> [BedSide] {
        preferredUserSide == .left ? [.left, .right] : [.right, .left]
    }

    func noteManualHoldHeartbeat() {
        lastManualHoldHeartbeatAt = Date()
    }

    private func roundedSleepNumber(_ value: Int) -> Int {
        let clamped = max(5, min(100, value))
        let rounded = Int((Double(clamped) / 5.0).rounded()) * 5
        return max(5, min(100, rounded))
    }

    private func firmnessCalibration(for side: BedSide) -> FirmnessCalibration {
        guard let key = currentProfileKey() else { return FirmnessCalibration() }
        let profile = profileSeed(for: key)
        return side == .left ? profile.leftFirmnessCalibration : profile.rightFirmnessCalibration
    }

    private func updateFirmnessCalibration(for side: BedSide, scheduleCloudSync: Bool = true, _ update: (inout FirmnessCalibration) -> Void) {
        guard let key = currentProfileKey() else { return }
        var profile = profileSeed(for: key)
        if side == .left {
            update(&profile.leftFirmnessCalibration)
        } else {
            update(&profile.rightFirmnessCalibration)
        }
        bedProfiles[key] = profile
        saveBedProfiles(scheduleCloudSync: scheduleCloudSync)
    }

    private func currentDisplayedFirmness(for side: BedSide) -> Int {
        side == .left ? bedStatus.leftFirmness : bedStatus.rightFirmness
    }

    private func applyDisplayedFirmness(_ value: Int, for side: BedSide) {
        if side == .left {
            bedStatus.leftFirmness = value
        } else {
            bedStatus.rightFirmness = value
        }
    }

    private func stabilizedFirmness(raw: Int, side: BedSide, pumping: Bool) -> Int {
        var samples = recentFirmnessSamples[side, default: []]
        samples.append(raw)
        if samples.count > 7 {
            samples.removeFirst(samples.count - 7)
        }
        recentFirmnessSamples[side] = samples

        let sortedSamples = samples.sorted()
        let medianRaw = sortedSamples[sortedSamples.count / 2]
        let calibration = firmnessCalibration(for: side)
        let corrected = roundedSleepNumber(Int((Double(medianRaw) + calibration.offset).rounded()))
        let current = currentDisplayedFirmness(for: side)
        let anchored = calibration.lastRequested.map(roundedSleepNumber)

        if pumping, let anchored {
            firmnessCandidateBySide[side] = nil
            firmnessCandidateCountBySide[side] = 0
            return anchored
        }

        let baseline = anchored ?? (current > 0 ? current : corrected)
        let difference = abs(corrected - baseline)

        if difference <= 5 {
            firmnessCandidateBySide[side] = nil
            firmnessCandidateCountBySide[side] = 0
            return baseline
        }

        if firmnessCandidateBySide[side] == corrected {
            firmnessCandidateCountBySide[side, default: 0] += 1
        } else {
            firmnessCandidateBySide[side] = corrected
            firmnessCandidateCountBySide[side] = 1
        }

        let threshold = difference >= 10 ? 3 : 5
        if firmnessCandidateCountBySide[side, default: 0] >= threshold {
            updateFirmnessCalibration(for: side, scheduleCloudSync: false) { calibration in
                calibration.lastRequested = corrected
            }
            firmnessCandidateBySide[side] = nil
            firmnessCandidateCountBySide[side] = 0
            return corrected
        }

        return baseline
    }

    private func startManualHoldWatchdog(sessionID: UInt64) {
        manualHoldWatchdogTask?.cancel()
        lastManualHoldHeartbeatAt = Date()
        manualHoldWatchdogTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                guard self.nudgeSessionID == sessionID, self.nudgeTask != nil else { break }
                if Date().timeIntervalSince(self.lastManualHoldHeartbeatAt) > 0.65 {
                    log.warning("Manual hold heartbeat expired; forcing nudge stop")
                    await self.stopNudge()
                    break
                }
            }
        }
    }

    func calibrationSummary(for axis: MotionCalibrationAxis) -> String {
        let upPreview = fineTuneRowPreview(for: axis, direction: .up, startPosition: 0)
        let downPreview = fineTuneRowPreview(for: axis, direction: .down, startPosition: 100)
        return "Up 0/10 bucket: \(upPreview)\nDown 91-100 bucket: \(downPreview)"
    }

    func startMotionCalibration(for axis: MotionCalibrationAxis) {
        guard connectionState == .connected else {
            calibrationStatus = "Connect to a bed before seeding fine tune tables"
            return
        }

        seedFineTuneMatricesIfNeeded(for: axis, forceReset: true)
        calibrationStatus = "Fine tune tables reset to measured defaults"
        calibrationProgress = 1
        calibrationLog = "Seeded \(calibrationLabel(for: axis)) fine tune tables.\n\n\(calibrationSummary(for: axis))"
        isCalibrating = false
    }

    func cancelMotionCalibration() async {
        calibrationTask?.cancel()
        calibrationTask = nil
        isCalibrating = false
        calibrationStatus = "Calibration canceled"
        calibrationProgress = 0
        await forceIdle(settle: true)
        await readFoundationPositions()
        if connectionState == .connected {
            startPeriodicRefresh()
        }
    }

    private func saveBedProfiles(scheduleCloudSync: Bool = true) {
        if let data = try? JSONEncoder().encode(bedProfiles) {
            UserDefaults.standard.set(data, forKey: "bedProfiles")
        }
        if scheduleCloudSync {
            scheduleCloudSyncUpload()
        }
    }

    private func saveCloudRecordLocators() {
        if let data = try? JSONEncoder().encode(cloudRecordLocators) {
            UserDefaults.standard.set(data, forKey: "cloudRecordLocators")
        }
    }

    private func legacyProfileFromUserDefaults() -> BedProfile? {
        let defaults = UserDefaults.standard

        let hasDisplayName = defaults.object(forKey: "savedBedDisplayName") != nil
        let hasLeftName = defaults.object(forKey: "leftSideName") != nil
        let hasRightName = defaults.object(forKey: "rightSideName") != nil
        let hasBedType = defaults.object(forKey: "bedType") != nil
        let hasCustomPresets = defaults.object(forKey: "customPresets") != nil
        let hasPresetPositions = defaults.object(forKey: "presetPositions") != nil

        var motionRates: [String: Double] = [:]
        for axis in [MotionAxis.head, MotionAxis.foot] {
            for direction in [NudgeDirection.up, NudgeDirection.down] {
                let key = learnedRateKey(for: axis, direction: direction)
                let rate = defaults.double(forKey: key)
                if rate > 0 {
                    motionRates[key] = rate
                }
            }
        }

        let hasLegacyMotionRates = !motionRates.isEmpty
        guard hasDisplayName || hasLeftName || hasRightName || hasBedType || hasCustomPresets || hasPresetPositions || hasLegacyMotionRates else {
            return nil
        }

        let displayName = defaults.string(forKey: "savedBedDisplayName") ?? ""
        let leftName = defaults.string(forKey: "leftSideName") ?? "Left"
        let rightName = defaults.string(forKey: "rightSideName") ?? "Right"

        let bedType = defaults.string(forKey: "bedType")
            .flatMap(BedType.init(rawValue:)) ?? .flexTop

        let customPresets: [CustomPreset]
        if let data = defaults.data(forKey: "customPresets"),
           let decoded = try? JSONDecoder().decode([CustomPreset].self, from: data) {
            customPresets = decoded
        } else {
            customPresets = []
        }

        let presetPositions: [String: PresetPositions]
        if let data = defaults.data(forKey: "presetPositions"),
           let decoded = try? JSONDecoder().decode([String: PresetPositions].self, from: data) {
            presetPositions = decoded
        } else {
            presetPositions = [:]
        }

        return BedProfile(
            displayName: displayName,
            leftSideName: leftName,
            rightSideName: rightName,
            bedType: bedType,
            preferredUserSide: .left,
            customPresets: customPresets,
            presetPositions: presetPositions,
            motionRates: motionRates
        )
    }

    private func profileSeed(for key: String) -> BedProfile {
        bedProfiles[key] ?? BedProfile(
            displayName: savedBedDisplayName,
            leftSideName: leftSideName,
            rightSideName: rightSideName,
            bedType: bedType,
            preferredUserSide: preferredUserSide,
            customPresets: customPresets,
            presetPositions: presetPositions,
            commandNotes: commandNotes,
            motionRates: bedProfiles[key]?.motionRates ?? [:],
            motionLeadTimes: bedProfiles[key]?.motionLeadTimes ?? [:],
            motionCalibrationSamples: bedProfiles[key]?.motionCalibrationSamples ?? [:],
            motionCalibrationFits: bedProfiles[key]?.motionCalibrationFits ?? [:],
            fineTuneMatrices: bedProfiles[key]?.fineTuneMatrices ?? [:],
            leftFirmnessCalibration: bedProfiles[key]?.leftFirmnessCalibration ?? FirmnessCalibration(),
            rightFirmnessCalibration: bedProfiles[key]?.rightFirmnessCalibration ?? FirmnessCalibration()
        )
    }

    private static func profileKey(savedBedMAC: String, savedBedID: UUID?) -> String? {
        if !savedBedMAC.isEmpty {
            return "mac:\(savedBedMAC)"
        }
        if let savedBedID {
            return "id:\(savedBedID.uuidString)"
        }
        return nil
    }

    private func currentProfileKey() -> String? {
        Self.profileKey(savedBedMAC: savedBedMAC, savedBedID: savedBedID)
    }

    private func persistCurrentProfile() {
        guard !isApplyingProfile else { return }
        guard let key = currentProfileKey() else { return }
        let existingProfile = profileSeed(for: key)
        bedProfiles[key] = BedProfile(
            displayName: savedBedDisplayName,
            leftSideName: leftSideName,
            rightSideName: rightSideName,
            bedType: bedType,
            preferredUserSide: preferredUserSide,
            customPresets: customPresets,
            presetPositions: presetPositions,
            commandNotes: commandNotes,
            motionRates: existingProfile.motionRates,
            motionLeadTimes: existingProfile.motionLeadTimes,
            motionCalibrationSamples: existingProfile.motionCalibrationSamples,
            motionCalibrationFits: existingProfile.motionCalibrationFits,
            fineTuneMatrices: existingProfile.fineTuneMatrices,
            leftFirmnessCalibration: existingProfile.leftFirmnessCalibration,
            rightFirmnessCalibration: existingProfile.rightFirmnessCalibration
        )
        saveBedProfiles()
    }

    private func applyProfile(_ profile: BedProfile) {
        isApplyingProfile = true
        defer { isApplyingProfile = false }
        savedBedDisplayName = profile.displayName
        leftSideName = profile.leftSideName
        rightSideName = profile.rightSideName
        preferredUserSide = profile.preferredUserSide
        bedType = profile.bedType
        customPresets = profile.customPresets
        presetPositions = profile.presetPositions
        commandNotes = profile.commandNotes
    }

    private func loadCurrentProfile() {
        guard let key = currentProfileKey() else {
            applyProfile(BedProfile())
            updateCloudSyncModeText()
            return
        }

        if let profile = bedProfiles[key] {
            applyProfile(profile)
            updateCloudSyncModeText()
            return
        }

        let migratedProfile = legacyProfileFromUserDefaults() ?? BedProfile()
        bedProfiles[key] = migratedProfile
        saveBedProfiles()
        let profile = bedProfiles[key] ?? BedProfile()
        applyProfile(profile)
        updateCloudSyncModeText()
    }

    private func currentCloudLocator() -> CloudSettingsRecordLocator? {
        guard let key = currentProfileKey() else { return nil }
        return cloudRecordLocators[key]
    }

    private func persistCloudLocator(_ locator: CloudSettingsRecordLocator, for bedKey: String) {
        cloudRecordLocators[bedKey] = locator
        saveCloudRecordLocators()
        updateCloudSyncModeText()
    }

    private func updateCloudSyncModeText() {
        guard cloudSyncEnabled else {
            cloudSyncModeText = "Sync is off"
            return
        }

        guard let locator = currentCloudLocator() else {
            cloudSyncModeText = "Private iCloud only"
            return
        }

        switch locator.scope {
        case .privateDatabase:
            cloudSyncModeText = locator.shareRecordName == nil ? "Private iCloud only" : "Sharing enabled"
        case .sharedDatabase:
            cloudSyncModeText = "Shared from another Apple ID"
        }
    }

    var cloudSyncModeDetailText: String {
        guard cloudSyncEnabled else {
            return "Turn on iCloud sync to keep this bed's names, presets, learned tuning matrices, and calibration fits in iCloud."
        }

        guard let locator = currentCloudLocator() else {
            return "This iPhone is only using its private iCloud copy right now. If a shared invite was already accepted, the app will now also look for that shared bed automatically."
        }

        switch locator.scope {
        case .privateDatabase:
            if locator.shareRecordName == nil {
                return "This iPhone is syncing only with its own iCloud account."
            }
            return "This iPhone owns the shared bed profile and can invite another Apple ID to follow the same settings."
        case .sharedDatabase:
            return "Shared profile active. This iPhone is following a bed profile owned by another Apple ID, including names, custom presets, learned tuning matrices, and calibration fits."
        }
    }

    private func updateBedNavigationTitle() {
        guard connectingTitleTask == nil else { return }
        let trimmedName = storedBedDisplayName
        bedNavigationTitle = trimmedName.isEmpty ? "Sleep Controller" : trimmedName
    }

    private static func profileMAC(from key: String) -> String? {
        guard key.hasPrefix("mac:") else { return nil }
        return String(key.dropFirst(4))
    }

    private func adoptSharedBedIdentityIfNeeded(from bedKey: String) {
        guard savedBedMAC.isEmpty, let sharedMAC = Self.profileMAC(from: bedKey) else { return }
        savedBedMAC = sharedMAC
    }

    private static func cloudAccountStatusText(_ status: CKAccountStatus) -> String {
        switch status {
        case .available:
            return "Signed in"
        case .noAccount:
            return "No iCloud account"
        case .restricted:
            return "iCloud restricted"
        case .couldNotDetermine:
            return "Unable to verify iCloud"
        case .temporarilyUnavailable:
            return "iCloud temporarily unavailable"
        @unknown default:
            return "Unknown iCloud status"
        }
    }

    private static func cloudSyncTimestampText(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private func scheduleCloudSyncUpload() {
        guard cloudSyncEnabled, !isApplyingProfile, currentProfileKey() != nil else { return }

        cloudSyncTask?.cancel()
        cloudSyncTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.0))
            guard !Task.isCancelled else { return }
            await syncCurrentProfileToCloud(reason: "local change")
        }
    }

    private func startCloudRefreshLoop() {
        guard cloudSyncEnabled, appIsActive, currentProfileKey() != nil else { return }

        cloudRefreshTask?.cancel()
        cloudRefreshTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, self.cloudSyncEnabled, self.appIsActive, self.currentProfileKey() != nil else { break }
                _ = await self.loadProfileFromCloud(reason: "automatic refresh", allowMissingRemote: true, manual: false)
                _ = await self.loadSleepDataFromCloud(reason: "automatic refresh", allowMissingRemote: true)
                await self.refreshControlLeases(reason: "automatic refresh")
            }
        }
    }

    private func stopCloudRefreshLoop() {
        cloudRefreshTask?.cancel()
        cloudRefreshTask = nil
    }

    private func clearSharedSleepDataState() {
        sharedSleepData = nil
        sleepDataWindowCount = 0
        sleepNightSummaryCount = 0
        sleepDataLatestCaptureText = "None"
        sleepDataStatusText = cloudSyncEnabled ? "Waiting for processed sleep data" : "Sleep data sync is off"
        sleepDataDetailText = cloudSyncEnabled
            ? "Processed sleep summaries and signal windows will appear here after the first upload."
            : "Turn on iCloud sync to keep processed sleep data with this bed."
    }

    private func updateSharedSleepDataState(_ payload: SharedSleepDataPayload) {
        sharedSleepData = payload
        sleepDataWindowCount = payload.recentWindows.count
        sleepNightSummaryCount = payload.nightlySummaries.count
        sleepDataLatestCaptureText = payload.recentWindows.first.map { Self.cloudSyncTimestampText($0.capturedAt) } ?? "None"
        sleepDataStatusText = payload.recentWindows.isEmpty && payload.nightlySummaries.isEmpty
            ? "No processed sleep data saved yet"
            : "Processed sleep data synced"
        sleepDataDetailText = "\(payload.recentWindows.count) recent signal windows and \(payload.nightlySummaries.count) nightly summaries are stored for this bed."
    }

    @discardableResult
    private func loadSleepDataFromCloud(reason: String, allowMissingRemote: Bool) async -> Bool {
        guard cloudSyncEnabled else {
            clearSharedSleepDataState()
            return false
        }
        guard let key = currentProfileKey() else {
            if allowMissingRemote {
                clearSharedSleepDataState()
            }
            return false
        }

        do {
            guard let payload = try await cloudSyncStore.loadSleepData(for: key, locator: currentCloudLocator()) else {
                if !allowMissingRemote {
                    sleepDataStatusText = "No processed sleep data found"
                    sleepDataDetailText = "The shared bed exists in iCloud, but no processed sleep data has been uploaded yet."
                }
                return false
            }

            updateSharedSleepDataState(payload)
            log.info("Sleep data download succeeded (\(reason, privacy: .public))")
            return true
        } catch {
            sleepDataStatusText = "Sleep data sync unavailable"
            sleepDataDetailText = error.localizedDescription
            log.error("Sleep data download failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    @discardableResult
    private func saveSleepDataToCloud(_ payload: SharedSleepDataPayload, reason: String) async -> Bool {
        guard cloudSyncEnabled else { return false }

        do {
            let savedPayload = try await cloudSyncStore.saveSleepData(payload, locator: currentCloudLocator())
            updateSharedSleepDataState(savedPayload)
            log.info("Sleep data upload succeeded (\(reason, privacy: .public))")
            return true
        } catch {
            sleepDataStatusText = "Sleep data sync unavailable"
            sleepDataDetailText = error.localizedDescription
            log.error("Sleep data upload failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func saveCurrentSleepSnapshotToCloud() async {
        guard cloudSyncEnabled else {
            sleepDataStatusText = "Sleep data sync is off"
            sleepDataDetailText = "Turn on iCloud sync before saving processed sleep snapshots."
            return
        }
        guard let key = currentProfileKey() else {
            sleepDataStatusText = "Connect to a bed first"
            sleepDataDetailText = "The app needs a bed identity before it can store processed sleep data."
            return
        }

        let basePayload = sharedSleepData ?? SharedSleepDataPayload(
            bedKey: key,
            updatedAt: Date(),
            updatedBy: UIDevice.current.name,
            nightlySummaries: [],
            recentWindows: []
        )

        var updatedPayload = basePayload
        updatedPayload.updatedAt = Date()
        updatedPayload.updatedBy = UIDevice.current.name
        updatedPayload.recentWindows.insert(
            SharedSleepDataWindow(
                capturedAt: Date(),
                updatedBy: UIDevice.current.name,
                leftPresent: bedStatus.leftPresent,
                rightPresent: bedStatus.rightPresent,
                leftFirmness: bedStatus.leftFirmness,
                rightFirmness: bedStatus.rightFirmness,
                leftHeadPosition: bedStatus.leftHeadPosition,
                rightHeadPosition: bedStatus.rightHeadPosition,
                leftFootPosition: bedStatus.leftFootPosition,
                rightFootPosition: bedStatus.rightFootPosition,
                notes: "Manual processed snapshot"
            ),
            at: 0
        )
        updatedPayload.recentWindows = Array(updatedPayload.recentWindows.prefix(60))

        _ = await saveSleepDataToCloud(updatedPayload, reason: "manual snapshot")
    }

    private func leaseOwnedByCurrentDevice(_ lease: SharedControlLeasePayload) -> Bool {
        lease.ownerDeviceID == sharedControlDeviceID
    }

    private func controlScopesConflict(_ left: SharedControlScope, _ right: SharedControlScope) -> Bool {
        if left == right {
            return true
        }

        guard left.isFoundationScope, right.isFoundationScope else {
            return false
        }

        return left == .sharedFoundation || right == .sharedFoundation
    }

    private func blockingControlLease(for scopes: [SharedControlScope]) -> SharedControlLeasePayload? {
        activeControlLeases.values
            .filter { $0.expiresAt > Date() && !leaseOwnedByCurrentDevice($0) }
            .sorted { $0.expiresAt < $1.expiresAt }
            .first { lease in
                scopes.contains { controlScopesConflict(lease.scope, $0) }
            }
    }

    private func clearControlCoordinationState() {
        activeControlLeases.removeAll()
        heldControlScopes.removeAll()
        controlLeaseRefreshTask?.cancel()
        controlLeaseRefreshTask = nil
        controlCoordinationStatusText = cloudSyncEnabled ? "No active shared control session" : "Shared control coordination is off"
        controlCoordinationDetailText = cloudSyncEnabled
            ? "If another phone moves the bed, the app will show which controls are temporarily reserved."
            : "Turn on iCloud sync to coordinate shared-bed controls across phones."
    }

    private func updateControlCoordinationText() {
        let now = Date()
        activeControlLeases = activeControlLeases.filter { $0.value.expiresAt > now }

        if let remoteLease = activeControlLeases.values
            .filter({ !leaseOwnedByCurrentDevice($0) })
            .sorted(by: { $0.expiresAt < $1.expiresAt })
            .first {
            controlCoordinationStatusText = "\(remoteLease.holderName) is using \(remoteLease.scope.displayName)"
            controlCoordinationDetailText = "\(remoteLease.reason). These controls stay reserved until the move finishes or the lease expires."
            return
        }

        if let ownedScope = heldControlScopes.sorted(by: { $0.displayName < $1.displayName }).first,
           let ownedLease = activeControlLeases[ownedScope] {
            controlCoordinationStatusText = "This iPhone is controlling \(ownedScope.displayName)"
            controlCoordinationDetailText = "Other phones will see \(ownedLease.scope.displayName.lowercased()) as temporarily reserved while \(ownedLease.reason.lowercased())."
            return
        }

        controlCoordinationStatusText = cloudSyncEnabled ? "No active shared control session" : "Shared control coordination is off"
        controlCoordinationDetailText = cloudSyncEnabled
            ? "If another phone moves the bed, the app will show which controls are temporarily reserved."
            : "Turn on iCloud sync to coordinate shared-bed controls across phones."
    }

    private func refreshControlLeases(reason: String) async {
        guard cloudSyncEnabled, let key = currentProfileKey() else {
            clearControlCoordinationState()
            return
        }

        do {
            let fetchedLeases = try await cloudSyncStore.fetchControlLeases(for: key, locator: currentCloudLocator())
            activeControlLeases = Dictionary(uniqueKeysWithValues: fetchedLeases.map { ($0.scope, $0) })
            updateControlCoordinationText()
            log.info("Shared control lease refresh succeeded (\(reason, privacy: .public))")
        } catch {
            controlCoordinationStatusText = "Shared control coordination unavailable"
            controlCoordinationDetailText = error.localizedDescription
            log.error("Shared control lease refresh failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startControlLeaseRefreshLoopIfNeeded() {
        guard controlLeaseRefreshTask == nil, !heldControlScopes.isEmpty else { return }

        controlLeaseRefreshTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled, !self.heldControlScopes.isEmpty else { break }
                await self.refreshOwnedControlLeases()
            }
            self.controlLeaseRefreshTask = nil
        }
    }

    private func stopControlLeaseRefreshLoopIfNeeded() {
        guard heldControlScopes.isEmpty else { return }
        controlLeaseRefreshTask?.cancel()
        controlLeaseRefreshTask = nil
    }

    private func refreshOwnedControlLeases() async {
        guard cloudSyncEnabled, let key = currentProfileKey() else { return }

        for scope in heldControlScopes.sorted(by: { $0.rawValue < $1.rawValue }) {
            let existingReason = activeControlLeases[scope]?.reason ?? "updating the bed"
            let lease = SharedControlLeasePayload(
                bedKey: key,
                scope: scope,
                holderName: UIDevice.current.name,
                ownerDeviceID: sharedControlDeviceID,
                reason: existingReason,
                acquiredAt: Date(),
                expiresAt: Date().addingTimeInterval(18)
            )

            do {
                let result = try await cloudSyncStore.acquireControlLease(lease, locator: currentCloudLocator())
                if case .acquired(let savedLease) = result {
                    activeControlLeases[scope] = savedLease
                }
            } catch {
                log.error("Shared control lease refresh failed for \(scope.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        updateControlCoordinationText()
    }

    private func acquireControlScopes(_ scopes: [SharedControlScope], trigger: String, retainAfterSuccess: Bool = false) async -> [SharedControlScope]? {
        guard cloudSyncEnabled, let key = currentProfileKey() else {
            return []
        }

        await refreshControlLeases(reason: "before \(trigger)")

        let requestedScopes = scopes.filter { requestedScope in
            !heldControlScopes.contains(where: { controlScopesConflict($0, requestedScope) })
        }

        if let blockingLease = blockingControlLease(for: requestedScopes) {
            controlCoordinationStatusText = "\(blockingLease.holderName) is using \(blockingLease.scope.displayName)"
            controlCoordinationDetailText = "Wait until \(blockingLease.reason.lowercased()) finishes or the reservation expires."
            return nil
        }

        var newlyAcquiredScopes: [SharedControlScope] = []

        for scope in requestedScopes {
            let lease = SharedControlLeasePayload(
                bedKey: key,
                scope: scope,
                holderName: UIDevice.current.name,
                ownerDeviceID: sharedControlDeviceID,
                reason: trigger,
                acquiredAt: Date(),
                expiresAt: Date().addingTimeInterval(18)
            )

            do {
                let result = try await cloudSyncStore.acquireControlLease(lease, locator: currentCloudLocator())
                switch result {
                case .acquired(let savedLease):
                    activeControlLeases[scope] = savedLease
                    newlyAcquiredScopes.append(scope)
                case .blocked(let blockingLease):
                    activeControlLeases[blockingLease.scope] = blockingLease
                    updateControlCoordinationText()
                    if !newlyAcquiredScopes.isEmpty {
                        await releaseControlScopes(newlyAcquiredScopes, reason: "rollback")
                    }
                    return nil
                }
            } catch {
                controlCoordinationStatusText = "Shared control coordination unavailable"
                controlCoordinationDetailText = "\(error.localizedDescription). Bed control will continue without remote locking until sync returns."
                log.error("Shared control lease acquisition failed for \(scope.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return []
            }
        }

        if retainAfterSuccess {
            heldControlScopes.formUnion(newlyAcquiredScopes)
            startControlLeaseRefreshLoopIfNeeded()
        }

        updateControlCoordinationText()
        return newlyAcquiredScopes
    }

    private func releaseControlScopes(_ scopes: [SharedControlScope], reason: String) async {
        guard !scopes.isEmpty else { return }

        let scopesToRelease = Array(Set(scopes))
        let currentLocator = currentCloudLocator()
        let currentKey = currentProfileKey()

        heldControlScopes.subtract(scopesToRelease)
        stopControlLeaseRefreshLoopIfNeeded()

        guard cloudSyncEnabled, let currentKey else {
            scopesToRelease.forEach { activeControlLeases.removeValue(forKey: $0) }
            updateControlCoordinationText()
            return
        }

        for scope in scopesToRelease {
            do {
                try await cloudSyncStore.releaseControlLease(
                    for: currentKey,
                    scope: scope,
                    locator: currentLocator,
                    ownerDeviceID: sharedControlDeviceID
                )
                activeControlLeases.removeValue(forKey: scope)
            } catch {
                log.error("Shared control lease release failed for \(scope.rawValue, privacy: .public) during \(reason, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        updateControlCoordinationText()
    }

    private func performCoordinatedControl(scopes: [SharedControlScope], trigger: String, operation: () async -> Void) async {
        guard let newlyAcquiredScopes = await acquireControlScopes(scopes, trigger: trigger) else {
            return
        }

        await operation()
        await releaseControlScopes(newlyAcquiredScopes, reason: trigger)
    }

    private func customPresetControlScopes(_ preset: CustomPreset) -> [SharedControlScope] {
        var scopes: [SharedControlScope] = []

        if preset.appliesLeft {
            scopes.append(.leftAir)
        }
        if preset.appliesRight {
            scopes.append(.rightAir)
        }

        if preset.appliesLeft || preset.appliesRight {
            if bedType == .splitKing {
                if preset.appliesLeft {
                    scopes.append(.leftFoundation)
                }
                if preset.appliesRight {
                    scopes.append(.rightFoundation)
                }
                if preset.appliesLeft && preset.appliesRight {
                    scopes.append(.sharedFoundation)
                }
            } else if bedType.usesSplitHeadLayout {
                if preset.appliesLeft && preset.appliesRight {
                    scopes.append(.sharedFoundation)
                } else if preset.appliesLeft {
                    scopes.append(.leftFoundation)
                } else if preset.appliesRight {
                    scopes.append(.rightFoundation)
                }
            } else {
                scopes.append(.sharedFoundation)
            }
        }

        return Array(Set(scopes))
    }

    private func customPresetControlScopes(_ preset: CustomPreset, side: BedSide) -> [SharedControlScope] {
        var scopes: [SharedControlScope] = [airControlScope(for: side)]

        if bedType == .splitKing {
            scopes.append(foundationControlScope(for: side))
        } else if bedType.usesSplitHeadLayout {
            scopes.append(foundationControlScope(for: side))
        }

        _ = preset
        return Array(Set(scopes))
    }

    private func builtInPresetControlScopes(_ preset: BedPreset, side: BedSide?) -> [SharedControlScope] {
        if let side, bedType.usesSplitHeadLayout {
            return [foundationControlScope(for: side)]
        }
        if bedType == .standard {
            return [.sharedFoundation]
        }
        if let side, !preset.isWholeBed {
            return [foundationControlScope(for: side)]
        }
        return [.sharedFoundation]
    }

    private func currentSharedProfilePayload() -> SharedBedProfilePayload? {
        guard let key = currentProfileKey() else { return nil }
        let profile = bedProfiles[key] ?? profileSeed(for: key)
        return SharedBedProfilePayload(
            bedKey: key,
            updatedAt: Date(),
            updatedBy: UIDevice.current.name,
            profile: profile
        )
    }

    private func applyRemoteSharedProfile(_ payload: SharedBedProfilePayload, locator: CloudSettingsRecordLocator? = nil) {
        adoptSharedBedIdentityIfNeeded(from: payload.bedKey)
        let currentKey = currentProfileKey()

        bedProfiles[payload.bedKey] = payload.profile
        if let locator {
            persistCloudLocator(locator, for: payload.bedKey)
            if let currentKey, currentKey != payload.bedKey {
                cloudRecordLocators[currentKey] = locator
                saveCloudRecordLocators()
            }
        }

        if let currentKey, currentKey != payload.bedKey {
            bedProfiles[currentKey] = payload.profile
        }

        saveBedProfiles(scheduleCloudSync: false)

        if currentKey != nil || savedBedMAC == Self.profileMAC(from: payload.bedKey) {
            applyProfile(payload.profile)
        }

        cloudSyncLastSyncText = Self.cloudSyncTimestampText(payload.updatedAt)
        cloudSyncLastWriter = payload.updatedBy
        cloudSyncErrorText = ""
        updateCloudSyncModeText()
    }

    private func syncCurrentProfileToCloud(reason: String) async {
        guard cloudSyncEnabled else { return }

        let status = await cloudSyncStore.accountStatus()
        cloudSyncAccountStatusText = Self.cloudAccountStatusText(status)
        guard status == .available else {
            cloudSyncErrorText = "iCloud is not available for sync on this device"
            return
        }
        guard let payload = currentSharedProfilePayload() else {
            cloudSyncErrorText = "Connect to a bed before syncing settings"
            return
        }

        isCloudSyncing = true
        defer { isCloudSyncing = false }

        do {
            let (savedPayload, locator) = try await cloudSyncStore.saveProfile(payload, locator: currentCloudLocator())
            persistCloudLocator(locator, for: payload.bedKey)
            cloudSyncLastSyncText = Self.cloudSyncTimestampText(savedPayload.updatedAt)
            cloudSyncLastWriter = savedPayload.updatedBy
            cloudSyncErrorText = ""
            log.info("iCloud sync upload succeeded (\(reason, privacy: .public))")
        } catch {
            cloudSyncErrorText = error.localizedDescription
            log.error("iCloud sync upload failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    @discardableResult
    private func loadProfileFromCloud(reason: String, allowMissingRemote: Bool, manual: Bool) async -> Bool {
        guard cloudSyncEnabled else { return false }

        let status = await cloudSyncStore.accountStatus()
        cloudSyncAccountStatusText = Self.cloudAccountStatusText(status)
        guard status == .available else {
            if manual {
                cloudSyncErrorText = "iCloud is not available for sync on this device"
            }
            return false
        }
        guard let key = currentProfileKey() else {
            if manual {
                cloudSyncErrorText = "Connect to a bed before downloading settings"
            }
            return false
        }

        isCloudSyncing = true
        defer { isCloudSyncing = false }

        do {
            guard let (payload, locator) = try await cloudSyncStore.loadProfile(for: key, locator: currentCloudLocator()) else {
                if let (sharedPayload, sharedLocator) = try await cloudSyncStore.discoverAcceptedSharedProfile(preferredBedKey: key) {
                    applyRemoteSharedProfile(sharedPayload, locator: sharedLocator)
                    log.info("iCloud sync restored accepted shared profile (\(reason, privacy: .public))")
                    return true
                }

                if !allowMissingRemote || manual {
                    cloudSyncLastSyncText = "No iCloud copy found"
                }
                return false
            }

            applyRemoteSharedProfile(payload, locator: locator)
            log.info("iCloud sync download succeeded (\(reason, privacy: .public))")
            return true
        } catch {
            cloudSyncErrorText = error.localizedDescription
            log.error("iCloud sync download failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Commands

    func commandNoteText(for commandID: String, fallback: String) -> String {
        let trimmed = commandNotes[commandID]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? fallback : trimmed
    }

    func saveCommandNote(_ text: String, for commandID: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = commandNotes
        if trimmed.isEmpty {
            updated.removeValue(forKey: commandID)
        } else {
            updated[commandID] = trimmed
        }
        commandNotes = updated
    }

    func sendKnownCommand(label: String, expectsResponse: Bool, frameBuilder: (UInt16) -> Data) async -> String {
        guard await ensureConnectionReady(trigger: "send \(label)", showConnectingTitle: true) else {
            return "Not connected"
        }
        guard connectionState == .connected else { return "Not connected" }
        let frame = frameBuilder(bedAddress)

        if expectsResponse {
            let responses = await sendAndWait(frame, timeout: 2.0)
            if let first = responses.first {
                let hex = first.map { String(format: "%02x", $0) }.joined(separator: " ")
                return "\(label): \(responses.count) response(s), first=\(hex)"
            }
            return "\(label): sent, no response"
        }

        guard let rx = rxCharacteristic, let peripheral = connectedPeripheral else {
            return "Not connected"
        }
        writeFragmented(frame, to: rx, on: peripheral)
        return "\(label): sent"
    }

    func refreshStatus() async {
        guard await ensureConnectionReady(trigger: "refresh status", showConnectingTitle: true) else { return }
        await refreshStatusIfConnected()
    }

    private func refreshStatusIfConnected() async {
        guard connectionState == .connected else { return }
        lastPositionDebug = "Refresh: \(Date().formatted(date: .omitted, time: .standard))"
        await readPumpStatus()
        await readFoundationPositions()
    }

    private func startPeriodicRefresh() {
        guard refreshSuspensionCount == 0 else { return }
        refreshTask?.cancel()
        refreshTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(appIsActive ? 8 : 30))
                guard !Task.isCancelled, connectionState == .connected else { break }
                await refreshStatusIfConnected()
            }
        }
        if cloudSyncEnabled {
            startCloudRefreshLoop()
        }
    }

    private func suspendRefresh() {
        refreshSuspensionCount += 1
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func resumeRefreshIfNeeded() {
        if refreshSuspensionCount > 0 {
            refreshSuspensionCount -= 1
        }
        guard refreshSuspensionCount == 0, connectionState == .connected else { return }
        startPeriodicRefresh()
    }

    func setFirmness(side: BedSide, value: Int) async {
        await performCoordinatedControl(
            scopes: [airControlScope(for: side)],
            trigger: "changing the \(side.name.lowercased()) Sleep Number"
        ) {
            await self.setFirmnessUnlocked(side: side, value: value)
        }
    }

    private func setFirmnessUnlocked(side: BedSide, value: Int) async {
        guard await ensureConnectionReady(trigger: "set firmness", showConnectingTitle: true) else { return }
        guard connectionState == .connected else { return }
        suspendRefresh()
        defer { resumeRefreshIfNeeded() }
        let clamped = UInt8(max(5, min(100, value)))

        // Force idle first
        _ = await sendAndWait(MCRFrame.forceIdle(bedAddr: bedAddress), timeout: 2.0)
        // Set firmness
        _ = await sendAndWait(
            MCRFrame.setFirmness(bedAddr: bedAddress, side: side.mcrValue, value: clamped),
            timeout: 5.0
        )

        // Optimistic update
        if side == .left {
            bedStatus.leftFirmness = Int(clamped)
        } else {
            bedStatus.rightFirmness = Int(clamped)
        }
        recentFirmnessSamples[side] = []
        firmnessCandidateBySide[side] = nil
        firmnessCandidateCountBySide[side] = 0
        updateFirmnessCalibration(for: side) { calibration in
            calibration.lastRequested = Int(clamped)
        }
    }

    func setFirmnessBoth(left: Int, right: Int) async {
        await performCoordinatedControl(
            scopes: [airControlScope(for: .left), airControlScope(for: .right)],
            trigger: "changing both Sleep Numbers"
        ) {
            for side in self.preferredSideOrder() {
                guard !Task.isCancelled else { return }
                await self.setFirmnessUnlocked(side: side, value: side == .left ? left : right)
            }
        }
    }

    func setPositionBoth(leftHead: Int, leftFoot: Int, rightHead: Int, rightFoot: Int) async {
        await performCoordinatedControl(scopes: [.sharedFoundation], trigger: "changing shared bed position") {
            await self.setPositionBothUnlocked(leftHead: leftHead, leftFoot: leftFoot, rightHead: rightHead, rightFoot: rightFoot)
        }
    }

    private func setPositionBothUnlocked(leftHead: Int, leftFoot: Int, rightHead: Int, rightFoot: Int) async {
        guard await ensureConnectionReady(trigger: "set bed position", showConnectingTitle: true) else { return }
        guard await ensureFoundationControlsAvailable(trigger: "changing bed position") else { return }
        suspendRefresh()
        isMoving = true
        defer {
            isMoving = false
            clearActiveMotion()
            resumeRefreshIfNeeded()
        }

        if !bedType.usesSplitHeadLayout {
            let sharedHeadTarget = max(0, min(100, max(leftHead, rightHead)))
            let sharedFootTarget = max(0, min(100, max(leftFoot, rightFoot)))

            guard !Task.isCancelled else { return }
            await moveHeadClosedLoop(side: .left, targetPercent: sharedHeadTarget, maxBursts: 3)
            guard !Task.isCancelled else { return }
            await moveSharedFootClosedLoop(targetPercent: sharedFootTarget, maxBursts: 3)
            return
        }

        // Split-head: move each axis sequentially with forceIdle between each.
        for side in preferredSideOrder() {
            guard !Task.isCancelled else { return }
            let targetPercent = side == .left ? leftHead : rightHead
            await moveHeadClosedLoop(side: side, targetPercent: targetPercent, maxBursts: 3)
        }
        guard !Task.isCancelled else { return }
        await moveSharedFootClosedLoop(targetPercent: max(leftFoot, rightFoot), maxBursts: 3)
    }

    enum NudgeDirection { case up, down }

    // Track active nudge for cross-talk restoration on stop
    private var nudgeSide: BedSide?
    private var nudgeSavedPositions: [UInt8] = []

    /// Start continuous head movement. Sends func 25 (motor start) + func 17 (direction)
    /// then polls with func 18 every ~1s as keepalive (matching SIQ app Trace 3 pattern).
    /// Call stopNudge to stop.
    func startNudge(side: BedSide, direction: NudgeDirection) async {
        guard await ensureConnectionReady(trigger: "start head nudge", showConnectingTitle: true) else { return }
        guard await ensureFoundationControlsAvailable(trigger: "moving the head") else { return }
        guard await acquireControlScopes(
            [foundationControlScope(for: side)],
            trigger: "moving the \(side.name.lowercased()) head",
            retainAfterSuccess: true
        ) != nil else { return }
        let targetHead: UInt8 = direction == .up ? 0x64 : 0x00
        let statusIndex = side == .left ? 1 : 2
        await startFoundationNudge(
            mcrSide: side.mcrValue,
            targetFrame: MCRFrame.setPositionTarget(bedAddr: bedAddress, side: side.mcrValue, head: targetHead)
        ) { before, after in
            before.count > statusIndex && after.count > statusIndex && before[statusIndex] != after[statusIndex]
        }
    }

    /// Start continuous shared foot movement using the trace-backed func 17 payload from SN_Trace5.
    func startFootNudge(direction: NudgeDirection) async {
        await startFootNudge(side: .left, direction: direction)
    }

    func startFootNudge(side: BedSide, direction: NudgeDirection) async {
        guard await ensureConnectionReady(trigger: "start foot nudge", showConnectingTitle: true) else { return }
        guard await ensureFoundationControlsAvailable(trigger: "moving the foot") else { return }
        let requiredScope: SharedControlScope = bedType == .splitKing ? foundationControlScope(for: side) : .sharedFoundation
        guard await acquireControlScopes(
            [requiredScope],
            trigger: "moving the foot section",
            retainAfterSuccess: true
        ) != nil else { return }
        let targetFoot: UInt8 = direction == .up ? 0x64 : 0x00
        let mcrSide: UInt8 = bedType == .splitKing ? side.mcrValue : MCR.sideLeft
        await startFoundationNudge(
            mcrSide: mcrSide,
            targetFrame: MCRFrame.setFootTarget(bedAddr: bedAddress, side: mcrSide, foot: targetFoot)
        ) { before, after in
            before.count >= 5 && after.count >= 5 &&
            (before[3] != after[3] || before[4] != after[4])
        }
    }

    /// Experimental dual-head movement using only known-good per-side commands and alternating keepalives.
    func startDualHeadExperiment(direction: NudgeDirection) async {
        guard await ensureConnectionReady(trigger: "dual head experiment", showConnectingTitle: true) else { return }
        guard await ensureFoundationControlsAvailable(trigger: "running the dual-head experiment") else { return }
        guard await acquireControlScopes(
            [.sharedFoundation],
            trigger: "running the dual-head experiment",
            retainAfterSuccess: true
        ) != nil else { return }
        guard connectionState == .connected else { return }
        isMoving = true

        nudgeTask?.cancel()
        refreshTask?.cancel()

        let bedAddr = bedAddress
        let leftHeadSide = BedSide.right.mcrValue   // physical left
        let rightHeadSide = BedSide.left.mcrValue   // physical right
        let targetHead: UInt8 = direction == .up ? 0x64 : 0x00

        nudgeTask = Task {
            guard let rx = self.rxCharacteristic, let peripheral = self.connectedPeripheral else {
                self.isMoving = false
                return
            }

            let initialFrames: [(label: String, frame: Data)] = [
                ("right motor", MCRFrame.motorStart(bedAddr: bedAddr, side: rightHeadSide)),
                ("left motor", MCRFrame.motorStart(bedAddr: bedAddr, side: leftHeadSide)),
                ("right target", MCRFrame.setPositionTarget(bedAddr: bedAddr, side: rightHeadSide, head: targetHead)),
                ("left target", MCRFrame.setPositionTarget(bedAddr: bedAddr, side: leftHeadSide, head: targetHead)),
            ]

            for (label, frame) in initialFrames {
                guard !Task.isCancelled else { return }
                self.writeFragmented(frame, to: rx, on: peripheral)
                log.info("DUAL experiment sent \(label)")
                try? await Task.sleep(for: .milliseconds(80))
            }

            for i in 0..<24 {
                guard !Task.isCancelled else { break }
                let rightPoll = await self.sendAndWait(
                    MCRFrame.foundationStatusKeepalive(bedAddr: bedAddr, side: rightHeadSide),
                    timeout: 1.5
                )
                log.info("DUAL experiment right poll \(i): \(rightPoll.count) responses")

                guard !Task.isCancelled else { break }
                if let payload = self.extractFoundationStatusPayload(from: rightPoll), payload.count >= 5 {
                    self.applyFoundationStatusPayload(payload)
                }
                try? await Task.sleep(for: .milliseconds(150))

                let leftPoll = await self.sendAndWait(
                    MCRFrame.foundationStatusKeepalive(bedAddr: bedAddr, side: leftHeadSide),
                    timeout: 1.5
                )
                log.info("DUAL experiment left poll \(i): \(leftPoll.count) responses")

                guard !Task.isCancelled else { break }
                if let payload = self.extractFoundationStatusPayload(from: leftPoll), payload.count >= 5 {
                    self.applyFoundationStatusPayload(payload)
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            log.info("dual head experiment finished")
            await self.releaseControlScopes([.sharedFoundation], reason: "dual head experiment finished")
            self.isMoving = false
        }
    }

    private func startFoundationNudge(
        mcrSide: UInt8,
        targetFrame: Data,
        movementDetected: (([UInt8], [UInt8]) -> Bool)? = nil
    ) async {
        guard connectionState == .connected else { return }
        isMoving = true
        nudgeSide = BedSide.allCases.first(where: { $0.mcrValue == mcrSide })
        nudgeSessionID += 1
        let sessionID = nudgeSessionID

        // Cancel any existing nudge and periodic refresh (avoid sendAndWait conflicts)
        nudgeTask?.cancel()
        cancelPendingNotifyRequest()
        refreshTask?.cancel()
        refreshTask = nil
        startManualHoldWatchdog(sessionID: sessionID)

        nudgeTask = Task {
            let baselinePayload = movementDetected == nil ? [] : await self.readFunc18Payload()
            await self.sendFoundationStartSequence(mcrSide: mcrSide, targetFrame: targetFrame)
            let started = !Task.isCancelled
            guard started else {
                self.isMoving = false
                return
            }

            var hasRetriedStart = false
            var lastPayload = baselinePayload

            // Step 3: Poll with the app-style func 18 keepalive frame every ~1s.
            for i in 0..<30 {
                guard !Task.isCancelled else { break }
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { break }
                guard self.nudgeSessionID == sessionID else { break }
                if let payload = await self.pollFoundationStatus(side: mcrSide, timeout: 2.0) {
                    log.info("NUDGE poll \(i): payload=\(payload.count) bytes")
                    if let movementDetected,
                       !hasRetriedStart,
                       !lastPayload.isEmpty,
                       !movementDetected(lastPayload, payload) {
                        log.warning("NUDGE no movement seen after first keepalive; resending start sequence once")
                        await self.sendFoundationStartSequence(mcrSide: mcrSide, targetFrame: targetFrame)
                        hasRetriedStart = true
                    }
                    lastPayload = payload
                } else {
                    log.warning("NUDGE poll \(i): no payload")
                }
            }
            log.info("nudge loop finished")
        }
    }

    private func sendFoundationStartSequence(mcrSide: UInt8, targetFrame: Data) async {
        let motorResp = await sendAndWait(MCRFrame.motorStart(bedAddr: bedAddress, side: mcrSide), timeout: 2.0)
        log.info("FOUNDATION motor start: \(motorResp.count) responses")

        guard !Task.isCancelled else { return }

        let targetResp = await sendAndWait(targetFrame, timeout: 2.0)
        log.info("FOUNDATION set target: \(targetResp.count) responses")
        for data in targetResp {
            log.info("  target resp: \(data.map { String(format: "%02x", $0) }.joined(separator: " "))")
        }
    }

    private func beginFoundationMotion(
        mcrSide: UInt8,
        targetFrame: Data,
        movementDetected: (([UInt8], [UInt8]) -> Bool)? = nil
    ) async -> Bool {
        refreshTask?.cancel()
        refreshTask = nil
        await sendFoundationStartSequence(mcrSide: mcrSide, targetFrame: targetFrame)
        return !Task.isCancelled
    }

    private func attemptFoundationMotionRecovery(
        attempt: Int,
        maxAttempts: Int,
        title: String,
        mcrSide: UInt8,
        targetFrame: Data,
        movementDetected: @escaping ([UInt8], [UInt8]) -> Bool
    ) async -> Bool {
        guard attempt <= maxAttempts else { return false }

        log.warning("FOUNDATION motion stalled during \(title, privacy: .public); reissuing start sequence \(attempt)/\(maxAttempts)")
        activeMotionDetail = "Motion stalled. Reissuing command..."
        let restarted = await beginFoundationMotion(
            mcrSide: mcrSide,
            targetFrame: targetFrame,
            movementDetected: movementDetected
        )
        if restarted {
            lastControlInteractionAt = Date()
        }
        return restarted
    }

    private func pollFoundationStatus(side: UInt8, timeout: TimeInterval = 1.5) async -> [UInt8]? {
        let poll = await sendAndWait(MCRFrame.foundationStatusKeepalive(bedAddr: bedAddress, side: side), timeout: timeout)
        if let payload = extractFoundationStatusPayload(from: poll), payload.count >= 5 {
            applyFoundationStatusPayload(payload)
            return payload
        }
        return nil
    }

    private func forceIdle(settle: Bool) async {
        guard let rx = rxCharacteristic, let peripheral = connectedPeripheral else { return }
        let idleFrame = MCRFrame.foundationForceIdle(bedAddr: bedAddress)
        writeFragmented(idleFrame, to: rx, on: peripheral)
        if settle {
            try? await Task.sleep(for: .seconds(0.35))
        }
    }

    private func correctHeadPositionIfNeeded(side: BedSide, targetPercent: Int) async {
        let calibrationAxis: MotionCalibrationAxis = side == .right ? .leftHead : .rightHead
        if await applyFineTunePulseIfAvailable(axis: calibrationAxis, targetPercent: targetPercent) {
            return
        }
        await moveHeadClosedLoop(side: side, targetPercent: targetPercent, maxBursts: 2)
    }

    private func correctSharedFootPositionIfNeeded(targetPercent: Int) async {
        if await applyFineTunePulseIfAvailable(axis: .sharedFoot, targetPercent: targetPercent) {
            return
        }
        await moveSharedFootClosedLoop(targetPercent: targetPercent, maxBursts: 3)
    }

    /// Move head to target using smooth continuous motion matching the nudge button cadence.
    /// Sends motor start + target once, then polls with keepalive at ~800ms intervals (same timing
    /// as the manual hold buttons) until the target position is reached. No burst/restart pattern.
    private func moveHeadClosedLoop(side: BedSide, targetPercent: Int, maxBursts: Int) async {
        let clampedTarget = max(0, min(100, targetPercent))
        let motionTitle = "Moving \(displayName(for: side)) Head"

        let startingPercent = currentHeadPercent(for: side)
        let delta = clampedTarget - startingPercent
        guard abs(delta) > 2 else { return }
        updateActiveMotion(title: motionTitle, start: startingPercent, current: startingPercent, target: clampedTarget)

        let direction: NudgeDirection = delta > 0 ? .up : .down
        let expectedRate = learnedRate(for: .head, direction: direction, defaultRate: 3.0)
        let leadDistance = stopLeadDistance(for: .head, direction: direction, expectedRate: expectedRate, defaultLead: 0.35)
        let targetHead: UInt8 = direction == .up ? 0x64 : 0x00
        let targetFrame = MCRFrame.setPositionTarget(bedAddr: bedAddress, side: side.mcrValue, head: targetHead)
        let movementStart = Date()

        // Match nudge exactly: cancel pending BLE state, stop refresh, send start sequence
        cancelPendingNotifyRequest()
        refreshTask?.cancel()
        refreshTask = nil
        await sendFoundationStartSequence(mcrSide: side.mcrValue, targetFrame: targetFrame)

        var lastPercent = startingPercent
        var lastMovementAt = Date()
        var hasRetriedStart = false

        // Poll with keepalive at nudge-matched cadence (~800ms sleep, 2.0s timeout)
        for i in 0..<45 {
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return
            }

            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return
            }

            if let _ = await pollFoundationStatus(side: side.mcrValue, timeout: 2.0) {
                let currentPercent = currentHeadPercent(for: side)
                updateActiveMotion(title: motionTitle, start: startingPercent, current: currentPercent, target: clampedTarget)
                lastPositionDebug = "auto-head side=\(side.rawValue) current=\(currentPercent)% target=\(clampedTarget)%"

                // Target reached
                if abs(clampedTarget - currentPercent) <= 2 { break }
                if direction == .up, currentPercent >= clampedTarget { break }
                if direction == .down, currentPercent <= clampedTarget { break }
                if currentPercent != startingPercent, Double(abs(clampedTarget - currentPercent)) <= leadDistance { break }

                // No movement after 2 polls — motor may not have started
                if !hasRetriedStart, i >= 1, currentPercent == startingPercent {
                    log.warning("HEAD auto-move poll \(i): no movement; resending start sequence")
                    await sendFoundationStartSequence(mcrSide: side.mcrValue, targetFrame: targetFrame)
                    hasRetriedStart = true
                }

                if currentPercent != lastPercent {
                    lastMovementAt = Date()
                }
                lastPercent = currentPercent
            }

            // Stall detection: 1.5s no movement → restart motor quickly
            // The bed auto-stops ~2.7s after a start that follows forceIdle;
            // 1.5s detects this within one poll cycle of the motor stopping.
            if Date().timeIntervalSince(lastMovementAt) > 1.5 {
                if abs(clampedTarget - lastPercent) > 2 {
                    await sendFoundationStartSequence(mcrSide: side.mcrValue, targetFrame: targetFrame)
                    lastMovementAt = Date()
                    continue
                }
                break
            }
        }

        // Fire-and-forget forceIdle (no settle) — matches the smooth stopNudge pattern.
        // Blocking here caused ~500ms dead time that triggered the bed's auto-stop on the next axis.
        await forceIdle(settle: false)

        let endingPercent = currentHeadPercent(for: side)
        let moved = abs(endingPercent - startingPercent)
        let duration = max(Date().timeIntervalSince(movementStart), 0.15)
        if moved > 0 {
            updateLearnedRate(for: .head, direction: direction, observedRate: Double(moved) / duration)
            updateStopLeadTime(
                for: .head,
                direction: direction,
                expectedRate: expectedRate,
                targetPercent: clampedTarget,
                endingPercent: endingPercent,
                defaultLead: 0.35
            )
        }
    }

    /// Move shared foot to target using smooth continuous motion matching the nudge button cadence.
    /// Single start sequence, then polls with keepalive at ~800ms intervals until target reached.
    private func moveSharedFootClosedLoop(targetPercent: Int, maxBursts: Int) async {
        let clampedTarget = max(0, min(100, targetPercent))
        let motionTitle = "Moving Shared Foot"

        let startingFoot = currentSharedFootPercent(toward: clampedTarget)
        let delta = clampedTarget - startingFoot
        guard abs(delta) > 2 else { return }
        updateActiveMotion(title: motionTitle, start: startingFoot, current: startingFoot, target: clampedTarget)

        let direction: NudgeDirection = delta > 0 ? .up : .down
        let expectedRate = learnedRate(for: .foot, direction: direction, defaultRate: 4.0)
        let leadDistance = stopLeadDistance(for: .foot, direction: direction, expectedRate: expectedRate, defaultLead: 0.9)
        let targetFoot: UInt8 = direction == .up ? 0x64 : 0x00
        let targetFrame = MCRFrame.setFootTarget(bedAddr: bedAddress, side: MCR.sideLeft, foot: targetFoot)
        let movementStart = Date()

        // Match nudge exactly: cancel pending BLE state, stop refresh, send start sequence
        cancelPendingNotifyRequest()
        refreshTask?.cancel()
        refreshTask = nil
        await sendFoundationStartSequence(mcrSide: MCR.sideLeft, targetFrame: targetFrame)

        var lastFoot = startingFoot
        var lastMovementAt = Date()
        var hasRetriedStart = false

        // Poll with keepalive at nudge-matched cadence (~800ms sleep, 2.0s timeout)
        for i in 0..<55 {
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return
            }

            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return
            }

            if let _ = await pollFoundationStatus(side: MCR.sideLeft, timeout: 2.0) {
                let currentFoot = currentSharedFootPercent(toward: clampedTarget)
                updateActiveMotion(title: motionTitle, start: startingFoot, current: currentFoot, target: clampedTarget)
                lastPositionDebug = "auto-foot current=\(currentFoot)% target=\(clampedTarget)%"

                if sharedFootStraddles(targetPercent: clampedTarget) { break }

                // Target reached
                if abs(clampedTarget - currentFoot) <= 2 { break }
                if direction == .up, currentFoot >= clampedTarget { break }
                if direction == .down, currentFoot <= clampedTarget { break }
                if currentFoot != startingFoot, Double(abs(clampedTarget - currentFoot)) <= leadDistance { break }

                // No movement after 2 polls — motor may not have started
                if !hasRetriedStart, i >= 1, currentFoot == startingFoot {
                    log.warning("FOOT auto-move poll \(i): no movement; resending start sequence")
                    await sendFoundationStartSequence(mcrSide: MCR.sideLeft, targetFrame: targetFrame)
                    hasRetriedStart = true
                }

                if currentFoot != lastFoot {
                    lastMovementAt = Date()
                }
                lastFoot = currentFoot
            }

            // Stall detection: 1.5s no movement → restart motor quickly
            if Date().timeIntervalSince(lastMovementAt) > 1.5 {
                if abs(clampedTarget - lastFoot) > 2 {
                    await sendFoundationStartSequence(mcrSide: MCR.sideLeft, targetFrame: targetFrame)
                    lastMovementAt = Date()
                    continue
                }
                break
            }
        }

        // Fire-and-forget forceIdle (no settle) — matches the smooth stopNudge pattern.
        await forceIdle(settle: false)

        let endingFoot = currentSharedFootPercent(toward: clampedTarget)
        let moved = abs(endingFoot - startingFoot)
        let duration = max(Date().timeIntervalSince(movementStart), 0.15)
        if moved > 0 {
            updateLearnedRate(for: .foot, direction: direction, observedRate: Double(moved) / duration)
            updateStopLeadTime(
                for: .foot,
                direction: direction,
                expectedRate: expectedRate,
                targetPercent: clampedTarget,
                endingPercent: endingFoot,
                defaultLead: 0.9
            )
        }
    }

    private func moveFootClosedLoop(side: BedSide, targetPercent: Int, maxBursts: Int) async {
        let clampedTarget = max(0, min(100, targetPercent))
        let motionTitle = "Moving \(displayName(for: side)) Foot"
        let startingFoot = currentFootPercent(for: side)
        let delta = clampedTarget - startingFoot
        guard abs(delta) > 2 else { return }
        updateActiveMotion(title: motionTitle, start: startingFoot, current: startingFoot, target: clampedTarget)

        let direction: NudgeDirection = delta > 0 ? .up : .down
        let expectedRate = learnedRate(for: .foot, direction: direction, defaultRate: 4.0)
        let leadDistance = stopLeadDistance(for: .foot, direction: direction, expectedRate: expectedRate, defaultLead: 0.9)
        let targetFoot: UInt8 = direction == .up ? 0x64 : 0x00
        let mcrSide = side.mcrValue
        let targetFrame = MCRFrame.setFootTarget(bedAddr: bedAddress, side: mcrSide, foot: targetFoot)
        let movementStart = Date()

        cancelPendingNotifyRequest()
        refreshTask?.cancel()
        refreshTask = nil
        await sendFoundationStartSequence(mcrSide: mcrSide, targetFrame: targetFrame)

        var lastFoot = startingFoot
        var lastMovementAt = Date()
        var hasRetriedStart = false

        for i in 0..<max(55, maxBursts * 18) {
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return
            }

            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return
            }

            if let _ = await pollFoundationStatus(side: mcrSide, timeout: 2.0) {
                let currentFoot = currentFootPercent(for: side)
                updateActiveMotion(title: motionTitle, start: startingFoot, current: currentFoot, target: clampedTarget)

                if abs(clampedTarget - currentFoot) <= 2 { break }
                if direction == .up, currentFoot >= clampedTarget { break }
                if direction == .down, currentFoot <= clampedTarget { break }
                if currentFoot != startingFoot, Double(abs(clampedTarget - currentFoot)) <= leadDistance { break }

                if !hasRetriedStart, i >= 1, currentFoot == startingFoot {
                    await sendFoundationStartSequence(mcrSide: mcrSide, targetFrame: targetFrame)
                    hasRetriedStart = true
                }

                if currentFoot != lastFoot {
                    lastMovementAt = Date()
                }
                lastFoot = currentFoot
            }

            if Date().timeIntervalSince(lastMovementAt) > 1.5 {
                if abs(clampedTarget - lastFoot) > 2 {
                    await sendFoundationStartSequence(mcrSide: mcrSide, targetFrame: targetFrame)
                    lastMovementAt = Date()
                    continue
                }
                break
            }
        }

        await forceIdle(settle: false)

        let endingFoot = currentFootPercent(for: side)
        let moved = abs(endingFoot - startingFoot)
        let duration = max(Date().timeIntervalSince(movementStart), 0.15)
        if moved > 0 {
            updateLearnedRate(for: .foot, direction: direction, observedRate: Double(moved) / duration)
            updateStopLeadTime(
                for: .foot,
                direction: direction,
                expectedRate: expectedRate,
                targetPercent: clampedTarget,
                endingPercent: endingFoot,
                defaultLead: 0.9
            )
        }
    }

    private func currentHeadPercent(for side: BedSide) -> Int {
        side == .left ? bedStatus.leftHeadPosition : bedStatus.rightHeadPosition
    }

    private func currentFootPercent(for side: BedSide) -> Int {
        side == .left ? bedStatus.leftFootPosition : bedStatus.rightFootPosition
    }

    private func displayName(for side: BedSide) -> String {
        if bedType.usesSplitHeadLayout {
            return side == .left ? rightSideName : leftSideName
        }
        return side == .left ? leftSideName : rightSideName
    }

    private func currentSharedFootPercent(toward targetPercent: Int) -> Int {
        _ = targetPercent
        let leftFoot = bedStatus.leftFootPosition
        let rightFoot = bedStatus.rightFootPosition
        return Int(round(Double(leftFoot + rightFoot) / 2.0))
    }

    private func sharedFootStraddles(targetPercent: Int) -> Bool {
        let lowFoot = min(bedStatus.leftFootPosition, bedStatus.rightFootPosition)
        let highFoot = max(bedStatus.leftFootPosition, bedStatus.rightFootPosition)
        return targetPercent >= lowFoot && targetPercent <= highFoot && highFoot != lowFoot
    }

    private func displayRoundedPercent(_ value: Int) -> Int {
        let clamped = max(0, min(100, value))
        guard clamped > 0 else { return 0 }
        let rounded = Int((Double(clamped) / 5.0).rounded()) * 5
        return min(max(rounded, 5), 100)
    }

    private func updateActiveMotion(title: String, start: Int, current: Int, target: Int) {
        activeMotionTitle = title
        activeMotionDetail = "Current \(displayRoundedPercent(current))%  Target \(displayRoundedPercent(target))%"

        let totalDistance = max(abs(target - start), 1)
        let coveredDistance = min(abs(current - start), totalDistance)
        activeMotionProgress = min(max(Double(coveredDistance) / Double(totalDistance), 0), 1)
    }

    private func clearActiveMotion() {
        activeMotionTitle = ""
        activeMotionDetail = ""
        activeMotionProgress = 0
    }

    private func targetRoughlyMatches(current: Int, expected: Int, tolerance: Int = 6) -> Bool {
        abs(current - expected) <= tolerance
    }

    private func presetTargetSatisfied(_ preset: BedPreset, side: BedSide?) -> Bool {
        let pos = positions(for: preset)

        if bedType.usesSplitHeadLayout {
            let currentPhysicalLeftHead = bedStatus.rightHeadPosition
            let currentPhysicalRightHead = bedStatus.leftHeadPosition

            if let side {
                if side == .right {
                    return targetRoughlyMatches(current: currentPhysicalLeftHead, expected: pos.leftHead) &&
                        targetRoughlyMatches(current: bedStatus.leftFootPosition, expected: pos.foot) &&
                        targetRoughlyMatches(current: bedStatus.rightFootPosition, expected: pos.foot)
                }

                return targetRoughlyMatches(current: currentPhysicalRightHead, expected: pos.rightHead) &&
                    targetRoughlyMatches(current: bedStatus.leftFootPosition, expected: pos.foot) &&
                    targetRoughlyMatches(current: bedStatus.rightFootPosition, expected: pos.foot)
            }

            return targetRoughlyMatches(current: currentPhysicalLeftHead, expected: pos.bothHead) &&
                targetRoughlyMatches(current: currentPhysicalRightHead, expected: pos.bothHead) &&
                targetRoughlyMatches(current: bedStatus.leftFootPosition, expected: pos.foot) &&
                targetRoughlyMatches(current: bedStatus.rightFootPosition, expected: pos.foot)
        }

        if let side {
            let targetHead = side == .left ? pos.rightHead : pos.leftHead
            let currentHead = side == .left ? bedStatus.leftHeadPosition : bedStatus.rightHeadPosition
            return targetRoughlyMatches(current: currentHead, expected: targetHead) &&
                targetRoughlyMatches(current: bedStatus.leftFootPosition, expected: pos.foot) &&
                targetRoughlyMatches(current: bedStatus.rightFootPosition, expected: pos.foot)
        }

        return targetRoughlyMatches(current: bedStatus.leftHeadPosition, expected: pos.bothHead) &&
            targetRoughlyMatches(current: bedStatus.rightHeadPosition, expected: pos.bothHead) &&
            targetRoughlyMatches(current: bedStatus.leftFootPosition, expected: pos.foot) &&
            targetRoughlyMatches(current: bedStatus.rightFootPosition, expected: pos.foot)
    }

    private func learnedRate(for axis: MotionAxis, direction: NudgeDirection, defaultRate: Double) -> Double {
        guard let key = currentProfileKey() else { return defaultRate }
        let rateKey = learnedRateKey(for: axis, direction: direction)
        let stored = bedProfiles[key]?.motionRates[rateKey] ?? 0
        return stored > 0 ? stored : defaultRate
    }

    private func stopLeadTime(for axis: MotionAxis, direction: NudgeDirection, defaultLead: Double) -> Double {
        guard let key = currentProfileKey() else { return defaultLead }
        let leadKey = stopLeadKey(for: axis, direction: direction)
        let stored = bedProfiles[key]?.motionLeadTimes[leadKey] ?? 0
        return stored > 0 ? stored : defaultLead
    }

    private func stopLeadDistance(for axis: MotionAxis, direction: NudgeDirection, expectedRate: Double, defaultLead: Double) -> Double {
        let leadTime = stopLeadTime(for: axis, direction: direction, defaultLead: defaultLead)
        let minDistance = 1.0
        let maxDistance = axis == .head ? 2.5 : 2.0
        let predictedDistance = max(expectedRate, axis == .head ? 0.5 : 0.25) * leadTime
        return min(max(predictedDistance, minDistance), maxDistance)
    }

    private func updateLearnedRate(for axis: MotionAxis, direction: NudgeDirection, observedRate: Double) {
        guard observedRate.isFinite, observedRate > 0 else { return }
        guard let key = currentProfileKey() else { return }
        let rateKey = learnedRateKey(for: axis, direction: direction)
        var profile = profileSeed(for: key)
        let current = profile.motionRates[rateKey] ?? 0
        let next = current > 0 ? ((current * 0.7) + (observedRate * 0.3)) : observedRate
        profile.motionRates[rateKey] = next
        bedProfiles[key] = profile
        saveBedProfiles()
    }

    private func updateStopLeadTime(
        for axis: MotionAxis,
        direction: NudgeDirection,
        expectedRate: Double,
        targetPercent: Int,
        endingPercent: Int,
        defaultLead: Double
    ) {
        guard expectedRate.isFinite, expectedRate > 0 else { return }
        let directionalError = direction == .up
            ? endingPercent - targetPercent
            : targetPercent - endingPercent

        // Once a bed is regularly landing within about 2%, stop retuning the lead aggressively.
        guard abs(directionalError) > 2 else { return }
        guard let key = currentProfileKey() else { return }

        let leadKey = stopLeadKey(for: axis, direction: direction)
        var profile = profileSeed(for: key)

        let currentLead = profile.motionLeadTimes[leadKey] ?? defaultLead
        let timeError = Double(directionalError) / max(expectedRate, axis == .head ? 0.5 : 0.25)
        let adjustedLead = currentLead + (timeError * 0.15)
        let clampedLead = min(max(adjustedLead, 0.1), axis == .head ? 0.8 : 1.2)
        profile.motionLeadTimes[leadKey] = clampedLead
        bedProfiles[key] = profile
        saveBedProfiles()
    }

    private func learnedRateKey(for axis: MotionAxis, direction: NudgeDirection) -> String {
        "motionRate.\(axis.rawValue).\(direction == .up ? "up" : "down")"
    }

    private func stopLeadKey(for axis: MotionAxis, direction: NudgeDirection) -> String {
        "motionLead.\(axis.rawValue).\(direction == .up ? "up" : "down")"
    }

    private func calibrationKey(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> String {
        "calibration.\(axis.rawValue).\(direction == .up ? "up" : "down")"
    }

    private func calibrationFitKey(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> String {
        "fit.\(axis.rawValue).\(direction == .up ? "up" : "down")"
    }

    private func fineTuneMatrixKey(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> String {
        "matrix.\(axis.rawValue).\(direction == .up ? "up" : "down")"
    }

    private func fineTuneBucket(for startPosition: Int) -> Int {
        let clamped = max(0, min(100, startPosition))
        if clamped == 0 { return 0 }
        return (((clamped - 1) / 10) + 1) * 10
    }

    private func baseFineTuneRow(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> [Int: Int] {
        let values: [Int]
        switch (axis, direction) {
        case (.rightHead, .up):
            values = [330, 600, 870, 1140, 1410]
        case (.leftHead, .up):
            values = [187, 264, 341, 418, 495]
        case (.rightHead, .down), (.leftHead, .down):
            values = [190, 420, 600, 780, 960]
        case (.sharedFoot, .up):
            values = [145, 330, 465, 600, 735]
        case (.sharedFoot, .down):
            values = [145, 280, 465, 600, 735]
        }

        var row: [Int: Int] = [:]
        for (index, value) in values.enumerated() {
            row[index + 1] = value
        }
        return row
    }

    private func defaultFineTuneMatrix(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> FineTuneMatrix {
        let row = baseFineTuneRow(for: axis, direction: direction)
        var matrix = FineTuneMatrix()
        matrix.bucketDurations[0] = row
        stride(from: 10, through: 100, by: 10).forEach { bucket in
            matrix.bucketDurations[bucket] = row
        }
        return matrix
    }

    private func fineTuneMatrix(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> FineTuneMatrix {
        guard let key = currentProfileKey() else {
            return defaultFineTuneMatrix(for: axis, direction: direction)
        }
        return bedProfiles[key]?.fineTuneMatrices[fineTuneMatrixKey(for: axis, direction: direction)]
            ?? defaultFineTuneMatrix(for: axis, direction: direction)
    }

    private func fineTuneRow(for axis: MotionCalibrationAxis, direction: NudgeDirection, startPosition: Int) -> [Int: Int] {
        let bucket = fineTuneBucket(for: startPosition)
        let matrix = fineTuneMatrix(for: axis, direction: direction)
        return matrix.bucketDurations[bucket] ?? baseFineTuneRow(for: axis, direction: direction)
    }

    private func fineTuneRowPreview(for axis: MotionCalibrationAxis, direction: NudgeDirection, startPosition: Int) -> String {
        let row = fineTuneRow(for: axis, direction: direction, startPosition: startPosition)
        let values = [1, 2, 3].map { "\($0):\(row[$0] ?? 0)ms" }
        return values.joined(separator: "  ")
    }

    private func seedFineTuneMatricesIfNeeded(for axis: MotionCalibrationAxis, forceReset: Bool = false) {
        guard let key = currentProfileKey() else { return }
        var profile = profileSeed(for: key)

        for direction in [NudgeDirection.up, NudgeDirection.down] {
            let matrixKey = fineTuneMatrixKey(for: axis, direction: direction)
            if forceReset || profile.fineTuneMatrices[matrixKey] == nil {
                profile.fineTuneMatrices[matrixKey] = defaultFineTuneMatrix(for: axis, direction: direction)
            }
        }

        bedProfiles[key] = profile
        saveBedProfiles()
    }

    private func storeFineTuneRow(
        _ row: [Int: Int],
        for axis: MotionCalibrationAxis,
        direction: NudgeDirection,
        bucket: Int
    ) {
        guard let key = currentProfileKey() else { return }
        var profile = profileSeed(for: key)
        let matrixKey = fineTuneMatrixKey(for: axis, direction: direction)
        var matrix = profile.fineTuneMatrices[matrixKey] ?? defaultFineTuneMatrix(for: axis, direction: direction)
        matrix.bucketDurations[bucket] = row
        profile.fineTuneMatrices[matrixKey] = matrix
        bedProfiles[key] = profile
        saveBedProfiles()
    }

    private func normalizedFineTuneRow(_ row: [Int: Int]) -> [Int: Int] {
        var normalized = row
        for unit in 1...5 {
            normalized[unit] = max(0, normalized[unit] ?? 0)
        }
        for unit in 2...5 {
            let previous = normalized[unit - 1] ?? 0
            let current = normalized[unit] ?? 0
            if current <= previous {
                normalized[unit] = previous + 50
            }
        }
        return normalized
    }

    private func updateFineTuneMatrix(
        axis: MotionCalibrationAxis,
        direction: NudgeDirection,
        startPosition: Int,
        requestedDelta: Int,
        observedDelta: Int
    ) {
        guard requestedDelta >= 1, requestedDelta <= 5 else { return }

        let bucket = fineTuneBucket(for: startPosition)
        var row = fineTuneRow(for: axis, direction: direction, startPosition: startPosition)
        let currentValue = row[requestedDelta] ?? 0

        if observedDelta > requestedDelta {
            row[requestedDelta] = max(0, currentValue - 50)
        } else if observedDelta < requestedDelta {
            row[requestedDelta] = currentValue + 50
        } else {
            storeFineTuneRow(normalizedFineTuneRow(row), for: axis, direction: direction, bucket: bucket)
            return
        }

        let updatedValue = row[requestedDelta] ?? currentValue
        if requestedDelta > 1 {
            for smallerUnit in stride(from: requestedDelta - 1, through: 1, by: -1) {
                if (row[smallerUnit] ?? 0) >= updatedValue {
                    row[smallerUnit] = max(0, (row[smallerUnit] ?? 0) - 50)
                }
            }
        }

        if requestedDelta < 5 {
            for largerUnit in (requestedDelta + 1)...5 {
                if (row[largerUnit] ?? 0) <= updatedValue {
                    row[largerUnit] = (row[largerUnit] ?? 0) + 50
                }
            }
        }

        storeFineTuneRow(normalizedFineTuneRow(row), for: axis, direction: direction, bucket: bucket)
    }

    private func calibrationFit(for axis: MotionCalibrationAxis, direction: NudgeDirection) -> MotionCalibrationFit? {
        guard let key = currentProfileKey() else { return nil }
        return bedProfiles[key]?.motionCalibrationFits[calibrationFitKey(for: axis, direction: direction)]
    }

    private func axisDetails(for axis: MotionCalibrationAxis) -> (motionAxis: MotionAxis, mcrSide: UInt8?, defaultLead: Double) {
        switch axis {
        case .leftHead:
            return (.head, BedSide.right.mcrValue, 0.35)
        case .rightHead:
            return (.head, BedSide.left.mcrValue, 0.35)
        case .sharedFoot:
            return (.foot, MCR.sideLeft, 0.9)
        }
    }

    private func currentCalibrationPosition(for axis: MotionCalibrationAxis) -> Int {
        switch axis {
        case .leftHead:
            return bedStatus.rightHeadPosition
        case .rightHead:
            return bedStatus.leftHeadPosition
        case .sharedFoot:
            return currentSharedFootPercent(toward: max(bedStatus.leftFootPosition, bedStatus.rightFootPosition))
        }
    }

    private func calibrationBoundaryHit(for axis: MotionCalibrationAxis, direction: NudgeDirection, endPosition: Int) -> Bool {
        switch direction {
        case .up:
            return endPosition >= 98
        case .down:
            return endPosition <= 2
        }
    }

    private func verifiedCalibrationEndPosition(for axis: MotionCalibrationAxis, direction: NudgeDirection, observedPositions: [Int]) -> Int {
        guard !observedPositions.isEmpty else {
            return currentCalibrationPosition(for: axis)
        }
        switch direction {
        case .up:
            return observedPositions.max() ?? currentCalibrationPosition(for: axis)
        case .down:
            return observedPositions.min() ?? currentCalibrationPosition(for: axis)
        }
    }

    private func updateCalibrationSamples(_ samples: [MotionCalibrationSample], for axis: MotionCalibrationAxis, direction: NudgeDirection) {
        guard let key = currentProfileKey() else { return }
        let sampleKey = calibrationKey(for: axis, direction: direction)
        let fitKey = calibrationFitKey(for: axis, direction: direction)
        var profile = profileSeed(for: key)

        var stored = profile.motionCalibrationSamples[sampleKey] ?? []
        stored.append(contentsOf: samples)
        if stored.count > 24 {
            stored = Array(stored.suffix(24))
        }
        profile.motionCalibrationSamples[sampleKey] = stored

        let fit = fitCalibration(for: axis, direction: direction, samples: stored)
        if let fit {
            profile.motionCalibrationFits[fitKey] = fit
            let details = axisDetails(for: axis)
            profile.motionRates[learnedRateKey(for: details.motionAxis, direction: direction)] = fit.rate
            profile.motionLeadTimes[stopLeadKey(for: details.motionAxis, direction: direction)] = fit.leadTime
        }

        bedProfiles[key] = profile
        saveBedProfiles()
    }

    private func fitCalibration(for axis: MotionCalibrationAxis, direction: NudgeDirection, samples: [MotionCalibrationSample]) -> MotionCalibrationFit? {
        let usable = samples.filter { sample in
            guard sample.delta > 0 else { return false }
            if sample.hitBoundary { return false }
            return sample.duration <= 2.0
        }

        guard usable.count >= 2 else { return nil }

        let xValues = usable.map(\.duration)
        let yValues = usable.map { Double($0.delta) }
        let count = Double(usable.count)
        let sumX = xValues.reduce(0, +)
        let sumY = yValues.reduce(0, +)
        let sumXX = xValues.reduce(0) { $0 + ($1 * $1) }
        let sumXY = zip(xValues, yValues).reduce(0) { $0 + ($1.0 * $1.1) }

        let denominator = (count * sumXX) - (sumX * sumX)
        let rate: Double
        let intercept: Double

        if abs(denominator) > 0.0001 {
            let slope = ((count * sumXY) - (sumX * sumY)) / denominator
            if slope > 0 {
                rate = slope
                intercept = (sumY - (slope * sumX)) / count
            } else {
                rate = medianRate(from: usable)
                intercept = 0
            }
        } else {
            rate = medianRate(from: usable)
            intercept = 0
        }

        guard rate.isFinite, rate > 0 else { return nil }

        let details = axisDetails(for: axis)
        let defaultLead = details.defaultLead
        let derivedLead = intercept < 0 ? (-intercept / rate) : defaultLead
        let clampedLead = min(max(derivedLead, 0.1), details.motionAxis == .head ? 0.8 : 1.2)

        return MotionCalibrationFit(
            sampleCount: usable.count,
            rate: rate,
            leadTime: clampedLead,
            intercept: intercept
        )
    }

    private func medianRate(from samples: [MotionCalibrationSample]) -> Double {
        let sorted = samples.map { Double($0.delta) / max($0.duration, 0.1) }.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    private func moveCalibrationAxis(_ axis: MotionCalibrationAxis, to targetPercent: Int) async {
        switch axis {
        case .leftHead:
            await moveHeadClosedLoop(side: .right, targetPercent: targetPercent, maxBursts: 3)
        case .rightHead:
            await moveHeadClosedLoop(side: .left, targetPercent: targetPercent, maxBursts: 3)
        case .sharedFoot:
            await moveSharedFootClosedLoop(targetPercent: targetPercent, maxBursts: 3)
        }
    }

    private func startFineTunePulse(axis: MotionCalibrationAxis, direction: NudgeDirection) async {
        switch axis {
        case .leftHead:
            await startNudge(side: .right, direction: direction)
        case .rightHead:
            await startNudge(side: .left, direction: direction)
        case .sharedFoot:
            await startFootNudge(direction: direction)
        }
    }

    private func runFineTuneCalibrationPulse(
        axis: MotionCalibrationAxis,
        direction: NudgeDirection,
        requestedDelta: Int,
        holdDuration: TimeInterval
    ) async -> MotionCalibrationSample? {
        let startPosition = currentCalibrationPosition(for: axis)
        await startFineTunePulse(axis: axis, direction: direction)

        let pulseStart = Date()
        try? await Task.sleep(for: .seconds(max(0.0, holdDuration)))
        guard !Task.isCancelled else {
            await stopNudge()
            refreshTask?.cancel()
            refreshTask = nil
            return nil
        }

        await stopNudge()
        refreshTask?.cancel()
        refreshTask = nil
        var observedPositions: [Int] = [startPosition]
        for _ in 0..<3 {
            await readFoundationPositions()
            observedPositions.append(currentCalibrationPosition(for: axis))
            try? await Task.sleep(for: .milliseconds(250))
        }

        let endPosition = verifiedCalibrationEndPosition(for: axis, direction: direction, observedPositions: observedPositions)
        return MotionCalibrationSample(
            requestedDelta: requestedDelta,
            duration: max(Date().timeIntervalSince(pulseStart), 0.05),
            startPosition: startPosition,
            endPosition: endPosition,
            delta: abs(endPosition - startPosition),
            hitBoundary: calibrationBoundaryHit(for: axis, direction: direction, endPosition: endPosition)
        )
    }

    private func activateBuiltInPresetIfAvailable(_ preset: BedPreset, side: BedSide?) async -> Bool {
        let candidateSides: [UInt8]
        if let side {
            guard !preset.isWholeBed else { return false }
            candidateSides = [side.mcrValue]
        } else {
            guard preset.isWholeBed else { return false }
            // Whole-bed presets acknowledge on sideBoth for some beds but do not always start motion.
            // The verified probe path uses a concrete side, so try that first and fall back once.
            candidateSides = [MCR.sideLeft, MCR.sideRight]
        }

        guard connectionState == .connected else { return false }
        isMoving = true
        defer {
            isMoving = false
            clearActiveMotion()
        }

        activeMotionTitle = "Running \(preset.name)"
        activeMotionDetail = "Using built-in hardware preset"
        activeMotionProgress = 0.05

        func snapshot() -> (Int, Int, Int, Int) {
            (
                bedStatus.leftHeadPosition,
                bedStatus.rightHeadPosition,
                bedStatus.leftFootPosition,
                bedStatus.rightFootPosition
            )
        }

        await readFoundationPositions()
        let initialSnapshot = snapshot()
        var lastSnapshot = initialSnapshot
        var startedAt: Date?
        var sawMovement = false

        for mcrSide in candidateSides {
            log.info("BUILTIN preset \(preset.name, privacy: .public) side=\(mcrSide)")
            let responses = await sendAndWait(
                MCRFrame.activatePreset(bedAddr: bedAddress, side: mcrSide, preset: UInt8(preset.rawValue)),
                timeout: 3.0
            )
            log.info("BUILTIN preset \(preset.name, privacy: .public) side=\(mcrSide) responses=\(responses.count)")

            for _ in 0..<3 {
                guard !Task.isCancelled else {
                    await forceIdle(settle: true)
                    return true
                }

                try? await Task.sleep(for: .milliseconds(800))
                await readFoundationPositions()

                let currentSnapshot = snapshot()
                if currentSnapshot != initialSnapshot {
                    sawMovement = true
                    startedAt = Date()
                    lastSnapshot = currentSnapshot
                    activeMotionProgress = 0.35
                    break
                }
            }

            if sawMovement {
                break
            }
        }

        guard sawMovement, let startedAt else {
            log.warning("BUILTIN preset \(preset.name, privacy: .public) did not start motion; falling back")
            return false
        }

        var stablePolls = 0

        while Date().timeIntervalSince(startedAt) < 30 {
            guard !Task.isCancelled else {
                await forceIdle(settle: true)
                return true
            }

            try? await Task.sleep(for: .milliseconds(800))
            await readFoundationPositions()

            let currentSnapshot = snapshot()
            activeMotionProgress = 0.7

            if currentSnapshot == lastSnapshot {
                stablePolls += 1
            } else {
                stablePolls = 0
            }

            if stablePolls >= 2 {
                break
            }

            lastSnapshot = currentSnapshot
        }

        activeMotionProgress = 1.0
        await forceIdle(settle: true)
        await readFoundationPositions()
        guard presetTargetSatisfied(preset, side: side) else {
            log.warning("BUILTIN preset \(preset.name, privacy: .public) stalled before reaching target; falling back to closed-loop finish")
            activeMotionDetail = "Hardware preset stalled. Finishing the move..."
            activeMotionProgress = 0.9
            return false
        }
        return true
    }

    private func applyFineTunePulseIfAvailable(axis: MotionCalibrationAxis, targetPercent: Int) async -> Bool {
        seedFineTuneMatricesIfNeeded(for: axis)

        var appliedPulse = false
        var previousRemaining: Int?

        for _ in 0..<4 {
            let current = currentCalibrationPosition(for: axis)
            let delta = targetPercent - current
            let remaining = abs(delta)
            guard remaining > 0 else { return appliedPulse }

            let requestedDelta = min(remaining, 5)
            let direction: NudgeDirection = delta > 0 ? .up : .down
            let holdMs = fineTuneRow(for: axis, direction: direction, startPosition: current)[requestedDelta] ?? 0
            let holdDuration = Double(holdMs) / 1000.0

            guard let sample = await runFineTuneCalibrationPulse(
                axis: axis,
                direction: direction,
                requestedDelta: requestedDelta,
                holdDuration: holdDuration
            ) else {
                return false
            }

            appliedPulse = true

            updateFineTuneMatrix(
                axis: axis,
                direction: direction,
                startPosition: sample.startPosition,
                requestedDelta: requestedDelta,
                observedDelta: sample.delta
            )

            await readFoundationPositions()
            let newRemaining = abs(targetPercent - currentCalibrationPosition(for: axis))
            if newRemaining <= 2 {
                return true
            }
            if sample.delta == 0 || previousRemaining == newRemaining {
                break
            }
            previousRemaining = newRemaining
        }

        return appliedPulse && abs(targetPercent - currentCalibrationPosition(for: axis)) <= 2
    }

    private func runMotionCalibrationSequence(for axis: MotionCalibrationAxis) async {
        seedFineTuneMatricesIfNeeded(for: axis, forceReset: true)
        calibrationStatus = "Fine tune tables reset to measured defaults"
        calibrationProgress = 1
        calibrationLog = "Updated model:\n\(calibrationSummary(for: axis))"
    }

    /// Stop continuous head movement.
    func cancelCurrentAction() async {
        await stopNudge()
    }

    private func sendFlatPresetSequence(interCommandDelayMs: Int = 0) async {
        for (index, side) in [MCR.sideLeft, MCR.sideRight].enumerated() {
            guard !Task.isCancelled else { return }
            _ = await sendAndWait(
                MCRFrame.activatePreset(bedAddr: bedAddress, side: side, preset: UInt8(BedPreset.flat.rawValue)),
                timeout: 3.0
            )
            guard interCommandDelayMs > 0, index == 0, !Task.isCancelled else { continue }
            try? await Task.sleep(for: .milliseconds(interCommandDelayMs))
        }
    }

    private func runBothSidesFlatPresetWithMonitoring() async -> Bool {
        guard connectionState == .connected else { return false }

        isMoving = true
        defer {
            isMoving = false
            clearActiveMotion()
        }

        activeMotionTitle = "Running Flat"
        activeMotionDetail = "Sending the hardware Flat preset to both sides and waiting for completion."
        activeMotionProgress = 0.05

        await sendFlatPresetSequence()
        activeMotionProgress = 0.25

        var lastObservedGeneration = foundationStatusGeneration
        var lastReliableSnapshot: (Int, Int, Int, Int)?
        var flatStablePolls = 0
        let startedAt = Date()
        var lastMeaningfulUpdateAt = Date()
        var resendCount = 0

        while Date().timeIntervalSince(startedAt) < 45 {
            guard !Task.isCancelled else { return false }

            try? await Task.sleep(for: .milliseconds(800))
            await readFoundationPositions()

            guard foundationStatusGeneration != lastObservedGeneration else {
                if Date().timeIntervalSince(lastMeaningfulUpdateAt) > 8.0, resendCount < 2 {
                    resendCount += 1
                    activeMotionDetail = "Flat motion stalled. Reissuing the hardware Flat preset..."
                    activeMotionProgress = min(activeMotionProgress + 0.02, 0.9)
                    await sendFlatPresetSequence()
                    lastMeaningfulUpdateAt = Date()
                }
                activeMotionProgress = min(activeMotionProgress + 0.03, 0.92)
                continue
            }

            lastObservedGeneration = foundationStatusGeneration
            lastMeaningfulUpdateAt = Date()

            if let currentSnapshot = lastFoundationStatusSnapshot,
               isFoundationFlat(snapshot: currentSnapshot) {
                if let lastReliableSnapshot, currentSnapshot == lastReliableSnapshot {
                    flatStablePolls += 1
                } else {
                    flatStablePolls = 1
                }
            } else {
                flatStablePolls = 0
            }

            lastReliableSnapshot = lastFoundationStatusSnapshot
            activeMotionProgress = min(activeMotionProgress + 0.08, 0.95)
            activeMotionDetail = flatStablePolls >= 1
                ? "Both sides are near flat. Waiting for the bed to settle."
                : "Flat motion is running. Waiting for both sides to report flat."

            if flatStablePolls >= 2 {
                activeMotionProgress = 1.0
                activeMotionDetail = "Both sides reached flat."
                await readFoundationPositions()
                return true
            }
        }

        await readFoundationPositions()
        let finalFlatSnapshot = lastFoundationStatusSnapshot.map(isFoundationFlat) ?? false
        activeMotionProgress = 1.0
        activeMotionDetail = finalFlatSnapshot
            ? "Both sides reached flat."
            : "Flat did not fully complete on both sides. Try Flat again."
        return finalFlatSnapshot
    }

    func returnBedToFlatForRecalibration() async {
        guard await ensureConnectionReady(trigger: "return bed to flat", showConnectingTitle: true) else { return }
        guard connectionState == .connected else { return }

        suspendRefresh()
        isMoving = true
        isReturningToFlatForRecalibration = true
        hasLostFoundationPositioning = true
        lastFoundationStatusSnapshot = nil
        activeMotionTitle = foundationRecoveryTitle
        activeMotionDetail = "Sending the hardware Flat preset and waiting for bed position tracking to recover."
        activeMotionProgress = 0.05

        defer {
            isReturningToFlatForRecalibration = false
            isMoving = false
            clearActiveMotion()
            resumeRefreshIfNeeded()
        }

        await sendFlatPresetSequence(interCommandDelayMs: 800)
        activeMotionProgress = 0.3

        var lastObservedGeneration = foundationStatusGeneration
        var lastReliableSnapshot: (Int, Int, Int, Int)?
        var flatStablePolls = 0
        var recoveredStatusPolls = 0
        var recovered = false
        let startedAt = Date()
        var lastMeaningfulUpdateAt = Date()
        var recoveryResendCount = 0

        while Date().timeIntervalSince(startedAt) < 45 {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(800))
            await readFoundationPositions()

            guard foundationStatusGeneration != lastObservedGeneration else {
                if Date().timeIntervalSince(lastMeaningfulUpdateAt) > 8.0, recoveryResendCount < 2 {
                    recoveryResendCount += 1
                    activeMotionDetail = "Flat motion stalled. Reissuing the Flat preset..."
                    activeMotionProgress = min(activeMotionProgress + 0.02, 0.9)
                    await sendFlatPresetSequence(interCommandDelayMs: 800)
                    lastMeaningfulUpdateAt = Date()
                }
                activeMotionProgress = min(activeMotionProgress + 0.03, 0.92)
                continue
            }
            lastObservedGeneration = foundationStatusGeneration
            lastMeaningfulUpdateAt = Date()

            let hasRecoveredStatus = foundationStatusIndicatesRecoveredPositioning(lastFoundationStatusPayload) &&
                !foundationStatusIndicatesLostPositioning(lastFoundationStatusPayload)
            if hasRecoveredStatus {
                recoveredStatusPolls += 1
            } else {
                recoveredStatusPolls = 0
            }

            if let currentSnapshot = lastFoundationStatusSnapshot,
               isFoundationFlat(snapshot: currentSnapshot) {
                if let lastReliableSnapshot, currentSnapshot == lastReliableSnapshot {
                    flatStablePolls += 1
                } else {
                    flatStablePolls = 1
                }
            } else {
                flatStablePolls = 0
            }

            lastReliableSnapshot = lastFoundationStatusSnapshot
            activeMotionProgress = min(activeMotionProgress + 0.06, 0.95)
            activeMotionDetail = hasRecoveredStatus
                ? "Position tracking is back. Waiting for the bed to finish returning to flat."
                : "Flat motion is running. Waiting for the bed to report valid position tracking again."

            if !hasRecoveredStatus, flatStablePolls >= 2, recoveryResendCount < 2 {
                recoveryResendCount += 1
                activeMotionDetail = "Return to flat stalled. Reissuing the Flat preset..."
                await sendFlatPresetSequence(interCommandDelayMs: 800)
                lastMeaningfulUpdateAt = Date()
                flatStablePolls = 0
                continue
            }

            if recoveredStatusPolls >= 2 && flatStablePolls >= 2 {
                recovered = true
                break
            }
        }

        await readFoundationPositions()

        let finalRecoveredStatus = foundationStatusIndicatesRecoveredPositioning(lastFoundationStatusPayload)
        let finalFlatSnapshot = lastFoundationStatusSnapshot.map(isFoundationFlat) ?? false

        if recovered || (finalRecoveredStatus && finalFlatSnapshot) {
            hasLostFoundationPositioning = false
            activeMotionProgress = 1
            activeMotionDetail = "Bed position tracking recovered."
        } else {
            hasLostFoundationPositioning = true
            activeMotionProgress = 1
            activeMotionDetail = "The bed is still reporting invalid position tracking. Keep it clear and try Return To Flat again."
            if !lastFoundationStatusPayload.isEmpty {
                let payHex = lastFoundationStatusPayload.map { String(format: "%02x", $0) }.joined(separator: " ")
                lastPositionDebug = "recalibration incomplete raw[\(payHex)]"
            }
        }
    }

    func stopNudge() async {
        let heldFoundationScopes = heldControlScopes.filter { $0.isFoundationScope }

        // Cancel the repeating motor command loop
        nudgeTask?.cancel()
        nudgeTask = nil
        manualHoldWatchdogTask?.cancel()
        manualHoldWatchdogTask = nil
        cancelPendingNotifyRequest()
        nudgeSessionID += 1
        let stopSessionID = nudgeSessionID

        guard let rx = rxCharacteristic, let peripheral = connectedPeripheral else {
            isMoving = false
            if refreshSuspensionCount == 0 {
                startPeriodicRefresh()
            }
            return
        }
        // Send ForceIdle to stop motor immediately
        let idleFrame = MCRFrame.foundationForceIdle(bedAddr: bedAddress)
        writeFragmented(idleFrame, to: rx, on: peripheral)

        nudgeSide = nil
        nudgeSavedPositions = []
        isMoving = false

        // Refresh asynchronously so button-release returns immediately and the next press is not blocked.
        refreshTask?.cancel()
        if refreshSuspensionCount == 0 {
            refreshTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard stopSessionID == self.nudgeSessionID, self.nudgeTask == nil else { return }
                await self.readFoundationPositions()
                self.startPeriodicRefresh()
            }
        } else {
            refreshTask = nil
        }

        await releaseControlScopes(Array(heldFoundationScopes), reason: "stopping motion")
    }

    private func cancelPendingNotifyRequest() {
        notifyRequestID += 1
        if let continuation = notifyContinuation {
            notifyContinuation = nil
            continuation.resume(returning: notifications)
        }
    }

    func applyCustomPreset(_ preset: CustomPreset, side: BedSide? = nil) async {
        if let side {
            await performCoordinatedControl(
                scopes: customPresetControlScopes(preset, side: side),
                trigger: "running preset \(preset.name)"
            ) {
                guard await self.ensureConnectionReady(trigger: "apply custom preset", showConnectingTitle: true) else { return }
                guard await self.ensureFoundationControlsAvailable(trigger: "running preset \(preset.name)") else { return }
                guard self.connectionState == .connected else { return }
                self.suspendRefresh()
                defer { self.resumeRefreshIfNeeded() }

                let targetFirmness = side == .left ? preset.leftFirmness : preset.rightFirmness
                await self.setFirmnessUnlocked(side: side, value: targetFirmness)
                guard !Task.isCancelled else { return }

                if self.bedType == .splitKing {
                    let headTarget = side == .left ? preset.leftHead : preset.rightHead
                    let footTarget = side == .left ? preset.leftFoot : preset.rightFoot
                    await self.moveHeadClosedLoop(side: side, targetPercent: headTarget, maxBursts: 3)
                    guard !Task.isCancelled else { return }
                    await self.moveFootClosedLoop(side: side, targetPercent: footTarget, maxBursts: 3)
                } else if self.bedType.usesSplitHeadLayout {
                    let headTarget = side == .left ? preset.leftHead : preset.rightHead
                    await self.moveHeadClosedLoop(side: side, targetPercent: headTarget, maxBursts: 3)
                }
            }
            return
        }

        await performCoordinatedControl(
            scopes: customPresetControlScopes(preset),
            trigger: "running preset \(preset.name)"
        ) {
            guard await self.ensureConnectionReady(trigger: "apply custom preset", showConnectingTitle: true) else { return }
            guard await self.ensureFoundationControlsAvailable(trigger: "running preset \(preset.name)") else { return }
            guard self.connectionState == .connected else { return }
            self.suspendRefresh()
            defer { self.resumeRefreshIfNeeded() }

            if self.bedType.usesSplitHeadLayout {
                let currentPhysicalLeftHead = self.bedStatus.rightHeadPosition
                let currentPhysicalRightHead = self.bedStatus.leftHeadPosition

                let targetPhysicalLeftHead = preset.appliesLeft ? preset.leftHead : currentPhysicalLeftHead
                let targetPhysicalRightHead = preset.appliesRight ? preset.rightHead : currentPhysicalRightHead

                let sharedFoot = preset.appliesLeft && preset.appliesRight
                    ? max(preset.leftFoot, preset.rightFoot)
                    : (preset.appliesLeft ? preset.leftFoot : preset.rightFoot)

                if preset.appliesLeft {
                    await self.setFirmnessUnlocked(side: .right, value: preset.leftFirmness)
                }
                guard !Task.isCancelled else { return }
                if preset.appliesRight {
                    await self.setFirmnessUnlocked(side: .left, value: preset.rightFirmness)
                }
                guard !Task.isCancelled else { return }

                await self.setPositionBothUnlocked(
                    leftHead: targetPhysicalRightHead,
                    leftFoot: sharedFoot,
                    rightHead: targetPhysicalLeftHead,
                    rightFoot: sharedFoot
                )
                return
            }

            if preset.appliesLeft {
                await self.setFirmnessUnlocked(side: .left, value: preset.leftFirmness)
            }
            guard !Task.isCancelled else { return }
            if preset.appliesRight {
                await self.setFirmnessUnlocked(side: .right, value: preset.rightFirmness)
            }
            guard !Task.isCancelled else { return }

            let sharedHead: Int?
            let sharedFoot: Int?

            switch (preset.appliesLeft, preset.appliesRight) {
            case (true, true):
                sharedHead = max(preset.leftHead, preset.rightHead)
                sharedFoot = max(preset.leftFoot, preset.rightFoot)
            case (true, false):
                sharedHead = preset.leftHead
                sharedFoot = preset.leftFoot
            case (false, true):
                sharedHead = preset.rightHead
                sharedFoot = preset.rightFoot
            case (false, false):
                sharedHead = nil
                sharedFoot = nil
            }

            if let sharedHead, let sharedFoot {
                await self.setPositionBothUnlocked(
                    leftHead: sharedHead,
                    leftFoot: sharedFoot,
                    rightHead: sharedHead,
                    rightFoot: sharedFoot
                )
            }
        }
    }

    func activatePreset(_ preset: BedPreset, side: BedSide? = nil) async {
        await performCoordinatedControl(
            scopes: builtInPresetControlScopes(preset, side: side),
            trigger: "running the \(preset.name) preset"
        ) {
            guard await self.ensureConnectionReady(trigger: "activate preset", showConnectingTitle: true) else { return }
            guard await self.ensureFoundationControlsAvailable(trigger: "running the \(preset.name) preset") else { return }
            guard self.connectionState == .connected else { return }
            self.suspendRefresh()
            defer { self.resumeRefreshIfNeeded() }

            // Always use closed-loop motion (matching Python). The hardware preset
            // path (activateBuiltInPresetIfAvailable) is unreliable, polls at 800 ms,
            // and wastes 5-15 s before falling through to closed-loop anyway.

            let pos = self.positions(for: preset)

            if let side {
                if self.bedType == .splitKing {
                    let headTarget = side == .left ? pos.rightHead : pos.leftHead
                    await self.moveHeadClosedLoop(side: side, targetPercent: headTarget, maxBursts: 3)
                    guard !Task.isCancelled else { return }
                    await self.moveFootClosedLoop(side: side, targetPercent: pos.foot, maxBursts: 3)
                    return
                }

                if self.bedType.usesSplitHeadLayout {
                    let headTarget = side == .left ? pos.rightHead : pos.leftHead
                    await self.moveHeadClosedLoop(side: side, targetPercent: headTarget, maxBursts: 3)
                    return
                }
            }

            if self.bedType.usesSplitHeadLayout {
                let currentPhysicalLeftHead = self.bedStatus.rightHeadPosition
                let currentPhysicalRightHead = self.bedStatus.leftHeadPosition

                let targetPhysicalLeftHead: Int
                let targetPhysicalRightHead: Int

                if let s = side {
                    if s == .right {
                        targetPhysicalLeftHead = pos.leftHead
                        targetPhysicalRightHead = currentPhysicalRightHead
                    } else {
                        targetPhysicalLeftHead = currentPhysicalLeftHead
                        targetPhysicalRightHead = pos.rightHead
                    }
                } else {
                    targetPhysicalLeftHead = pos.bothHead
                    targetPhysicalRightHead = pos.bothHead
                }

                await self.setPositionBothUnlocked(
                    leftHead: targetPhysicalRightHead,
                    leftFoot: pos.foot,
                    rightHead: targetPhysicalLeftHead,
                    rightFoot: pos.foot
                )
                return
            }
            guard !Task.isCancelled else { return }

            if let s = side {
                let targetHead = s == .left ? pos.rightHead : pos.leftHead
                await self.setPositionUnlocked(side: s, head: targetHead, foot: pos.foot)
            } else {
                await self.setPositionBothUnlocked(
                    leftHead: pos.bothHead,
                    leftFoot: pos.foot,
                    rightHead: pos.bothHead,
                    rightFoot: pos.foot
                )
            }
        }
    }

    func runStatusRoundTripTest() async {
        guard connectionState == .connected else { return }
        isProbing = true
        refreshTask?.cancel()
        refreshTask = nil
        try? await Task.sleep(for: .seconds(0.5))

        probeResults = "=== Foundation Status RTT Test ===\n"
        probeResults += "Measured time includes the 300 ms fragment-settle window used by sendAndWait.\n\n"

        let tests: [(UInt8, String)] = [
            (MCR.sideLeft, "MCR Left poll / physical right status"),
            (MCR.sideRight, "MCR Right poll / physical left status")
        ]

        for (side, label) in tests {
            var samples: [Double] = []
            probeResults += "\(label)\n"

            for sampleIndex in 1...8 {
                let startedAt = Date()
                let responses = await sendAndWait(
                    MCRFrame.foundationStatusKeepalive(bedAddr: bedAddress, side: side),
                    timeout: 2.0
                )
                let elapsedMs = Date().timeIntervalSince(startedAt) * 1000
                samples.append(elapsedMs)

                let payload = extractFoundationStatusPayload(from: responses)
                if let payload, payload.count >= 5 {
                    applyFoundationStatusPayload(payload)
                }

                probeResults += String(
                    format: "  %d. %.0f ms, notifications=%d, payload=%d\n",
                    sampleIndex,
                    elapsedMs,
                    responses.count,
                    payload?.count ?? 0
                )
                try? await Task.sleep(for: .milliseconds(250))
            }

            let minMs = samples.min() ?? 0
            let maxMs = samples.max() ?? 0
            let avgMs = samples.reduce(0, +) / Double(max(samples.count, 1))
            let variance = samples.reduce(0) { partial, sample in
                let delta = sample - avgMs
                return partial + (delta * delta)
            } / Double(max(samples.count, 1))
            let stddevMs = sqrt(variance)

            probeResults += String(
                format: "  Summary: avg=%.0f ms min=%.0f ms max=%.0f ms stdev=%.0f ms\n\n",
                avgMs,
                minMs,
                maxMs,
                stddevMs
            )
        }

        probeResults += "Done."
        isProbing = false
        startPeriodicRefresh()
    }

    func setPosition(side: BedSide, head: Int, foot: Int, restoreOtherSide: Bool = true) async {
        await performCoordinatedControl(
            scopes: [foundationControlScope(for: side)],
            trigger: "changing the \(side.name.lowercased()) lift controls"
        ) {
            await self.setPositionUnlocked(side: side, head: head, foot: foot, restoreOtherSide: restoreOtherSide)
        }
    }

    private func setPositionUnlocked(side: BedSide, head: Int, foot: Int, restoreOtherSide: Bool = true) async {
        guard await ensureFoundationControlsAvailable(trigger: "changing head position") else { return }
        suspendRefresh()
        defer {
            resumeRefreshIfNeeded()
            isMoving = false
            clearActiveMotion()
        }

        guard connectionState == .connected else { return }
        guard !Task.isCancelled else { return }
        isMoving = true

        _ = foot
        _ = restoreOtherSide

        await moveHeadClosedLoop(side: side, targetPercent: head, maxBursts: 3)
    }

    // MARK: - Internal

    private func connectPeripheral(_ peripheral: CBPeripheral, mac: String) {
        idleDisconnectTask?.cancel()
        idleDisconnectTask = nil
        scanFallbackConnectTask?.cancel()
        scanFallbackConnectTask = nil
        connectionState = .connecting
        connectedPeripheral = peripheral
        peripheral.delegate = self
        connectedBedName = mac
        centralManager.connect(peripheral, options: nil)
    }

    private func cleanup() {
        let leasedScopes = Array(heldControlScopes)
        if !leasedScopes.isEmpty {
            Task { @MainActor in
                await self.releaseControlScopes(leasedScopes, reason: "disconnect")
            }
        }
        idleDisconnectTask?.cancel()
        idleDisconnectTask = nil
        scanFallbackConnectTask?.cancel()
        scanFallbackConnectTask = nil
        stopConnectingTitleAnimation()
        refreshTask?.cancel()
        refreshTask = nil
        cancelPendingNotifyRequest()
        nudgeTask?.cancel()
        nudgeTask = nil
        manualHoldWatchdogTask?.cancel()
        manualHoldWatchdogTask = nil
        nudgeSide = nil
        nudgeSavedPositions = []
        recentFirmnessSamples.removeAll()
        firmnessCandidateBySide.removeAll()
        firmnessCandidateCountBySide.removeAll()
        connectedPeripheral = nil
        rxCharacteristic = nil
        txCharacteristic = nil
        connectionState = .disconnected
        bedAddress = 0
        isMoving = false
        clearActiveMotion()
    }

    private func runInitHandshake() async {
        connectionState = .initializing
        let result = await sendAndWait(MCRFrame.initHandshake(), timeout: 10.0)

        if let first = result.first, let addr = MCRParser.parseBedAddress(from: first) {
            bedAddress = addr
            log.info("Init succeeded, bed address: 0x\(String(addr, radix: 16))")

            // Save this bed
            if let p = connectedPeripheral {
                savedBedID = p.identifier
                savedBedMAC = connectedBedName
            }
            loadCurrentProfile()

            connectionState = .connected
            lastControlInteractionAt = Date()
            await refreshStatusIfConnected()
            startPeriodicRefresh()
            scheduleIdleDisconnectIfNeeded()
            if cloudSyncEnabled {
                Task { @MainActor in
                    await refreshCloudSyncAccountStatus()
                    _ = await loadProfileFromCloud(reason: "connect", allowMissingRemote: true, manual: false)
                    self.startCloudRefreshLoop()
                }
            }
        } else {
            log.error("Init handshake failed — no response")
            connectionState = .error("Handshake failed")
            disconnect()
        }
    }

    private func readPumpStatus() async {
        let result = await sendAndWait(MCRFrame.readPumpStatus(bedAddr: bedAddress), timeout: 5.0)
        for data in result {
            if let pump = MCRParser.parsePumpStatus(from: data) {
                bedStatus.leftPumping = pump.leftPumping
                bedStatus.rightPumping = pump.rightPumping
                bedStatus.pumpOn = pump.pumpOn
                applyDisplayedFirmness(
                    stabilizedFirmness(raw: pump.leftSN, side: .left, pumping: pump.leftPumping),
                    for: .left
                )
                applyDisplayedFirmness(
                    stabilizedFirmness(raw: pump.rightSN, side: .right, pumping: pump.rightPumping),
                    for: .right
                )
                return
            }
        }
    }

    private func readFoundationPositions() async {
        // Fast single-candidate poll with short timeout (matching Python approach).
        // Falls back to a second candidate only if the first one fails.
        let primary = MCRFrame.foundationStatusKeepalive(bedAddr: bedAddress, side: MCR.sideLeft)
        let fallback = MCRFrame.foundationStatusKeepalive(bedAddr: bedAddress, side: MCR.sideRight)

        for frame in [primary, fallback] {
            let result = await sendAndWait(frame, timeout: 2.0)
            if let payload = extractFoundationStatusPayload(from: result) {
                applyFoundationStatusPayload(payload)
                return
            }
        }

        lastPositionDebug = "func18: no response from either side"
        print("SleepController foundation read failed: \(lastPositionDebug)")
    }

    // MARK: - BLE Probe (Diagnostics)

    func runProbe() async {
        guard connectionState == .connected else { return }
        isProbing = true
        // Pause periodic refresh during probe
        refreshTask?.cancel()
        refreshTask = nil
        try? await Task.sleep(for: .seconds(1.0))
        probeResults = "Probing bed 0x\(String(format: "%04X", bedAddress))...\n"

        // Foundation func=5 — positions (current)
        await probeCommand(label: "F-func5-both", cmd: 0x42, status: 0x42, funcCode: 5, side: 0x0F)
        await probeCommand(label: "F-func5-L", cmd: 0x42, status: 0x42, funcCode: 5, side: 0)
        await probeCommand(label: "F-func5-R", cmd: 0x42, status: 0x42, funcCode: 5, side: 1)

        // Foundation func=18 — foundation status (positions/features)
        await probeCommand(label: "F-func18-both", cmd: 0x42, status: 0x42, funcCode: 18, side: 0x0F)
        await probeCommand(label: "F-func18-L", cmd: 0x42, status: 0x42, funcCode: 18, side: 0)
        await probeCommand(label: "F-func18-R", cmd: 0x42, status: 0x42, funcCode: 18, side: 1)

        // Pump func=5 — positions via pump command type
        await probeCommand(label: "P-func5-both", cmd: 0x02, status: 0x02, funcCode: 5, side: 0x0F)

        // Pump func=18 — pump status (firmness reference)
        await probeCommand(label: "P-func18-both", cmd: 0x02, status: 0x02, funcCode: 18, side: 0x0F)

        // Pump func=22 — stored preset positions
        await probeCommand(label: "P-func22-L", cmd: 0x02, status: 0x02, funcCode: 22, side: 0)
        await probeCommand(label: "P-func22-R", cmd: 0x02, status: 0x02, funcCode: 22, side: 1)

        // Foundation func=3 — capability flags
        await probeCommand(label: "F-func3-L", cmd: 0x42, status: 0x42, funcCode: 3, side: 0)
        await probeCommand(label: "F-func3-R", cmd: 0x42, status: 0x42, funcCode: 3, side: 1)

        // Foundation func=26 — massage status
        await probeCommand(label: "F-func26", cmd: 0x42, status: 0x42, funcCode: 26, side: 0)

        // Pump func=97 — chamber types/occupancy
        await probeCommand(label: "P-func97", cmd: 0x02, status: 0x02, funcCode: 97, side: 2, payload: [0, 0])

        probeResults += "\nDone."
        isProbing = false
        startPeriodicRefresh()
    }

    /// Controlled position verification: reads func=18 and reports values
    func runPositionTest() async {
        guard connectionState == .connected else { return }
        isProbing = true
        // Pause periodic refresh during test
        refreshTask?.cancel()
        refreshTask = nil
        try? await Task.sleep(for: .seconds(1.0))
        probeResults = "=== Position Verification Test ===\n"
        probeResults += "Reading Foundation Status (func=18)...\n\n"

        // Read foundation func=18 with each side
        for (side, label) in [(MCR.sideBoth, "BOTH"), (MCR.sideLeft, "LEFT"), (MCR.sideRight, "RIGHT")] as [(UInt8, String)] {
            let frame = MCRFrame.readFoundationStatus(bedAddr: bedAddress, side: side)
            let result = await sendAndWait(frame, timeout: 5.0)
            try? await Task.sleep(for: .seconds(1.5))

            // Parse payload properly: extract plen from header, cap at that length
            var fullPayload = [UInt8]()
            var expectedPlen = 0
            for (i, data) in result.enumerated() {
                if i == 0, data.count >= 12, data[0] == 0x16, data[1] == 0x16 {
                    // Verify this is a foundation response (cmd=0x41)
                    let respCmd = data[2]
                    let respFunc = data[10] & 0x7F
                    guard respCmd == 0x41, respFunc == 18 else {
                        probeResults += "Side=\(label): wrong response cmd=0x\(String(format: "%02X", data[2])) func=\(data[10] & 0x7F)\n\n"
                        continue
                    }
                    expectedPlen = Int(data[11] & 0x0F)
                    for j in 12..<min(data.count, 12 + expectedPlen) {
                        fullPayload.append(data[j])
                    }
                } else if fullPayload.count < expectedPlen {
                    // Continuation fragment — only take what we need
                    let need = expectedPlen - fullPayload.count
                    for j in 0..<min(data.count, need) {
                        fullPayload.append(data[j])
                    }
                }
            }

            let hexStr = fullPayload.map { String(format: "%02x", $0) }.joined(separator: " ")
            let decStr = fullPayload.map { "\($0)" }.joined(separator: ", ")
            probeResults += "Side=\(label) payload(\(fullPayload.count)b):\n"
            probeResults += "  hex: [\(hexStr)]\n"
            probeResults += "  dec: [\(decStr)]\n"
            if fullPayload.count >= 5 {
                probeResults += "  flags=\(fullPayload[0]) mcrLH=\(fullPayload[1]) mcrRH=\(fullPayload[2]) mcrLF=\(fullPayload[3]) mcrRF=\(fullPayload[4])\n"
            }
            probeResults += "\n"
        }

        probeResults += "=== Done. Compare with actual bed position ===\n"
        isProbing = false
        startPeriodicRefresh()
    }

    /// Test setPosition with various payload formats and verify via func=18
    func runSetPositionTest() async {
        guard connectionState == .connected else { return }
        isProbing = true
        refreshTask?.cancel()
        refreshTask = nil
        try? await Task.sleep(for: .seconds(1.0))
        probeResults = "=== setPosition Test (MCR Left Head Only) ===\n"
        probeResults += "Will try to raise MCR-Left head by 10 from current.\n\n"

        // Read current position
        let before = await readFunc18Payload()
        probeResults += "BEFORE: \(before.map { "\($0)" }.joined(separator: ", "))\n"
        let currentHead = before.count >= 2 ? Int(before[1]) : 0
        let targetHead = min(currentHead + 10, 100)
        let currentFoot = before.count >= 4 ? Int(before[3]) : 0
        probeResults += "Current MCR-L head=\(currentHead), target=\(targetHead)\n\n"

        // Test 1: Standard 4-byte payload [head, 0, foot, 0]
        probeResults += "--- Test 1: [head, 0, foot, 0] (standard) ---\n"
        let r1 = await sendAndWait(
            MCRFrame.probe(cmd: 0x42, sub: bedAddress, status: 0x42, funcCode: 17, side: 0,
                           payload: [UInt8(targetHead), 0, UInt8(currentFoot), 0]),
            timeout: 5.0
        )
        probeResults += "Response: \(r1.count) notifications\n"
        for d in r1 { probeResults += "  \(MCRParser.decodeNotification(d))\n" }
        try? await Task.sleep(for: .seconds(3.0))
        let after1 = await readFunc18Payload()
        probeResults += "AFTER: \(after1.map { "\($0)" }.joined(separator: ", "))\n"
        probeResults += "Head changed: \(before.count >= 2 && after1.count >= 2 ? "\(after1[1]) (was \(before[1]))" : "n/a")\n\n"

        // Test 2: 4-byte payload with speed=1 [head, 1, foot, 1]
        probeResults += "--- Test 2: [head, 1, foot, 1] (speed=1) ---\n"
        let r2 = await sendAndWait(
            MCRFrame.probe(cmd: 0x42, sub: bedAddress, status: 0x42, funcCode: 17, side: 0,
                           payload: [UInt8(targetHead), 1, UInt8(currentFoot), 1]),
            timeout: 5.0
        )
        probeResults += "Response: \(r2.count) notifications\n"
        for d in r2 { probeResults += "  \(MCRParser.decodeNotification(d))\n" }
        try? await Task.sleep(for: .seconds(3.0))
        let after2 = await readFunc18Payload()
        probeResults += "AFTER: \(after2.map { "\($0)" }.joined(separator: ", "))\n\n"

        // Test 3: 2-byte payload [head, 0] (head actuator only)
        probeResults += "--- Test 3: [head, 0] (2-byte, head only) ---\n"
        let r3 = await sendAndWait(
            MCRFrame.probe(cmd: 0x42, sub: bedAddress, status: 0x42, funcCode: 17, side: 0,
                           payload: [UInt8(targetHead), 0]),
            timeout: 5.0
        )
        probeResults += "Response: \(r3.count) notifications\n"
        for d in r3 { probeResults += "  \(MCRParser.decodeNotification(d))\n" }
        try? await Task.sleep(for: .seconds(3.0))
        let after3 = await readFunc18Payload()
        probeResults += "AFTER: \(after3.map { "\($0)" }.joined(separator: ", "))\n\n"

        // Test 4: Foundation init first then set
        probeResults += "--- Test 4: Foundation init, then [head, 0, foot, 0] ---\n"
        let ri = await sendAndWait(
            MCRFrame.probe(cmd: 0x42, sub: 0x0000, status: 0x42, funcCode: 0, side: 0,
                           payload: [0, 0, 0, 0, 0, 0, 0, 0]),
            timeout: 5.0
        )
        probeResults += "Init response: \(ri.count) notifications\n"
        try? await Task.sleep(for: .seconds(1.0))
        let r4 = await sendAndWait(
            MCRFrame.probe(cmd: 0x42, sub: bedAddress, status: 0x42, funcCode: 17, side: 0,
                           payload: [UInt8(targetHead), 0, UInt8(currentFoot), 0]),
            timeout: 5.0
        )
        probeResults += "Set response: \(r4.count) notifications\n"
        for d in r4 { probeResults += "  \(MCRParser.decodeNotification(d))\n" }
        try? await Task.sleep(for: .seconds(3.0))
        let after4 = await readFunc18Payload()
        probeResults += "AFTER: \(after4.map { "\($0)" }.joined(separator: ", "))\n\n"

        probeResults += "=== Done ===\n"
        isProbing = false
        startPeriodicRefresh()
    }

    /// Helper: read Foundation func=18 and return raw payload
    private func readFunc18Payload() async -> [UInt8] {
        let result = await sendAndWait(
            MCRFrame.foundationStatusKeepalive(bedAddr: bedAddress, side: MCR.sideLeft),
            timeout: 1.5
        )
        return extractFoundationStatusPayload(from: result) ?? []
    }

    private func extractFoundationStatusPayload(from notifications: [Data]) -> [UInt8]? {
        var latestPayload: [UInt8]?

        for (index, data) in notifications.enumerated() {
            guard data.count >= 12,
                  data[0] == 0x16,
                  data[1] == 0x16,
                  (data[10] & 0x7F) == MCR.funcFoundationStatus else { continue }

            let expectedPlen = Int(data[11] & 0x0F)
            guard expectedPlen > 0 else { continue }

            var payload = [UInt8]()
            for byteIndex in 12..<min(data.count, 12 + expectedPlen) {
                payload.append(data[byteIndex])
            }

            var continuationIndex = index + 1
            while payload.count < expectedPlen, continuationIndex < notifications.count {
                let continuation = notifications[continuationIndex]
                if continuation.count >= 2, continuation[0] == 0x16, continuation[1] == 0x16 {
                    break
                }
                payload.append(contentsOf: continuation.prefix(expectedPlen - payload.count))
                continuationIndex += 1
            }

            if payload.count >= 5 {
                latestPayload = payload
            }
        }

        return latestPayload
    }

    private func applyFoundationStatusPayload(_ payload: [UInt8]) {
        guard payload.count >= 5 else { return }
        foundationStatusGeneration &+= 1
        lastFoundationStatusPayload = payload
        let payHex = payload.map { String(format: "%02x", $0) }.joined(separator: " ")
        if foundationStatusIndicatesLostPositioning(payload) {
        lastFoundationStatusSnapshot = nil
        if !hasLostFoundationPositioning {
            log.warning("Detected lost foundation positioning state: \(payHex, privacy: .public)")
            }
            print("SleepController lost-positioning detected payload=\(payHex)")
            hasLostFoundationPositioning = true
            lastPositionDebug = "func18 lost-positioning raw[\(payHex)]"
            return
        }

        let snapshot = foundationSnapshot(from: payload)
        lastFoundationStatusSnapshot = snapshot
        bedStatus.leftHeadPosition = snapshot.0
        bedStatus.rightHeadPosition = snapshot.1
        bedStatus.leftFootPosition = snapshot.2
        bedStatus.rightFootPosition = snapshot.3

        let isRecoveredPayload = foundationStatusIndicatesRecoveredPositioning(payload)
        let shouldClearLostPositioning = !hasLostFoundationPositioning || isRecoveredPayload
        if hasLostFoundationPositioning && isRecoveredPayload {
            log.info("Foundation positioning recovered: \(payHex, privacy: .public)")
        }
        if shouldClearLostPositioning {
            hasLostFoundationPositioning = false
        } else {
            print("SleepController foundation recovery candidate payload=\(payHex)")
        }
        print("SleepController foundation positioning normal payload=\(payHex)")
        lastPositionDebug = "func18: lH=\(snapshot.0)% rH=\(snapshot.1)% lF=\(snapshot.2) rF=\(snapshot.3) raw[\(payHex)]"
        print("SleepController foundation state updated lH=\(snapshot.0) rH=\(snapshot.1) lF=\(snapshot.2) rF=\(snapshot.3)")
    }

    private func foundationControlsAvailable() -> Bool {
        !foundationControlsLocked
    }

    private func foundationStatusIndicatesLostPositioning(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 5 else { return false }

        if payload == Self.lostFoundationPositioningParsedPayloadSignature ||
            payload == Self.lostFoundationPositioningParsedPayloadSignatureWith40 ||
            payload == Self.lostFoundationPositioningWireSignature {
            return true
        }

        guard payload[0] == 0x62 else { return false }

        let hasNoPositionData = payload[1] == 0 && payload[2] == 0 && payload[3] == 0 && payload[4] == 0
        guard hasNoPositionData else { return false }

        let featureBytes = payload.dropFirst(5)
        let nonZeroFeatureBytes = featureBytes.filter { $0 != 0 }

        return nonZeroFeatureBytes.isEmpty || nonZeroFeatureBytes == [0x40] || nonZeroFeatureBytes == [0x55]
    }

    private func foundationStatusIndicatesRecoveredPositioning(_ payload: [UInt8]) -> Bool {
        guard payload.count >= 5, !foundationStatusIndicatesLostPositioning(payload) else { return false }

        if payload[0] == 0x63 {
            return true
        }
        if payload.count >= 15, Array(payload[9...12]) == [1, 1, 1, 1] {
            return true
        }
        return false
    }

    private func foundationSnapshot(from payload: [UInt8]) -> (Int, Int, Int, Int) {
        (
            BLEManager.mcrToPercent(Int(payload[1]), side: .left),
            BLEManager.mcrToPercent(Int(payload[2]), side: .right),
            Int(payload[3]),
            Int(payload[4])
        )
    }

    private func refreshFoundationStatusForControlGate() async {
        guard connectionState == .connected else { return }
        await readFoundationPositions()
    }

    private func ensureFoundationControlsAvailable(trigger: String) async -> Bool {
        await refreshFoundationStatusForControlGate()
        if foundationControlsLocked {
            activeMotionTitle = foundationRecoveryTitle
            activeMotionDetail = "The bed must return to flat before \(trigger)."
            activeMotionProgress = 0
            return false
        }
        return true
    }

    private func currentFoundationSnapshot() -> (Int, Int, Int, Int) {
        (
            bedStatus.leftHeadPosition,
            bedStatus.rightHeadPosition,
            bedStatus.leftFootPosition,
            bedStatus.rightFootPosition
        )
    }

    private func isFoundationFlat(snapshot: (Int, Int, Int, Int)) -> Bool {
        snapshot.0 <= 1 && snapshot.1 <= 1 && snapshot.2 <= 1 && snapshot.3 <= 1
    }

    private func probeCommand(label: String, cmd: UInt8, status: UInt8, funcCode: UInt8, side: UInt8, payload: [UInt8] = []) async {
        let frame = MCRFrame.probe(cmd: cmd, sub: bedAddress, status: status, funcCode: funcCode, side: side, payload: payload)
        let result = await sendAndWait(frame, timeout: 3.0)
        // Wait between commands to avoid response mixing
        try? await Task.sleep(for: .seconds(1.5))
        if result.isEmpty {
            probeResults += "\(label): no response\n"
        } else {
            for (i, data) in result.enumerated() {
                let decoded = MCRParser.decodeNotification(data)
                let raw = data.map { String(format: "%02x", $0) }.joined(separator: " ")
                probeResults += "\(label)[\(i)]: \(decoded)\n  raw: \(raw)\n"
            }
        }
    }

    /// Write data to RX characteristic, fragmenting at 20-byte BLE limit.
    private func writeFragmented(_ data: Data, to rx: CBCharacteristic, on peripheral: CBPeripheral) {
        let maxChunk = 20
        var offset = 0
        while offset < data.count {
            let end = min(offset + maxChunk, data.count)
            let chunk = data[offset..<end]
            log.debug("TX [\(chunk.count)b @\(offset)]: \(chunk.map { String(format: "%02x", $0) }.joined(separator: " "))")
            peripheral.writeValue(Data(chunk), for: rx, type: .withoutResponse)
            offset = end
        }
    }

    private func sendAndWait(_ data: Data, timeout: TimeInterval) async -> [Data] {
        guard let rx = rxCharacteristic, let peripheral = connectedPeripheral else { return [] }

        return await withCheckedContinuation { continuation in
            cancelPendingNotifyRequest()
            self.notifyRequestID += 1
            let requestID = self.notifyRequestID
            self.notifications.removeAll()
            self.notifyContinuation = continuation

            self.writeFragmented(data, to: rx, on: peripheral)

            Task { @MainActor in
                try? await Task.sleep(for: .seconds(timeout))
                if self.notifyRequestID == requestID, let cont = self.notifyContinuation {
                    self.notifyContinuation = nil
                    cont.resume(returning: self.notifications)
                }
            }
        }
    }

    private func handleNotification(_ data: Data) {
        log.debug("RX [\(data.count)b]: \(data.map { String(format: "%02x", $0) }.joined(separator: " "))")
        notifications.append(data)

        // If this looks like a complete MCR frame, deliver after a short settle
        // Modern BLE MTU (185+ bytes) means responses arrive in one notification;
        // 50 ms is enough to catch any trailing fragments.
        if data.count >= 12, data[0] == 0x16, data[1] == 0x16 {
            let requestID = notifyRequestID
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                if self.notifyRequestID == requestID, let cont = self.notifyContinuation {
                    self.notifyContinuation = nil
                    cont.resume(returning: self.notifications)
                }
            }
        }
    }

    private func ensureConnectionReady(trigger: String, timeout: TimeInterval = 6.0, showConnectingTitle: Bool = false) async -> Bool {
        lastControlInteractionAt = Date()
        scheduleIdleDisconnectIfNeeded()

        let shouldAnimateTitle = showConnectingTitle && connectionState != .connected
        if shouldAnimateTitle {
            startConnectingTitleAnimation()
        }
        defer {
            if shouldAnimateTitle {
                stopConnectingTitleAnimation()
            }
        }

        guard hasSavedBedConfiguration else { return connectionState == .connected }
        guard centralManager.state == .poweredOn else {
            connectionState = .error("Bluetooth unavailable")
            return false
        }
        guard appIsActive else { return false }

        if connectionState == .connected {
            return true
        }

        switch connectionState {
        case .disconnected, .error:
            connectToSavedBed()
        case .scanning, .connecting, .initializing, .connected:
            break
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if connectionState == .connected {
                scheduleIdleDisconnectIfNeeded()
                return true
            }
            if !appIsActive {
                return false
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        log.warning("Timed out waiting for BLE reconnect (\(trigger, privacy: .public))")
        return connectionState == .connected
    }

    private func startConnectingTitleAnimation() {
        guard connectingTitleTask == nil else { return }

        let frames = ["Connecting.", "Connecting..", "Connecting..."]
        bedNavigationTitle = frames[0]
        connectingTitleTask = Task { @MainActor in
            var index = 0
            while !Task.isCancelled {
                self.bedNavigationTitle = frames[index]
                index = (index + 1) % frames.count
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    private func stopConnectingTitleAnimation() {
        connectingTitleTask?.cancel()
        connectingTitleTask = nil
        updateBedNavigationTitle()
    }

    private func updateCommandBackgroundExecution(reason: String) {
        guard !appIsActive else {
            endCommandBackgroundExecutionIfNeeded()
            return
        }

        if hasInFlightBedCommand {
            beginCommandBackgroundExecution(reason: reason)
        } else {
            endCommandBackgroundExecutionIfNeeded()
            if connectionState == .connected {
                releaseRadioConnection(reason: "background command completed")
            }
        }
    }

    private func beginCommandBackgroundExecution(reason: String) {
        guard commandBackgroundTaskID == .invalid else { return }

        let taskName = reason.isEmpty ? "SleepControllerCommand" : "SleepControllerCommand-\(reason)"
        commandBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: taskName) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                log.warning("Background execution expired while \(reason, privacy: .public)")
                self.lastPositionDebug = "background execution expired during \(reason)"
                self.endCommandBackgroundExecutionIfNeeded()
            }
        }

        if commandBackgroundTaskID != .invalid {
            log.info("Started background execution for \(reason, privacy: .public)")
        }
    }

    private func endCommandBackgroundExecutionIfNeeded() {
        guard commandBackgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(commandBackgroundTaskID)
        commandBackgroundTaskID = .invalid
        log.info("Ended background execution")
    }

    private func scheduleIdleDisconnectIfNeeded() {
        idleDisconnectTask?.cancel()
        idleDisconnectTask = nil

        guard appIsActive, connectionState == .connected, !isMoving else { return }

        let remainingMs = max(0, Int((10.0 - Date().timeIntervalSince(lastControlInteractionAt)) * 1000))
        idleDisconnectTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(remainingMs))
            guard !Task.isCancelled else { return }
            guard self.appIsActive, self.connectionState == .connected, !self.isMoving else { return }
            guard Date().timeIntervalSince(self.lastControlInteractionAt) >= 10.0 else {
                self.scheduleIdleDisconnectIfNeeded()
                return
            }
            self.releaseRadioConnection(reason: "idle timeout")
        }
    }

    private func releaseRadioConnection(reason: String) {
        wakeReconnectTask?.cancel()
        wakeReconnectTask = nil
        endCommandBackgroundExecutionIfNeeded()

        guard connectionState != .disconnected || connectedPeripheral != nil || connectionState == .scanning else { return }

        log.info("Releasing BLE connection (\(reason, privacy: .public))")
        stopScan()
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        cleanup()
    }

    private func scheduleScanFallbackAutoConnect() {
        scanFallbackConnectTask?.cancel()
        scanFallbackConnectTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, self.connectionState == .scanning else { return }
            guard !self.discoveredBeds.isEmpty else { return }

            let exactNameMatch = self.discoveredBeds.first {
                !self.savedBedMAC.isEmpty && $0.name.caseInsensitiveCompare(self.savedBedMAC) == .orderedSame
            }

            let fallbackBed = exactNameMatch ?? self.discoveredBeds.max(by: { $0.rssi < $1.rssi })
            guard let fallbackBed else { return }

            if self.savedBedMAC.caseInsensitiveCompare(fallbackBed.name) != .orderedSame {
                log.warning("Saved bed was not rediscovered; falling back to strongest visible bed \(fallbackBed.name, privacy: .public)")
            } else {
                log.info("Recovered saved bed by scanned name match: \(fallbackBed.name, privacy: .public)")
            }

            self.savedBedID = fallbackBed.id
            self.savedBedMAC = fallbackBed.name
            self.connectToBed(fallbackBed)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn {
                log.info("Bluetooth powered on")
                if savedBedID != nil {
                    connectToSavedBed()
                }
            } else {
                log.warning("Bluetooth state: \(central.state.rawValue)")
                connectionState = .error("Bluetooth unavailable")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                     advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            let bed = DiscoveredBed(
                id: peripheral.identifier,
                name: peripheral.name ?? "Unknown",
                rssi: RSSI.intValue
            )
            self.discoveredPeripherals[bed.id] = peripheral
            if !discoveredBeds.contains(where: { $0.id == bed.id }) {
                discoveredBeds.append(bed)
                log.info("Discovered: \(bed.name) (\(bed.id))")

                let matchesSavedIdentifier = bed.id == savedBedID
                let matchesSavedName = !savedBedMAC.isEmpty && bed.name.caseInsensitiveCompare(savedBedMAC) == .orderedSame

                if matchesSavedIdentifier || matchesSavedName {
                    if savedBedID != bed.id {
                        log.info("Updating saved bed identifier to discovered peripheral \(bed.id)")
                        savedBedID = bed.id
                    }
                    if savedBedMAC != bed.name {
                        savedBedMAC = bed.name
                    }

                    log.info("Auto-connecting to saved bed discovery match: \(bed.name)")
                    stopScan()
                    connectPeripheral(peripheral, mac: bed.name)
                }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            log.info("Connected to \(peripheral.name ?? "?")")
            peripheral.discoverServices([BLEUUID.service])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            log.error("Connect failed: \(error?.localizedDescription ?? "unknown")")
            connectionState = .error("Connection failed")
            cleanup()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            log.info("Disconnected from \(peripheral.name ?? "?")")
            cleanup()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard let services = peripheral.services else { return }
            for service in services where service.uuid == BLEUUID.service {
                peripheral.discoverCharacteristics([BLEUUID.txChar, BLEUUID.rxChar], for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            guard let chars = service.characteristics else { return }
            for char in chars {
                if char.uuid == BLEUUID.txChar {
                    txCharacteristic = char
                    peripheral.setNotifyValue(true, for: char)
                    log.info("Subscribed to TX notifications")
                } else if char.uuid == BLEUUID.rxChar {
                    rxCharacteristic = char
                    log.info("Found RX characteristic")
                }
            }
            if txCharacteristic != nil && rxCharacteristic != nil {
                await runInitHandshake()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        Task { @MainActor in
            handleNotification(data)
        }
    }
}
