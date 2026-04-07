import Foundation
import CloudKit

struct SharedBedProfilePayload: Codable, Equatable {
    var schemaVersion: Int = 1
    var bedKey: String
    var updatedAt: Date
    var updatedBy: String
    var profile: BedProfile
}

enum CloudSettingsDatabaseScope: String, Codable {
    case privateDatabase
    case sharedDatabase
}

struct CloudSettingsRecordLocator: Codable, Equatable {
    var scope: CloudSettingsDatabaseScope
    var recordName: String
    var zoneName: String
    var ownerName: String
    var shareRecordName: String? = nil

    var recordID: CKRecord.ID {
        CKRecord.ID(
            recordName: recordName,
            zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
        )
    }

    var shareRecordID: CKRecord.ID? {
        guard let shareRecordName else { return nil }
        return CKRecord.ID(
            recordName: shareRecordName,
            zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
        )
    }
}

struct SharedSleepDataWindow: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var capturedAt: Date
    var updatedBy: String
    var leftPresent: Bool
    var rightPresent: Bool
    var leftFirmness: Int
    var rightFirmness: Int
    var leftHeadPosition: Int
    var rightHeadPosition: Int
    var leftFootPosition: Int
    var rightFootPosition: Int
    var notes: String
}

struct SharedSleepNightSummary: Codable, Equatable, Identifiable {
    var id: String
    var date: Date
    var leftOccupancyMinutes: Int
    var rightOccupancyMinutes: Int
    var leftEstimatedSleepOnset: Date?
    var rightEstimatedSleepOnset: Date?
    var notes: String
}

struct SharedSleepDataPayload: Codable, Equatable {
    var schemaVersion: Int = 1
    var bedKey: String
    var updatedAt: Date
    var updatedBy: String
    var nightlySummaries: [SharedSleepNightSummary]
    var recentWindows: [SharedSleepDataWindow]
}

enum SharedControlScope: String, CaseIterable, Codable, Identifiable {
    case leftAir
    case rightAir
    case leftFoundation
    case rightFoundation
    case sharedFoundation

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .leftAir:
            return "Left Sleep Number"
        case .rightAir:
            return "Right Sleep Number"
        case .leftFoundation:
            return "Left Lift Controls"
        case .rightFoundation:
            return "Right Lift Controls"
        case .sharedFoundation:
            return "Shared Lift Controls"
        }
    }

    var isFoundationScope: Bool {
        switch self {
        case .leftFoundation, .rightFoundation, .sharedFoundation:
            return true
        case .leftAir, .rightAir:
            return false
        }
    }
}

struct SharedControlLeasePayload: Codable, Equatable, Identifiable {
    var schemaVersion: Int = 1
    var bedKey: String
    var scope: SharedControlScope
    var holderName: String
    var ownerDeviceID: String
    var reason: String
    var acquiredAt: Date
    var expiresAt: Date

    var id: String {
        "\(bedKey):\(scope.rawValue)"
    }
}

enum ControlLeaseAcquisitionResult: Equatable {
    case acquired(SharedControlLeasePayload)
    case blocked(SharedControlLeasePayload)
}

actor CloudKitSharedSettingsStore {
    static let containerIdentifier = "iCloud.com.bedremote.app"
    private static let recordType = "SharedBedProfile"
    private static let sleepDataRecordType = "SharedSleepData"
    private static let controlLeaseRecordType = "SharedControlLease"
    private static let zoneName = "SharedSettingsZone"

    private let container: CKContainer
    private let privateDatabase: CKDatabase
    private let sharedDatabase: CKDatabase

    init(containerIdentifier: String = CloudKitSharedSettingsStore.containerIdentifier) {
        container = CKContainer(identifier: containerIdentifier)
        privateDatabase = container.privateCloudDatabase
        sharedDatabase = container.sharedCloudDatabase
    }

    func accountStatus() async -> CKAccountStatus {
        await withCheckedContinuation { continuation in
            container.accountStatus { status, _ in
                continuation.resume(returning: status)
            }
        }
    }

    func fetchShareMetadata(for url: URL) async throws -> CKShare.Metadata {
        try await withCheckedThrowingContinuation { continuation in
            container.fetchShareMetadata(with: url) { metadata, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let metadata else {
                    continuation.resume(throwing: CloudKitSharedSettingsError.missingRecord)
                    return
                }
                continuation.resume(returning: metadata)
            }
        }
    }

    func loadProfile(for bedKey: String, locator: CloudSettingsRecordLocator?) async throws -> (SharedBedProfilePayload, CloudSettingsRecordLocator)? {
        if let locator, let record = try await fetchRecord(locator: locator) {
            return (try decodePayload(from: record), locator)
        }

        let privateLocator = defaultPrivateLocator(for: bedKey)
        try await ensurePrivateZone()
        if let record = try await fetchRecord(locator: privateLocator) {
            return (try decodePayload(from: record), privateLocator)
        }

        let legacyLocator = legacyPrivateLocator(for: bedKey)
        if let record = try await fetchRecord(locator: legacyLocator) {
            return (try decodePayload(from: record), legacyLocator)
        }

        return nil
    }

    func saveProfile(_ payload: SharedBedProfilePayload, locator: CloudSettingsRecordLocator?) async throws -> (SharedBedProfilePayload, CloudSettingsRecordLocator) {
        let targetLocator: CloudSettingsRecordLocator
        if let locator, locator.scope == .sharedDatabase {
            targetLocator = locator
        } else {
            try await ensurePrivateZone()
            targetLocator = defaultPrivateLocator(for: payload.bedKey, shareRecordName: locator?.shareRecordName)
        }

        let record = try await fetchRecord(locator: targetLocator) ?? CKRecord(recordType: Self.recordType, recordID: targetLocator.recordID)
        try apply(payload, to: record)
        let savedRecord = try await saveRecord(record, in: targetLocator.scope)
        return (try decodePayload(from: savedRecord), targetLocator)
    }

    func prepareShare(for payload: SharedBedProfilePayload, locator: CloudSettingsRecordLocator?) async throws -> (URL, CloudSettingsRecordLocator) {
        let (_, savedLocator) = try await saveProfile(payload, locator: locator)
        guard savedLocator.scope == .privateDatabase else {
            throw CloudKitSharedSettingsError.cannotShareSharedDatabaseRecord
        }

        if let shareRecordID = savedLocator.shareRecordID,
           let existingShare = try await fetchRecord(recordID: shareRecordID, in: .privateDatabase) as? CKShare {
            let shareToReturn: CKShare
            if existingShare.publicPermission != .readWrite {
                existingShare.publicPermission = .readWrite
                existingShare[CKShare.SystemFieldKey.title] = shareTitle(for: payload) as CKRecordValue
                guard let updatedShare = try await saveRecord(existingShare, in: .privateDatabase) as? CKShare else {
                    throw CloudKitSharedSettingsError.missingRecord
                }
                shareToReturn = updatedShare
            } else {
                shareToReturn = existingShare
            }

            if let shareURL = shareToReturn.url {
                return (shareURL, savedLocator)
            }
        }

        guard let rootRecord = try await fetchRecord(locator: savedLocator) else {
            throw CloudKitSharedSettingsError.missingRecord
        }

        let share = CKShare(rootRecord: rootRecord)
        share.publicPermission = .readWrite
        share[CKShare.SystemFieldKey.title] = shareTitle(for: payload) as CKRecordValue

        let savedRecords = try await saveRecords([rootRecord, share], in: .privateDatabase)
        guard let savedShare = savedRecords.compactMap({ $0 as? CKShare }).first,
              let shareURL = savedShare.url else {
            throw CloudKitSharedSettingsError.missingShareURL
        }

        var updatedLocator = savedLocator
        updatedLocator.shareRecordName = savedShare.recordID.recordName
        return (shareURL, updatedLocator)
    }

    func acceptShare(metadata: CKShare.Metadata) async throws -> (SharedBedProfilePayload, CloudSettingsRecordLocator) {
        var acceptError: Error?
        do {
            try await acceptShareMetadata(metadata)
        } catch {
            acceptError = error
        }

        let locator = CloudSettingsRecordLocator(
            scope: .sharedDatabase,
            recordName: metadata.rootRecordID.recordName,
            zoneName: metadata.rootRecordID.zoneID.zoneName,
            ownerName: metadata.rootRecordID.zoneID.ownerName
        )

        guard let record = try await fetchRecord(locator: locator) else {
            if let acceptError {
                throw acceptError
            }
            throw CloudKitSharedSettingsError.missingRecord
        }

        return (try decodePayload(from: record), locator)
    }

    func discoverAcceptedSharedProfile(preferredBedKey: String?) async throws -> (SharedBedProfilePayload, CloudSettingsRecordLocator)? {
        let records = try await queryRecords(ofType: Self.recordType, in: .sharedDatabase)
        let entries = try records.map { record in
            let locator = CloudSettingsRecordLocator(
                scope: .sharedDatabase,
                recordName: record.recordID.recordName,
                zoneName: record.recordID.zoneID.zoneName,
                ownerName: record.recordID.zoneID.ownerName
            )
            return (try decodePayload(from: record), locator)
        }

        if let preferredBedKey,
           let exactMatch = entries.first(where: { $0.0.bedKey == preferredBedKey }) {
            return exactMatch
        }

        if entries.count == 1 {
            return entries[0]
        }

        return nil
    }

    func loadSleepData(for bedKey: String, locator: CloudSettingsRecordLocator?) async throws -> SharedSleepDataPayload? {
        let context = try await resourceContext(for: bedKey, locator: locator)
        let recordID = CKRecord.ID(
            recordName: sleepDataRecordName(for: bedKey),
            zoneID: context.zoneID
        )

        guard let record = try await fetchRecord(recordID: recordID, in: context.scope) else {
            return nil
        }

        return try decodeSleepDataPayload(from: record)
    }

    func saveSleepData(_ payload: SharedSleepDataPayload, locator: CloudSettingsRecordLocator?) async throws -> SharedSleepDataPayload {
        let context = try await resourceContext(for: payload.bedKey, locator: locator)
        let recordID = CKRecord.ID(
            recordName: sleepDataRecordName(for: payload.bedKey),
            zoneID: context.zoneID
        )
        let record = try await fetchRecord(recordID: recordID, in: context.scope)
            ?? CKRecord(recordType: Self.sleepDataRecordType, recordID: recordID)
        try apply(payload, toSleepDataRecord: record)
        let savedRecord = try await saveRecord(record, in: context.scope)
        return try decodeSleepDataPayload(from: savedRecord)
    }

    func fetchControlLeases(for bedKey: String, locator: CloudSettingsRecordLocator?) async throws -> [SharedControlLeasePayload] {
        let context = try await resourceContext(for: bedKey, locator: locator)
        let predicate = NSPredicate(format: "bedKey == %@", bedKey)
        let records = try await queryRecords(
            ofType: Self.controlLeaseRecordType,
            in: context.scope,
            zoneID: context.zoneID,
            predicate: predicate
        )

        return try records.map(decodeControlLeasePayload)
    }

    func acquireControlLease(_ payload: SharedControlLeasePayload, locator: CloudSettingsRecordLocator?) async throws -> ControlLeaseAcquisitionResult {
        let context = try await resourceContext(for: payload.bedKey, locator: locator)
        let recordID = CKRecord.ID(
            recordName: controlLeaseRecordName(for: payload.bedKey, scope: payload.scope),
            zoneID: context.zoneID
        )
        let now = Date()

        if let existingRecord = try await fetchRecord(recordID: recordID, in: context.scope) {
            let existingLease = try decodeControlLeasePayload(from: existingRecord)
            if existingLease.expiresAt > now && existingLease.ownerDeviceID != payload.ownerDeviceID {
                return .blocked(existingLease)
            }

            try apply(payload, toControlLeaseRecord: existingRecord)
            let savedRecord = try await saveRecord(existingRecord, in: context.scope)
            return .acquired(try decodeControlLeasePayload(from: savedRecord))
        }

        let record = CKRecord(recordType: Self.controlLeaseRecordType, recordID: recordID)
        try apply(payload, toControlLeaseRecord: record)
        let savedRecord = try await saveRecord(record, in: context.scope)
        return .acquired(try decodeControlLeasePayload(from: savedRecord))
    }

    func releaseControlLease(for bedKey: String, scope: SharedControlScope, locator: CloudSettingsRecordLocator?, ownerDeviceID: String) async throws {
        let context = try await resourceContext(for: bedKey, locator: locator)
        let recordID = CKRecord.ID(
            recordName: controlLeaseRecordName(for: bedKey, scope: scope),
            zoneID: context.zoneID
        )

        guard let existingRecord = try await fetchRecord(recordID: recordID, in: context.scope) else {
            return
        }

        let existingLease = try decodeControlLeasePayload(from: existingRecord)
        guard existingLease.ownerDeviceID == ownerDeviceID else {
            return
        }

        try await deleteRecord(recordID, in: context.scope)
    }

    private func shareTitle(for payload: SharedBedProfilePayload) -> NSString {
        let preferredName = payload.profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return (preferredName.isEmpty ? "Sleep Controller Bed" : preferredName) as NSString
    }

    private func defaultPrivateLocator(for bedKey: String, shareRecordName: String? = nil) -> CloudSettingsRecordLocator {
        CloudSettingsRecordLocator(
            scope: .privateDatabase,
            recordName: sanitizedRecordName(for: bedKey),
            zoneName: Self.zoneName,
            ownerName: CKCurrentUserDefaultName,
            shareRecordName: shareRecordName
        )
    }

    private func legacyPrivateLocator(for bedKey: String) -> CloudSettingsRecordLocator {
        CloudSettingsRecordLocator(
            scope: .privateDatabase,
            recordName: sanitizedRecordName(for: bedKey),
            zoneName: CKRecordZone.default().zoneID.zoneName,
            ownerName: CKCurrentUserDefaultName
        )
    }

    private func sanitizedRecordName(for bedKey: String) -> String {
        bedKey.replacingOccurrences(of: ":", with: "_")
    }

    private func database(for scope: CloudSettingsDatabaseScope) -> CKDatabase {
        switch scope {
        case .privateDatabase:
            return privateDatabase
        case .sharedDatabase:
            return sharedDatabase
        }
    }

    private func resourceContext(for bedKey: String, locator: CloudSettingsRecordLocator?) async throws -> (scope: CloudSettingsDatabaseScope, zoneID: CKRecordZone.ID) {
        if let locator {
            return (locator.scope, locator.recordID.zoneID)
        }

        try await ensurePrivateZone()
        return (
            .privateDatabase,
            CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        )
    }

    private func ensurePrivateZone() async throws {
        let zone = CKRecordZone(zoneID: CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            privateDatabase.fetch(withRecordZoneID: zone.zoneID) { _, error in
                if let error = error as? CKError, error.code != .zoneNotFound {
                    continuation.resume(throwing: error)
                    return
                }

                if error == nil {
                    continuation.resume(returning: ())
                    return
                }

                self.privateDatabase.save(zone) { _, saveError in
                    if let saveError {
                        continuation.resume(throwing: saveError)
                        return
                    }
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private func apply(_ payload: SharedBedProfilePayload, to record: CKRecord) throws {
        let profileData = try JSONEncoder().encode(payload.profile)
        record["bedKey"] = payload.bedKey as CKRecordValue
        record["schemaVersion"] = NSNumber(value: payload.schemaVersion)
        record["updatedAt"] = payload.updatedAt as CKRecordValue
        record["updatedBy"] = payload.updatedBy as CKRecordValue
        record["profileData"] = profileData as CKRecordValue
    }

    private func apply(_ payload: SharedSleepDataPayload, toSleepDataRecord record: CKRecord) throws {
        let nightlySummaryData = try JSONEncoder().encode(payload.nightlySummaries)
        let recentWindowData = try JSONEncoder().encode(payload.recentWindows)
        record["bedKey"] = payload.bedKey as CKRecordValue
        record["schemaVersion"] = NSNumber(value: payload.schemaVersion)
        record["updatedAt"] = payload.updatedAt as CKRecordValue
        record["updatedBy"] = payload.updatedBy as CKRecordValue
        record["nightlySummaries"] = nightlySummaryData as CKRecordValue
        record["recentWindows"] = recentWindowData as CKRecordValue
    }

    private func apply(_ payload: SharedControlLeasePayload, toControlLeaseRecord record: CKRecord) throws {
        record["bedKey"] = payload.bedKey as CKRecordValue
        record["schemaVersion"] = NSNumber(value: payload.schemaVersion)
        record["scope"] = payload.scope.rawValue as CKRecordValue
        record["holderName"] = payload.holderName as CKRecordValue
        record["ownerDeviceID"] = payload.ownerDeviceID as CKRecordValue
        record["reason"] = payload.reason as CKRecordValue
        record["acquiredAt"] = payload.acquiredAt as CKRecordValue
        record["expiresAt"] = payload.expiresAt as CKRecordValue
    }

    private func decodePayload(from record: CKRecord) throws -> SharedBedProfilePayload {
        guard let bedKey = record["bedKey"] as? String else {
            throw CloudKitSharedSettingsError.missingField("bedKey")
        }
        guard let updatedAt = record["updatedAt"] as? Date else {
            throw CloudKitSharedSettingsError.missingField("updatedAt")
        }
        guard let updatedBy = record["updatedBy"] as? String else {
            throw CloudKitSharedSettingsError.missingField("updatedBy")
        }
        guard let profileData = record["profileData"] as? Data else {
            throw CloudKitSharedSettingsError.missingField("profileData")
        }

        let schemaVersion = (record["schemaVersion"] as? NSNumber)?.intValue ?? 1
        let profile = try JSONDecoder().decode(BedProfile.self, from: profileData)

        return SharedBedProfilePayload(
            schemaVersion: schemaVersion,
            bedKey: bedKey,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            profile: profile
        )
    }

    private func decodeSleepDataPayload(from record: CKRecord) throws -> SharedSleepDataPayload {
        guard let bedKey = record["bedKey"] as? String else {
            throw CloudKitSharedSettingsError.missingField("bedKey")
        }
        guard let updatedAt = record["updatedAt"] as? Date else {
            throw CloudKitSharedSettingsError.missingField("updatedAt")
        }
        guard let updatedBy = record["updatedBy"] as? String else {
            throw CloudKitSharedSettingsError.missingField("updatedBy")
        }
        guard let nightlySummaryData = record["nightlySummaries"] as? Data else {
            throw CloudKitSharedSettingsError.missingField("nightlySummaries")
        }
        guard let recentWindowData = record["recentWindows"] as? Data else {
            throw CloudKitSharedSettingsError.missingField("recentWindows")
        }

        let schemaVersion = (record["schemaVersion"] as? NSNumber)?.intValue ?? 1
        let nightlySummaries = try JSONDecoder().decode([SharedSleepNightSummary].self, from: nightlySummaryData)
        let recentWindows = try JSONDecoder().decode([SharedSleepDataWindow].self, from: recentWindowData)

        return SharedSleepDataPayload(
            schemaVersion: schemaVersion,
            bedKey: bedKey,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            nightlySummaries: nightlySummaries,
            recentWindows: recentWindows
        )
    }

    private func decodeControlLeasePayload(from record: CKRecord) throws -> SharedControlLeasePayload {
        guard let bedKey = record["bedKey"] as? String else {
            throw CloudKitSharedSettingsError.missingField("bedKey")
        }
        guard let scopeRawValue = record["scope"] as? String,
              let scope = SharedControlScope(rawValue: scopeRawValue) else {
            throw CloudKitSharedSettingsError.missingField("scope")
        }
        guard let holderName = record["holderName"] as? String else {
            throw CloudKitSharedSettingsError.missingField("holderName")
        }
        guard let ownerDeviceID = record["ownerDeviceID"] as? String else {
            throw CloudKitSharedSettingsError.missingField("ownerDeviceID")
        }
        guard let reason = record["reason"] as? String else {
            throw CloudKitSharedSettingsError.missingField("reason")
        }
        guard let acquiredAt = record["acquiredAt"] as? Date else {
            throw CloudKitSharedSettingsError.missingField("acquiredAt")
        }
        guard let expiresAt = record["expiresAt"] as? Date else {
            throw CloudKitSharedSettingsError.missingField("expiresAt")
        }

        let schemaVersion = (record["schemaVersion"] as? NSNumber)?.intValue ?? 1

        return SharedControlLeasePayload(
            schemaVersion: schemaVersion,
            bedKey: bedKey,
            scope: scope,
            holderName: holderName,
            ownerDeviceID: ownerDeviceID,
            reason: reason,
            acquiredAt: acquiredAt,
            expiresAt: expiresAt
        )
    }

    private func sleepDataRecordName(for bedKey: String) -> String {
        "sleepData_\(sanitizedRecordName(for: bedKey))"
    }

    private func controlLeaseRecordName(for bedKey: String, scope: SharedControlScope) -> String {
        "controlLease_\(sanitizedRecordName(for: bedKey))_\(scope.rawValue)"
    }

    private func fetchRecord(locator: CloudSettingsRecordLocator) async throws -> CKRecord? {
        try await fetchRecord(recordID: locator.recordID, in: locator.scope)
    }

    private func fetchRecord(recordID: CKRecord.ID, in scope: CloudSettingsDatabaseScope) async throws -> CKRecord? {
        let targetDatabase = database(for: scope)
        return try await withCheckedThrowingContinuation { continuation in
            targetDatabase.fetch(withRecordID: recordID) { record, error in
                if let error = error as? CKError, error.code == .unknownItem {
                    continuation.resume(returning: nil)
                    return
                }
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: record)
            }
        }
    }

    private func saveRecord(_ record: CKRecord, in scope: CloudSettingsDatabaseScope) async throws -> CKRecord {
        try await withCheckedThrowingContinuation { continuation in
            database(for: scope).save(record) { savedRecord, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let savedRecord else {
                    continuation.resume(throwing: CloudKitSharedSettingsError.missingRecord)
                    return
                }
                continuation.resume(returning: savedRecord)
            }
        }
    }

    private func saveRecords(_ records: [CKRecord], in scope: CloudSettingsDatabaseScope) async throws -> [CKRecord] {
        try await withCheckedThrowingContinuation { continuation in
            let operation = CKModifyRecordsOperation(recordsToSave: records, recordIDsToDelete: nil)
            operation.savePolicy = .changedKeys
            operation.modifyRecordsCompletionBlock = { savedRecords, _, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: savedRecords ?? [])
            }
            database(for: scope).add(operation)
        }
    }

    private func deleteRecord(_ recordID: CKRecord.ID, in scope: CloudSettingsDatabaseScope) async throws {
        try await withCheckedThrowingContinuation { continuation in
            database(for: scope).delete(withRecordID: recordID) { _, error in
                if let error = error as? CKError, error.code == .unknownItem {
                    continuation.resume(returning: ())
                    return
                }
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: ())
            }
        }
    }

    private func queryRecords(ofType recordType: String, in scope: CloudSettingsDatabaseScope) async throws -> [CKRecord] {
        try await queryRecords(ofType: recordType, in: scope, zoneID: nil, predicate: NSPredicate(value: true))
    }

    private func queryRecords(ofType recordType: String, in scope: CloudSettingsDatabaseScope, zoneID: CKRecordZone.ID?, predicate: NSPredicate) async throws -> [CKRecord] {
        try await withCheckedThrowingContinuation { continuation in
            let query = CKQuery(recordType: recordType, predicate: predicate)
            let operation = CKQueryOperation(query: query)
            var records: [CKRecord] = []

            operation.zoneID = zoneID

            operation.recordMatchedBlock = { _, result in
                switch result {
                case .success(let record):
                    records.append(record)
                case .failure:
                    break
                }
            }

            operation.queryResultBlock = { result in
                switch result {
                case .success:
                    continuation.resume(returning: records)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            database(for: scope).add(operation)
        }
    }

    private func acceptShareMetadata(_ metadata: CKShare.Metadata) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            container.accept(metadata) { _, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: ())
            }
        }
    }
}

enum CloudKitSharedSettingsError: LocalizedError {
    case missingField(String)
    case missingRecord
    case missingShareURL
    case cannotShareSharedDatabaseRecord

    var errorDescription: String? {
        switch self {
        case .missingField(let field):
            return "Missing CloudKit field: \(field)"
        case .missingRecord:
            return "CloudKit did not return a record"
        case .missingShareURL:
            return "CloudKit did not produce a share URL"
        case .cannotShareSharedDatabaseRecord:
            return "Only the owner can create invite links for this shared bed"
        }
    }
}
