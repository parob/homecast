import HomeKit
import Foundation
import CoreFoundation
import CoreLocation

// MARK: - JSON Value Type

/// A type-safe representation of JSON values for serialization
enum JSONValue {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    /// Convert to a Foundation object suitable for JSONSerialization
    func toFoundation() -> Any {
        switch self {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d
        case .bool(let b): return b
        case .array(let arr): return arr.map { $0.toFoundation() }
        case .object(let obj): return obj.mapValues { $0.toFoundation() }
        case .null: return NSNull()
        }
    }

    /// Create a JSONValue from any Foundation type
    static func from(_ value: Any) -> JSONValue {
        switch value {
        case let s as String:
            return .string(s)
        case let i as Int:
            return .int(i)
        case let d as Double:
            return .double(d)
        case let b as Bool:
            return .bool(b)
        case let arr as [Any]:
            return .array(arr.map { JSONValue.from($0) })
        case let dict as [String: Any]:
            return .object(dict.mapValues { JSONValue.from($0) })
        case is NSNull:
            return .null
        default:
            return .string(String(describing: value))
        }
    }
}

// MARK: - Home Model

extension HMHome {
    /// `connected`, `disconnected` or `none`; `unknown` for a state Apple adds
    /// later, so nothing downstream mistakes one for a missing hub.
    var homeHub: String {
        switch homeHubState {
        case .connected: return "connected"
        case .disconnected: return "disconnected"
        case .notAvailable: return "none"
        @unknown default: return "unknown"
        }
    }
}

struct HomeModel: Codable {
    let id: String
    let name: String
    let isPrimary: Bool
    let roomCount: Int
    let accessoryCount: Int
    /// Whether this Mac's Apple ID can edit the home in Apple Home
    /// ("Add & Edit Accessories") — required for automation create/edit.
    let isAdmin: Bool
    /// The home's hub (an Apple TV or HomePod) as Apple reports it to this
    /// Apple ID. See `HMHome.homeHub`.
    let homeHub: String
    /// This Mac's HomeKit member identity within the home. A home's
    /// uniqueIdentifier FLIP-FLOPS between two deterministic UUIDv5 values;
    /// the working theory is that homed switches between two member contexts.
    /// Reporting the member id alongside the home id lets the cloud confirm
    /// (or kill) that theory on the next flip — the unification plan's
    /// unfinished confirmation step.
    let currentUserId: String

    init(from home: HMHome) {
        self.id = home.uniqueIdentifier.uuidString
        self.name = home.name
        self.isPrimary = home.isPrimary
        self.roomCount = home.rooms.count
        self.accessoryCount = home.listedAccessories.count
        self.isAdmin = home.homeAccessControl(for: home.currentUser).isAdministrator
        self.homeHub = home.homeHub
        self.currentUserId = home.currentUser.uniqueIdentifier.uuidString
    }

    func toJSON() -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "isPrimary": .bool(isPrimary),
            "roomCount": .int(roomCount),
            "accessoryCount": .int(accessoryCount),
            "isAdmin": .bool(isAdmin),
            "homeHub": .string(homeHub),
            "currentUserId": .string(currentUserId)
        ])
    }
}

// MARK: - Room Model

struct RoomModel: Codable {
    let id: String
    let name: String
    let accessoryCount: Int
    /// True for `roomForEntireHome()`. Consumers that address a room by a
    /// stable name need to know which one it is: its HomeKit name is
    /// localized, and a slug derived from its id churns on a UUID rotation.
    /// MQTT publishes it as `default` on the strength of this flag.
    let isDefault: Bool

    init(from room: HMRoom, isDefault: Bool = false) {
        self.id = room.uniqueIdentifier.uuidString
        self.name = room.name
        self.accessoryCount = room.listedAccessories.count
        self.isDefault = isDefault
    }

    func toJSON() -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "accessoryCount": .int(accessoryCount),
            "isDefault": .bool(isDefault)
        ])
    }
}

// MARK: - Zone Model

struct ZoneModel: Codable {
    let id: String
    let name: String
    let roomIds: [String]

    init(from zone: HMZone) {
        self.id = zone.uniqueIdentifier.uuidString
        self.name = zone.name
        self.roomIds = zone.rooms.map { $0.uniqueIdentifier.uuidString }
    }

    func toJSON() -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "roomIds": .array(roomIds.map { .string($0) })
        ])
    }
}

// MARK: - Service Group Model

struct ServiceGroupModel: Codable {
    let id: String
    let name: String
    let serviceIds: [String]
    let accessoryIds: [String]

    init(from group: HMServiceGroup) {
        self.id = group.uniqueIdentifier.uuidString
        self.name = group.name
        self.serviceIds = group.services.map { $0.uniqueIdentifier.uuidString }
        // Also include accessory IDs for convenience
        self.accessoryIds = Array(Set(group.services.compactMap { $0.accessory?.uniqueIdentifier.uuidString }))
    }

    func toJSON() -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "serviceIds": .array(serviceIds.map { .string($0) }),
            "accessoryIds": .array(accessoryIds.map { .string($0) })
        ])
    }
}

// MARK: - Accessory Model

struct AccessoryModel {
    let id: String
    let name: String
    let homeId: String?
    let roomId: String?
    let roomName: String?
    let category: String
    let isReachable: Bool
    let services: [ServiceModel]
    /// `{snapshot, stream}` when the accessory has a camera profile. Absent
    /// otherwise — and absent on iOS, where the relay never captures. This,
    /// not the category, is how a camera is recognised: some cameras report an
    /// empty category.
    let camera: [String: Bool]?

    init(from accessory: HMAccessory, homeId: String? = nil, includeValues: Bool = true, reachableOverride: Bool? = nil) {
        self.id = accessory.uniqueIdentifier.uuidString
        self.name = AccessoryModel.userFacingName(of: accessory)
        self.homeId = homeId
        self.roomId = accessory.room?.uniqueIdentifier.uuidString
        self.roomName = accessory.room?.name
        self.category = accessory.category.localizedDescription
        self.isReachable = reachableOverride ?? accessory.isReachable
        self.services = accessory.services.map { ServiceModel(from: $0, includeValues: includeValues) }
        if let profile = accessory.cameraProfiles?.first {
            self.camera = ["snapshot": profile.snapshotControl != nil, "stream": profile.streamControl != nil]
        } else {
            self.camera = nil
        }
    }

    /// Services that describe how an accessory is plumbed in rather than what
    /// it does. They keep the manufacturer's name when the user renames the
    /// accessory, so they must not be consulted for the name.
    private static let auxiliaryServiceTypes: Set<String> = [
        HMServiceTypeAccessoryInformation,
        HMServiceTypeBattery,
        HMServiceTypeLabel,
        HMServiceTypeLockManagement,
        "00000239-0000-1000-8000-0026BB765291",  // thread_transport
        "00000701-0000-1000-8000-0026BB765291",  // wifi_transport
        "E863F007-079E-48FF-8F27-9C2605A29F52",  // Eve's own logging service
    ]

    /// The name the user actually set.
    ///
    /// The Home app renames the *service*, not the accessory: a Nuki renamed to
    /// "Front Door Lock" still reports `HMAccessory.name` == "Nuki_19F252BD",
    /// and only its lock_mechanism service knows better. Everything downstream
    /// of this relay — tiles, search, REST and MCP slugs, MQTT topics, Home
    /// Assistant discovery — reads the accessory name, so
    /// resolving it here is what stops each of them having to remember to.
    ///
    /// It also goes the other way, which is the trap: a Nest Cam called "Front
    /// Yard Camera" has a motion service called "Motion", and a Hue pendant
    /// called "Living Room Pendant" still has a lightbulb service called "Hue
    /// Bulb". Taking the service name every time renames good accessories
    /// badly. Two conditions separate the cases:
    ///
    ///  1. The functional services agree on ONE name that isn't the
    ///     accessory's. Disagreement means a multi-purpose accessory — a Nest
    ///     Protect with smoke, CO and occupancy services — and only the
    ///     accessory has a name for the whole of it.
    ///  2. The accessory itself was never renamed. Accessory Information keeps
    ///     the accessory's first name, so information ≠ accessory means someone
    ///     deliberately set the accessory name, and that beats any service.
    ///
    /// Mirrors `getAccessoryDisplayName` in app-web's
    /// `components/widgets/types.ts`, which does the same for accessories
    /// coming from relays that predate this. Both are idempotent.
    static func userFacingName(of accessory: HMAccessory) -> String {
        let fallback = accessory.name

        var functional = Set<String>()
        for service in accessory.services {
            guard !auxiliaryServiceTypes.contains(service.serviceType) else { continue }
            let name = service.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { functional.insert(name) }
        }
        guard functional.count == 1, let serviceName = functional.first else { return fallback }
        guard serviceName != fallback else { return fallback }

        let informationName = accessory.services
            .first { $0.serviceType == HMServiceTypeAccessoryInformation }?
            .name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let informationName, !informationName.isEmpty, informationName != fallback {
            return fallback
        }

        return serviceName
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "category": .string(category),
            "isReachable": .bool(isReachable),
            "services": .array(services.map { $0.toJSON() })
        ]
        if let homeId = homeId {
            obj["homeId"] = .string(homeId)
        }
        if let roomId = roomId {
            obj["roomId"] = .string(roomId)
        }
        if let camera = camera {
            obj["camera"] = .object(camera.mapValues { .bool($0) })
        }
        if let roomName = roomName {
            obj["roomName"] = .string(roomName)
        }
        return .object(obj)
    }
}

// MARK: - Service Model

struct ServiceModel {
    let id: String
    let name: String
    let serviceType: String
    let characteristics: [CharacteristicModel]

    init(from service: HMService, includeValues: Bool = true) {
        self.id = service.uniqueIdentifier.uuidString
        self.name = service.name
        self.serviceType = CharacteristicMapper.fromHomeKitServiceType(service.serviceType)
        self.characteristics = service.characteristics.map { CharacteristicModel(from: $0, includeValue: includeValues) }
    }

    func toJSON() -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "serviceType": .string(serviceType),
            "characteristics": .array(characteristics.map { $0.toJSON() })
        ])
    }
}

// MARK: - Characteristic Model

struct CharacteristicModel {
    let id: String
    let characteristicType: String
    let rawValue: Any?
    let isReadable: Bool
    let isWritable: Bool
    // Metadata from HomeKit
    let validValues: [NSNumber]?
    let minValue: NSNumber?
    let maxValue: NSNumber?
    let stepValue: NSNumber?

    init(from characteristic: HMCharacteristic, includeValue: Bool = true) {
        self.id = characteristic.uniqueIdentifier.uuidString
        self.characteristicType = CharacteristicMapper.fromHomeKitType(characteristic.characteristicType)
        // Note: Accessing .value can trigger network reads on some devices
        // For large accessory lists, skip values for performance
        self.rawValue = includeValue ? characteristic.value : nil
        self.isReadable = characteristic.properties.contains(HMCharacteristicPropertyReadable)
        self.isWritable = characteristic.properties.contains(HMCharacteristicPropertyWritable)
        // Extract metadata
        self.validValues = characteristic.metadata?.validValues
        self.minValue = characteristic.metadata?.minimumValue
        self.maxValue = characteristic.metadata?.maximumValue
        self.stepValue = characteristic.metadata?.stepValue
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(id),
            "characteristicType": .string(characteristicType),
            "isReadable": .bool(isReadable),
            "isWritable": .bool(isWritable)
        ]
        if let value = rawValue {
            obj["value"] = convertToJSONValue(value)
        }
        // Include metadata if available
        if let validValues = validValues, !validValues.isEmpty {
            obj["validValues"] = .array(validValues.map { convertToJSONValue($0) })
        }
        if let minValue = minValue {
            obj["minValue"] = convertToJSONValue(minValue)
        }
        if let maxValue = maxValue {
            obj["maxValue"] = convertToJSONValue(maxValue)
        }
        if let stepValue = stepValue {
            obj["stepValue"] = convertToJSONValue(stepValue)
        }
        return .object(obj)
    }

    private func convertToJSONValue(_ value: Any) -> JSONValue {
        switch value {
        case let b as Bool:
            return .bool(b)
        case let i as Int:
            return .int(i)
        case let d as Double:
            return .double(d)
        case let s as String:
            return .string(s)
        case let n as NSNumber:
            // NSNumber can be bool, int, or double - check type
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            } else if n.doubleValue == Double(n.intValue) {
                return .int(n.intValue)
            } else {
                return .double(n.doubleValue)
            }
        case let d as Data:
            // Camera TLV characteristics are bytes; the description of a
            // Data is "<abc123 ...>" garbage, so ship base64 like the bridge.
            return .string(d.base64EncodedString())
        default:
            // Fallback to string representation
            return .string(String(describing: value))
        }
    }
}

// MARK: - Scene Model

struct SceneModel {
    let id: String
    let name: String
    let actionCount: Int
    let actionSetType: String
    let automationName: String?  // Non-nil if this scene is used by an automation
    let actions: [AutomationActionModel]  // Characteristic writes (for edit UIs)

    init(from actionSet: HMActionSet, automationName: String? = nil) {
        self.id = actionSet.uniqueIdentifier.uuidString
        self.name = actionSet.name
        self.actionCount = actionSet.actions.count
        self.actionSetType = actionSet.actionSetType
        self.automationName = automationName
        self.actions = actionSet.actions.compactMap { action in
            (action as? HMCharacteristicWriteAction<NSCopying>).map { AutomationActionModel(from: $0) }
        }
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "actionCount": .int(actionCount),
            "actionSetType": .string(actionSetType),
            "actions": .array(actions.map { $0.toJSON() })
        ]
        if let v = automationName { obj["automationName"] = .string(v) }
        return .object(obj)
    }
}

// MARK: - Automation Models

struct AutomationActionModel {
    let accessoryId: String
    let accessoryName: String
    let characteristicType: String
    let targetValue: JSONValue

    init(from action: HMCharacteristicWriteAction<NSCopying>) {
        let characteristic = action.characteristic
        let accessory = characteristic.service?.accessory
        self.accessoryId = accessory?.uniqueIdentifier.uuidString ?? ""
        self.accessoryName = accessory.map { AccessoryModel.userFacingName(of: $0) } ?? "Unknown"
        self.characteristicType = CharacteristicMapper.fromHomeKitType(characteristic.characteristicType)
        self.targetValue = JSONValue.from(action.targetValue)
    }

    init(accessoryId: String, accessoryName: String, characteristicType: String, targetValue: JSONValue) {
        self.accessoryId = accessoryId
        self.accessoryName = accessoryName
        self.characteristicType = characteristicType
        self.targetValue = targetValue
    }

    func toJSON() -> JSONValue {
        .object([
            "accessoryId": .string(accessoryId),
            "accessoryName": .string(accessoryName),
            "characteristicType": .string(characteristicType),
            "targetValue": targetValue
        ])
    }
}

struct AutomationEventModel {
    let type: String
    // Characteristic event fields
    let accessoryId: String?
    let accessoryName: String?
    let characteristicType: String?
    let triggerValue: JSONValue?
    // Threshold range fields
    let thresholdMin: JSONValue?
    let thresholdMax: JSONValue?
    // Significant time fields
    let significantEvent: String?
    let offsetMinutes: Int?
    // Location fields
    let latitude: Double?
    let longitude: Double?
    let radius: Double?
    let notifyOnEntry: Bool?
    let notifyOnExit: Bool?
    // Presence fields
    let presenceType: String?
    let presenceEvent: String?
    // Calendar fields
    let calendarComponents: [String: Int]?
    // Duration fields
    let durationSeconds: Double?

    static func from(event: HMEvent) -> AutomationEventModel {
        // HMCharacteristicEvent is generic — try multiple cast approaches
        // First try the direct generic cast
        if let charEvent = event as? HMCharacteristicEvent<NSCopying> {
            let characteristic = charEvent.characteristic
            let accessory = characteristic.service?.accessory
            return AutomationEventModel(
                type: "characteristic",
                accessoryId: accessory?.uniqueIdentifier.uuidString,
                accessoryName: accessory.map { AccessoryModel.userFacingName(of: $0) },
                characteristicType: CharacteristicMapper.fromHomeKitType(characteristic.characteristicType),
                triggerValue: charEvent.triggerValue.map { JSONValue.from($0) },
                thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: nil, durationSeconds: nil
            )
        }
        // Fallback: try NSNumber and NSString generic variants
        if let charEvent = event as? HMCharacteristicEvent<NSNumber> {
            let characteristic = charEvent.characteristic
            let accessory = characteristic.service?.accessory
            return AutomationEventModel(
                type: "characteristic",
                accessoryId: accessory?.uniqueIdentifier.uuidString,
                accessoryName: accessory.map { AccessoryModel.userFacingName(of: $0) },
                characteristicType: CharacteristicMapper.fromHomeKitType(characteristic.characteristicType),
                triggerValue: charEvent.triggerValue.map { JSONValue.from($0) },
                thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: nil, durationSeconds: nil
            )
        }
        if let charEvent = event as? HMCharacteristicEvent<NSString> {
            let characteristic = charEvent.characteristic
            let accessory = characteristic.service?.accessory
            return AutomationEventModel(
                type: "characteristic",
                accessoryId: accessory?.uniqueIdentifier.uuidString,
                accessoryName: accessory.map { AccessoryModel.userFacingName(of: $0) },
                characteristicType: CharacteristicMapper.fromHomeKitType(characteristic.characteristicType),
                triggerValue: charEvent.triggerValue.map { JSONValue.from($0) },
                thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: nil, durationSeconds: nil
            )
        }

        if let sigEvent = event as? HMSignificantTimeEvent {
            let eventName: String
            if sigEvent.significantEvent == HMSignificantEvent.sunrise {
                eventName = "sunrise"
            } else if sigEvent.significantEvent == HMSignificantEvent.sunset {
                eventName = "sunset"
            } else {
                eventName = "unknown"
            }
            let offset = sigEvent.offset
            let totalMinutes: Int?
            if let offset = offset {
                totalMinutes = (offset.hour ?? 0) * 60 + (offset.minute ?? 0)
            } else {
                totalMinutes = nil
            }
            return AutomationEventModel(
                type: "significantTime",
                accessoryId: nil, accessoryName: nil, characteristicType: nil,
                triggerValue: nil, thresholdMin: nil, thresholdMax: nil,
                significantEvent: eventName, offsetMinutes: totalMinutes,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: nil, durationSeconds: nil
            )
        }

        if let locEvent = event as? HMLocationEvent,
           let circularRegion = locEvent.region as? CLCircularRegion {
            return AutomationEventModel(
                type: "location",
                accessoryId: nil, accessoryName: nil, characteristicType: nil,
                triggerValue: nil, thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: circularRegion.center.latitude,
                longitude: circularRegion.center.longitude,
                radius: circularRegion.radius,
                notifyOnEntry: circularRegion.notifyOnEntry,
                notifyOnExit: circularRegion.notifyOnExit,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: nil, durationSeconds: nil
            )
        }

        if let presEvent = event as? HMPresenceEvent {
            let pType: String
            switch presEvent.presenceUserType {
            case .currentUser: pType = "currentUser"
            case .homeUsers: pType = "allUsers"
            case .customUsers: pType = "customUsers"
            @unknown default: pType = "unknown"
            }
            let pEvent: String
            switch presEvent.presenceEventType {
            case .everyEntry: pEvent = "atHome"
            case .everyExit: pEvent = "notAtHome"
            case .firstEntry: pEvent = "firstArrival"
            case .lastExit: pEvent = "lastDeparture"
            @unknown default: pEvent = "unknown"
            }
            return AutomationEventModel(
                type: "presence",
                accessoryId: nil, accessoryName: nil, characteristicType: nil,
                triggerValue: nil, thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: pType, presenceEvent: pEvent,
                calendarComponents: nil, durationSeconds: nil
            )
        }

        if let calEvent = event as? HMCalendarEvent {
            var components: [String: Int] = [:]
            let dc = calEvent.fireDateComponents
            if let hour = dc.hour { components["hour"] = hour }
            if let minute = dc.minute { components["minute"] = minute }
            if let day = dc.day { components["day"] = day }
            if let month = dc.month { components["month"] = month }
            if let weekday = dc.weekday { components["weekday"] = weekday }
            return AutomationEventModel(
                type: "calendar",
                accessoryId: nil, accessoryName: nil, characteristicType: nil,
                triggerValue: nil, thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: components, durationSeconds: nil
            )
        }

        if let durEvent = event as? HMDurationEvent {
            return AutomationEventModel(
                type: "duration",
                accessoryId: nil, accessoryName: nil, characteristicType: nil,
                triggerValue: nil, thresholdMin: nil, thresholdMax: nil,
                significantEvent: nil, offsetMinutes: nil,
                latitude: nil, longitude: nil, radius: nil,
                notifyOnEntry: nil, notifyOnExit: nil,
                presenceType: nil, presenceEvent: nil,
                calendarComponents: nil, durationSeconds: durEvent.duration
            )
        }

        return AutomationEventModel(
            type: "unknown",
            accessoryId: nil, accessoryName: nil, characteristicType: nil,
            triggerValue: nil, thresholdMin: nil, thresholdMax: nil,
            significantEvent: nil, offsetMinutes: nil,
            latitude: nil, longitude: nil, radius: nil,
            notifyOnEntry: nil, notifyOnExit: nil,
            presenceType: nil, presenceEvent: nil,
            calendarComponents: nil, durationSeconds: nil
        )
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = ["type": .string(type)]
        if let v = accessoryId { obj["accessoryId"] = .string(v) }
        if let v = accessoryName { obj["accessoryName"] = .string(v) }
        if let v = characteristicType { obj["characteristicType"] = .string(v) }
        if let v = triggerValue { obj["triggerValue"] = v }
        if let v = thresholdMin { obj["thresholdMin"] = v }
        if let v = thresholdMax { obj["thresholdMax"] = v }
        if let v = significantEvent { obj["significantEvent"] = .string(v) }
        if let v = offsetMinutes { obj["offsetMinutes"] = .int(v) }
        if let v = latitude { obj["latitude"] = .double(v) }
        if let v = longitude { obj["longitude"] = .double(v) }
        if let v = radius { obj["radius"] = .double(v) }
        if let v = notifyOnEntry { obj["notifyOnEntry"] = .bool(v) }
        if let v = notifyOnExit { obj["notifyOnExit"] = .bool(v) }
        if let v = presenceType { obj["presenceType"] = .string(v) }
        if let v = presenceEvent { obj["presenceEvent"] = .string(v) }
        if let v = calendarComponents {
            obj["calendarComponents"] = .object(v.mapValues { .int($0) })
        }
        if let v = durationSeconds { obj["durationSeconds"] = .double(v) }
        return .object(obj)
    }
}

// MARK: - Automation Condition Model (from NSPredicate)

/// One node of an event trigger's conditions, read from — and written back to —
/// the NSPredicate HomeKit keeps them in.
///
/// That predicate is a tree that can combine with AND, OR and NOT: Apple Home's
/// own "between sunset and sunrise" is `sunset <= now() OR sunrise > now()`.
/// The top level is reported as a plain list, all of which must hold (an AND at
/// the root spreads into it), so an automation whose conditions are all-of reads
/// exactly as it always has. Anything else is a group:
///
///     {"type": "group", "operator": "or" | "not" | "and", "conditions": [...]}
///
/// "or" holds when any one of its parts does; "not" when none of them does
/// (Foundation evaluates a NOT over several parts as none-of, and the Homecast
/// engine's "not" means the same); "and" appears only inside one of those.
/// Groups nest.
///
/// This used to flatten every compound predicate into one list whatever its
/// type, so an OR read exactly like an AND — and writing it back made it one.
/// Every trigger now says `conditionGroups: true` (AutomationTriggerModel), which
/// is how the cloud and the web tell this reader from that one.
struct AutomationConditionModel {
    let type: String  // "characteristic", "time", "significantEvent", "presence", "group", "unknown"
    // Characteristic condition (merged from compound predicate pair)
    let accessoryId: String?
    let accessoryName: String?
    let characteristicType: String?
    let comparisonOperator: String?  // "equalTo", "notEqualTo", "lessThan", "greaterThan", "lessThanOrEqualTo", "greaterThanOrEqualTo"
    let value: JSONValue?
    // Time condition
    let beforeTime: [String: Int]?
    let afterTime: [String: Int]?
    // Significant event condition
    let beforeEvent: String?  // "sunrise" or "sunset"
    let afterEvent: String?
    // Fallback
    let predicateFormat: String?
    /// A significant event condition's offset from the event, in minutes:
    /// positive is after it, negative before — as on a significantTime event.
    var offsetMinutes: Int? = nil
    /// A group's "and", "or" or "not".
    var logicalOperator: String? = nil
    /// A group's parts.
    var children: [AutomationConditionModel]? = nil

    // MARK: Reading

    /// The conditions `predicate` holds, all of which must pass.
    static func from(predicate: NSPredicate?) -> [AutomationConditionModel] {
        guard let predicate = predicate else { return [] }
        return allOf(predicate)
    }

    /// The parts of `predicate` that must all hold: an AND spreads into its
    /// parts, anything else is one condition or group.
    private static func allOf(_ predicate: NSPredicate) -> [AutomationConditionModel] {
        guard let compound = predicate as? NSCompoundPredicate, compound.compoundPredicateType == .and else {
            return [node(predicate)]
        }
        if let leaves = characteristicLeaves(compound) { return leaves }
        return parts(of: compound).flatMap(allOf)
    }

    /// The parts of `predicate` of which any one must hold.
    private static func anyOf(_ predicate: NSPredicate) -> [AutomationConditionModel] {
        guard let compound = predicate as? NSCompoundPredicate, compound.compoundPredicateType == .or else {
            return [node(predicate)]
        }
        return parts(of: compound).flatMap(anyOf)
    }

    /// One condition, or a group, for `predicate`.
    private static func node(_ predicate: NSPredicate) -> AutomationConditionModel {
        if let comparison = predicate as? NSComparisonPredicate {
            return parseComparison(comparison)
        }
        guard let compound = predicate as? NSCompoundPredicate, !compound.subpredicates.isEmpty else {
            return unknown(predicate)
        }
        switch compound.compoundPredicateType {
        case .and:
            let all = allOf(compound)
            return all.count == 1 ? all[0] : group("and", all)
        case .or:
            let any = anyOf(compound)
            return any.count == 1 ? any[0] : group("or", any)
        case .not:
            // NOT (a OR b) is "none of a, b" — the shape the write side makes.
            let inner = parts(of: compound)
            if inner.count == 1, let or = inner[0] as? NSCompoundPredicate, or.compoundPredicateType == .or {
                return group("not", anyOf(or))
            }
            return group("not", inner.map(node))
        @unknown default:
            return unknown(predicate)
        }
    }

    private static func parts(of compound: NSCompoundPredicate) -> [NSPredicate] {
        compound.subpredicates.compactMap { $0 as? NSPredicate }
    }

    private static func group(_ op: String, _ children: [AutomationConditionModel]) -> AutomationConditionModel {
        AutomationConditionModel(
            type: "group", accessoryId: nil, accessoryName: nil,
            characteristicType: nil, comparisonOperator: nil, value: nil,
            beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
            predicateFormat: nil, logicalOperator: op, children: children
        )
    }

    private static func unknown(_ predicate: NSPredicate) -> AutomationConditionModel {
        AutomationConditionModel(
            type: "unknown", accessoryId: nil, accessoryName: nil,
            characteristicType: nil, comparisonOperator: nil, value: nil,
            beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
            predicateFormat: predicate.predicateFormat
        )
    }

    /// A characteristic condition is an AND of "this characteristic" and "its
    /// value compares so". One characteristic with several value tests (a range)
    /// reads as one condition per test. nil when `compound` is anything else.
    private static func characteristicLeaves(_ compound: NSCompoundPredicate) -> [AutomationConditionModel]? {
        let comparisons = compound.subpredicates.compactMap { $0 as? NSComparisonPredicate }
        guard comparisons.count >= 2, comparisons.count == compound.subpredicates.count else { return nil }
        let identity = comparisons.filter { isKeyPath($0.leftExpression, HMCharacteristicKeyPath) }
        let tests = comparisons.filter { isKeyPath($0.leftExpression, HMCharacteristicValueKeyPath) }
        guard identity.count == 1, tests.count == comparisons.count - 1,
              let characteristic = constant(identity[0].rightExpression) as? HMCharacteristic else { return nil }
        let accessory = characteristic.service?.accessory

        // A test Homecast has no words for (IN, BETWEEN, ...) is shown as it is,
        // rather than as an equality it isn't.
        let readable = tests.compactMap { test -> (String, Any)? in
            guard let op = mapOperator(test.predicateOperatorType),
                  let value = constant(test.rightExpression) else { return nil }
            return (op, value)
        }
        guard readable.count == tests.count else { return [unknown(compound)] }

        return readable.map { op, value in
            AutomationConditionModel(
                type: "characteristic",
                accessoryId: accessory?.uniqueIdentifier.uuidString,
                accessoryName: accessory.map { AccessoryModel.userFacingName(of: $0) },
                characteristicType: CharacteristicMapper.fromHomeKitType(characteristic.characteristicType),
                comparisonOperator: op,
                value: JSONValue.from(value),
                beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
                predicateFormat: nil
            )
        }
    }

    private static func isKeyPath(_ expression: NSExpression, _ keyPath: String) -> Bool {
        expression.expressionType == .keyPath && expression.keyPath == keyPath
    }

    /// An expression's constant, or nil. `constantValue` raises an Objective-C
    /// exception on anything but a constant — a sun condition's `now()` is a
    /// function — so it is only ever asked of a constant.
    private static func constant(_ expression: NSExpression) -> Any? {
        expression.expressionType == .constantValue ? expression.constantValue : nil
    }

    private static func parseComparison(_ pred: NSComparisonPredicate) -> AutomationConditionModel {
        let left = pred.leftExpression
        let right = pred.rightExpression

        // Time condition: `now() < 09:15` is before, `now() > 21:00` after.
        // Either side may hold now(); the other holds the time of day.
        if left.expressionType == .function || right.expressionType == .function,
           let dc = (constant(right) as? NSDateComponents) ?? (constant(left) as? NSDateComponents) {
            let nowOnLeft = left.expressionType == .function
            let lessThan = [.lessThan, .lessThanOrEqualTo].contains(pred.predicateOperatorType)
            let greaterThan = [.greaterThan, .greaterThanOrEqualTo].contains(pred.predicateOperatorType)
            if lessThan || greaterThan {
                var timeDict: [String: Int] = [:]
                if dc.hour != NSDateComponentUndefined { timeDict["hour"] = dc.hour }
                if dc.minute != NSDateComponentUndefined { timeDict["minute"] = dc.minute }
                let isBefore = nowOnLeft ? lessThan : greaterThan
                return AutomationConditionModel(
                    type: "time", accessoryId: nil, accessoryName: nil,
                    characteristicType: nil, comparisonOperator: nil, value: nil,
                    beforeTime: isBefore ? timeDict : nil,
                    afterTime: isBefore ? nil : timeDict,
                    beforeEvent: nil, afterEvent: nil, predicateFormat: nil
                )
            }
            return unknown(pred)
        }

        if left.expressionType == .keyPath {
            // Significant event: `sunrise <= now()` is after sunrise, `sunset > now()`
            // before sunset. An offset rides on now() as `now() + <minus the offset>`.
            let kp = left.keyPath.lowercased()
            if kp.contains("sunrise") || kp.contains("sunset") {
                let event = kp.contains("sunrise") ? "sunrise" : "sunset"
                let isAfter = pred.predicateOperatorType == .lessThan || pred.predicateOperatorType == .lessThanOrEqualTo
                var offset: Int? = nil
                if right.expressionType == .function,
                   let shift = (right.arguments ?? []).compactMap({ constant($0) as? NSDateComponents }).first {
                    let hours = shift.hour == NSDateComponentUndefined ? 0 : shift.hour
                    let minutes = shift.minute == NSDateComponentUndefined ? 0 : shift.minute
                    let total = -(hours * 60 + minutes)
                    if total != 0 { offset = total }
                }
                return AutomationConditionModel(
                    type: "significantEvent", accessoryId: nil, accessoryName: nil,
                    characteristicType: nil, comparisonOperator: nil, value: nil,
                    beforeTime: nil, afterTime: nil,
                    beforeEvent: isAfter ? nil : event,
                    afterEvent: isAfter ? event : nil,
                    predicateFormat: nil, offsetMinutes: offset
                )
            }

            // Presence condition
            if left.keyPath == HMPresenceKeyPath {
                return AutomationConditionModel(
                    type: "presence", accessoryId: nil, accessoryName: nil,
                    characteristicType: nil, comparisonOperator: nil, value: nil,
                    beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
                    predicateFormat: pred.predicateFormat
                )
            }

            // Standalone characteristic keypath (shouldn't happen outside pair, but handle gracefully)
            if left.keyPath == HMCharacteristicKeyPath {
                if let char = constant(right) as? HMCharacteristic {
                    let accessory = char.service?.accessory
                    return AutomationConditionModel(
                        type: "characteristic",
                        accessoryId: accessory?.uniqueIdentifier.uuidString,
                        accessoryName: accessory.map { AccessoryModel.userFacingName(of: $0) },
                        characteristicType: CharacteristicMapper.fromHomeKitType(char.characteristicType),
                        comparisonOperator: nil, value: nil,
                        beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
                        predicateFormat: nil
                    )
                }
            }
            if left.keyPath == HMCharacteristicValueKeyPath, let op = mapOperator(pred.predicateOperatorType) {
                return AutomationConditionModel(
                    type: "characteristic",
                    accessoryId: nil, accessoryName: nil, characteristicType: nil,
                    comparisonOperator: op,
                    value: constant(right).map { JSONValue.from($0) },
                    beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
                    predicateFormat: nil
                )
            }
        }

        return unknown(pred)
    }

    /// Homecast's name for a comparison, or nil for one it has none for.
    private static func mapOperator(_ op: NSComparisonPredicate.Operator) -> String? {
        switch op {
        case .equalTo: return "equalTo"
        case .lessThan: return "lessThan"
        case .greaterThan: return "greaterThan"
        case .lessThanOrEqualTo: return "lessThanOrEqualTo"
        case .greaterThanOrEqualTo: return "greaterThanOrEqualTo"
        case .notEqualTo: return "notEqualTo"
        default: return nil
        }
    }

    // MARK: Writing

    /// The predicate for `conditions`, all of which must hold, in exactly the
    /// shape the read side reports — so a read sent back unchanged is the same
    /// predicate. Every condition is built or the request is refused: one that
    /// was skipped would quietly change when the automation runs. (The writer
    /// this replaced built characteristic equalities only, and skipped the rest.)
    ///
    /// `characteristic` builds one characteristic condition, which needs the
    /// home to find its characteristic.
    static func predicate(
        for conditions: [[String: Any]],
        characteristic: ([String: Any], NSComparisonPredicate.Operator) throws -> NSPredicate
    ) throws -> NSPredicate? {
        guard !conditions.isEmpty else { return nil }
        return combined(.and, try conditions.map { try predicate(for: $0, characteristic: characteristic) })
    }

    private static func predicate(
        for params: [String: Any],
        characteristic: ([String: Any], NSComparisonPredicate.Operator) throws -> NSPredicate
    ) throws -> NSPredicate {
        let type = params["type"] as? String ?? ""
        switch type {
        case "group":
            let op = params["operator"] as? String ?? ""
            guard let children = params["conditions"] as? [[String: Any]], !children.isEmpty else {
                throw HomeKitError.invalidRequest("A condition group needs at least one condition in \"conditions\"")
            }
            let built = try children.map { try predicate(for: $0, characteristic: characteristic) }
            switch op {
            case "and": return combined(.and, built)
            case "or": return combined(.or, built)
            case "not": return NSCompoundPredicate(notPredicateWithSubpredicate: combined(.or, built))
            default:
                throw HomeKitError.invalidRequest("A condition group's operator must be \"and\", \"or\" or \"not\", not \"\(op)\"")
            }

        case "characteristic":
            return try characteristic(params, try comparison(params["operator"]))

        case "time":
            let before = (params["beforeTime"] as? [String: Int]).map(timeOfDay)
            let after = (params["afterTime"] as? [String: Int]).map(timeOfDay)
            var parts: [NSPredicate] = []
            if let after = after { parts.append(HMEventTrigger.predicateForEvaluatingTrigger(occurringAfter: after)) }
            if let before = before { parts.append(HMEventTrigger.predicateForEvaluatingTrigger(occurringBefore: before)) }
            guard !parts.isEmpty else {
                throw HomeKitError.invalidRequest("A time condition needs beforeTime or afterTime ({hour, minute})")
            }
            return combined(.and, parts)

        case "significantEvent":
            let before = params["beforeEvent"] as? String
            let after = params["afterEvent"] as? String
            guard (before == nil) != (after == nil),
                  let event = (before ?? after).flatMap({ HMSignificantEvent(rawValue: $0) }),
                  event == .sunrise || event == .sunset else {
                throw HomeKitError.invalidRequest("A significantEvent condition needs one of beforeEvent or afterEvent: \"sunrise\" or \"sunset\"")
            }
            var offset: DateComponents? = nil
            if let minutes = params["offsetMinutes"] as? Int, minutes != 0 {
                offset = DateComponents(minute: minutes)
            }
            let significant = HMSignificantTimeEvent(significantEvent: event, offset: offset)
            return before != nil
                ? HMEventTrigger.predicateForEvaluatingTriggerOccurring(beforeSignificantEvent: significant)
                : HMEventTrigger.predicateForEvaluatingTriggerOccurring(afterSignificantEvent: significant)

        default:
            // Presence and unrecognised conditions are read as a description,
            // which is not enough to rebuild them.
            throw HomeKitError.invalidRequest(
                "A \(type.isEmpty ? "untyped" : type) condition can't be written from Homecast. " +
                "Change it in the Apple Home app, or leave the automation's trigger as it is."
            )
        }
    }

    /// `parts` combined, or the one part itself.
    private static func combined(_ type: NSCompoundPredicate.LogicalType, _ parts: [NSPredicate]) -> NSPredicate {
        parts.count == 1 ? parts[0] : NSCompoundPredicate(type: type, subpredicates: parts)
    }

    private static func timeOfDay(_ time: [String: Int]) -> DateComponents {
        DateComponents(hour: time["hour"], minute: time["minute"])
    }

    /// A characteristic condition's comparison. Absent means equal. The short
    /// names are what older versions of the app's editor sent (and this side
    /// ignored, writing every condition as an equality).
    private static func comparison(_ raw: Any?) throws -> NSComparisonPredicate.Operator {
        guard let raw = raw, !(raw is NSNull) else { return .equalTo }
        switch raw as? String {
        case "equalTo", "equal": return .equalTo
        case "notEqualTo": return .notEqualTo
        case "lessThan", "less": return .lessThan
        case "greaterThan", "greater": return .greaterThan
        case "lessThanOrEqualTo": return .lessThanOrEqualTo
        case "greaterThanOrEqualTo": return .greaterThanOrEqualTo
        default:
            throw HomeKitError.invalidRequest("Unknown condition operator: \(raw)")
        }
    }

    // MARK: JSON

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = ["type": .string(type)]
        if let v = accessoryId { obj["accessoryId"] = .string(v) }
        if let v = accessoryName { obj["accessoryName"] = .string(v) }
        if let v = characteristicType { obj["characteristicType"] = .string(v) }
        if let v = comparisonOperator { obj["operator"] = .string(v) }
        if let v = logicalOperator { obj["operator"] = .string(v) }
        if let v = value { obj["value"] = v }
        if let v = beforeTime { obj["beforeTime"] = .object(v.mapValues { .int($0) }) }
        if let v = afterTime { obj["afterTime"] = .object(v.mapValues { .int($0) }) }
        if let v = beforeEvent { obj["beforeEvent"] = .string(v) }
        if let v = afterEvent { obj["afterEvent"] = .string(v) }
        if let v = offsetMinutes { obj["offsetMinutes"] = .int(v) }
        if let v = predicateFormat { obj["predicateFormat"] = .string(v) }
        if let v = children { obj["conditions"] = .array(v.map { $0.toJSON() }) }
        return .object(obj)
    }
}

struct AutomationTriggerModel {
    let type: String  // "timer" or "event"
    // Timer fields
    let fireDate: String?
    let recurrence: [String: Int]?
    let timeZone: String?
    // Event fields
    let events: [AutomationEventModel]?
    let endEvents: [AutomationEventModel]?
    let recurrences: [[String: Int]]?
    let conditions: [AutomationConditionModel]?
    let executeOnce: Bool?
    let activationState: String?

    static func from(trigger: HMTrigger) -> AutomationTriggerModel {
        if let timer = trigger as? HMTimerTrigger {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            var recurrence: [String: Int]? = nil
            if let rc = timer.recurrence {
                var dict: [String: Int] = [:]
                if let hour = rc.hour, hour != NSDateComponentUndefined { dict["hour"] = hour }
                if let minute = rc.minute, minute != NSDateComponentUndefined { dict["minute"] = minute }
                if let day = rc.day, day != NSDateComponentUndefined { dict["day"] = day }
                if let weekday = rc.weekday, weekday != NSDateComponentUndefined { dict["weekday"] = weekday }
                if let month = rc.month, month != NSDateComponentUndefined { dict["month"] = month }
                if !dict.isEmpty { recurrence = dict }
            }
            return AutomationTriggerModel(
                type: "timer",
                fireDate: formatter.string(from: timer.fireDate),
                recurrence: recurrence,
                timeZone: timer.timeZone?.identifier,
                events: nil, endEvents: nil, recurrences: nil, conditions: nil,
                executeOnce: nil, activationState: nil
            )
        }

        if let eventTrigger = trigger as? HMEventTrigger {
            // For triggers with no public events, try to extract internal data via NSKeyedArchiver
            let events = eventTrigger.events.map { AutomationEventModel.from(event: $0) }
            let endEvents = eventTrigger.endEvents.map { AutomationEventModel.from(event: $0) }
            let recurrences: [[String: Int]]? = eventTrigger.recurrences?.compactMap { dc in
                var dict: [String: Int] = [:]
                if let hour = dc.hour { dict["hour"] = hour }
                if let minute = dc.minute { dict["minute"] = minute }
                if let day = dc.day { dict["day"] = day }
                if let weekday = dc.weekday { dict["weekday"] = weekday }
                if let month = dc.month { dict["month"] = month }
                if let weekOfYear = dc.weekOfYear { dict["weekOfYear"] = weekOfYear }
                return dict.isEmpty ? nil : dict
            }
            let activationState: String
            switch eventTrigger.triggerActivationState {
            case .enabled: activationState = "enabled"
            case .disabled: activationState = "disabled"
            case .disabledNoHomeHub: activationState = "disabledNoHomeHub"
            case .disabledNoCompatibleHomeHub: activationState = "disabledNoCompatibleHomeHub"
            case .disabledNoLocationServicesAuthorization: activationState = "disabledNoLocationServices"
            @unknown default: activationState = "unknown"
            }
            // Parse predicate conditions — always include predicateFormat for debugging
            var conditions: [AutomationConditionModel] = []
            if let predicate = eventTrigger.predicate {
                let parsed = AutomationConditionModel.from(predicate: predicate)
                if parsed.isEmpty {
                    // Predicate exists but couldn't be parsed — include raw format
                    conditions = [AutomationConditionModel(
                        type: "unknown", accessoryId: nil, accessoryName: nil,
                        characteristicType: nil, comparisonOperator: nil, value: nil,
                        beforeTime: nil, afterTime: nil, beforeEvent: nil, afterEvent: nil,
                        predicateFormat: predicate.predicateFormat
                    )]
                } else {
                    conditions = parsed
                }
            }
            return AutomationTriggerModel(
                type: "event",
                fireDate: nil, recurrence: nil, timeZone: nil,
                events: events,
                endEvents: endEvents.isEmpty ? nil : endEvents,
                recurrences: recurrences,
                conditions: conditions.isEmpty ? nil : conditions,
                executeOnce: eventTrigger.executeOnce,
                activationState: activationState
            )
        }

        return AutomationTriggerModel(
            type: "unknown",
            fireDate: nil, recurrence: nil, timeZone: nil,
            events: nil, endEvents: nil, recurrences: nil, conditions: nil,
            executeOnce: nil, activationState: nil
        )
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = ["type": .string(type)]
        if let v = fireDate { obj["fireDate"] = .string(v) }
        if let v = recurrence { obj["recurrence"] = .object(v.mapValues { .int($0) }) }
        if let v = timeZone { obj["timeZone"] = .string(v) }
        if let v = events { obj["events"] = .array(v.map { $0.toJSON() }) }
        if let v = endEvents { obj["endEvents"] = .array(v.map { $0.toJSON() }) }
        if let v = recurrences {
            obj["recurrences"] = .array(v.map { .object($0.mapValues { .int($0) }) })
        }
        if let v = conditions { obj["conditions"] = .array(v.map { $0.toJSON() }) }
        if let v = executeOnce { obj["executeOnce"] = .bool(v) }
        if let v = activationState { obj["activationState"] = .string(v) }
        // `conditions` is the predicate as it is, groups included, and the write
        // side builds groups. Relays before this flattened AND, OR and NOT into
        // one list and wrote every list as an AND, and never sent this: the
        // cloud and the web refuse to rewrite conditions read without it that
        // they cannot tell apart (see AutomationConditionModel).
        obj["conditionGroups"] = .bool(true)
        return .object(obj)
    }
}

struct AutomationModel {
    let id: String
    let name: String
    let isEnabled: Bool
    let trigger: AutomationTriggerModel
    let actions: [AutomationActionModel]
    let lastFireDate: String?
    let homeId: String

    init(from trigger: HMTrigger, homeId: String) {
        self.id = trigger.uniqueIdentifier.uuidString
        self.name = trigger.name
        self.isEnabled = trigger.isEnabled
        self.trigger = AutomationTriggerModel.from(trigger: trigger)
        self.homeId = homeId

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        self.lastFireDate = trigger.lastFireDate.map { formatter.string(from: $0) }

        // Walk action sets → actions → HMCharacteristicWriteAction
        var allActions: [AutomationActionModel] = []
        for actionSet in trigger.actionSets {
            for action in actionSet.actions {
                if let writeAction = action as? HMCharacteristicWriteAction<NSCopying> {
                    allActions.append(AutomationActionModel(from: writeAction))
                }
            }
        }
        self.actions = allActions
    }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "isEnabled": .bool(isEnabled),
            "trigger": trigger.toJSON(),
            "actions": .array(actions.map { $0.toJSON() }),
            "homeId": .string(homeId)
        ]
        if let v = lastFireDate { obj["lastFireDate"] = .string(v) }
        return .object(obj)
    }
}

// MARK: - Result Models

struct ControlResult: Codable {
    let success: Bool
    let accessoryId: String
    let characteristic: String
    let newValue: String

    func toJSON() -> JSONValue {
        .object([
            "success": .bool(success),
            "accessoryId": .string(accessoryId),
            "characteristic": .string(characteristic),
            "newValue": .string(newValue)
        ])
    }
}

struct ExecuteResult: Codable {
    let success: Bool
    let sceneId: String

    func toJSON() -> JSONValue {
        .object([
            "success": .bool(success),
            "sceneId": .string(sceneId)
        ])
    }
}

// MARK: - Errors

enum HomeKitError: LocalizedError {
    case homeNotFound(String)
    case roomNotFound(String)
    case accessoryNotFound(String)
    case sceneNotFound(String)
    case characteristicNotFound(String)
    case characteristicNotWritable(String)
    case invalidId(String)
    case invalidRequest(String)
    case readFailed(Error)
    case writeFailed(Error)
    case sceneExecutionFailed(Error)
    case sceneCreationFailed(Error)
    case sceneUpdateFailed(Error)
    case sceneDeletionFailed(Error)
    case automationNotFound(String)
    case automationCreationFailed(Error)
    case automationUpdateFailed(Error)
    case automationDeletionFailed(Error)

    /// The canonical guidance for HMError.insufficientPrivileges — the Mac's
    /// Apple ID lacks edit access in Apple Home. Wording mirrors the cloud
    /// server (homekit_errors.py) and web app (homekit-errors.ts).
    static let insufficientPrivilegesMessage =
        "The relay's Apple ID doesn't have permission to edit this home, so HomeKit " +
        "automations can't be created or changed. In the Apple Home app, open Home Settings, " +
        "tap the relay user, and enable \"Add & Edit Accessories\" " +
        "(called \"Allow Editing\" on older iOS and macOS versions)."

    /// The underlying HomeKit error, for cases that wrap one.
    private var wrappedError: Error? {
        switch self {
        case .readFailed(let error), .writeFailed(let error), .sceneExecutionFailed(let error),
             .sceneCreationFailed(let error), .sceneUpdateFailed(let error),
             .sceneDeletionFailed(let error),
             .automationCreationFailed(let error), .automationUpdateFailed(let error),
             .automationDeletionFailed(let error):
            return error
        default:
            return nil
        }
    }

    private static func isInsufficientPrivileges(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == HMErrorDomain
            && nsError.code == HMError.Code.insufficientPrivileges.rawValue
    }

    /// True when the wrapped HomeKit error is the missing edit-permission case.
    var isInsufficientPrivileges: Bool {
        guard let wrapped = wrappedError else { return false }
        return Self.isInsufficientPrivileges(wrapped)
    }

    var errorDescription: String? {
        if isInsufficientPrivileges {
            return Self.insufficientPrivilegesMessage
        }
        switch self {
        case .homeNotFound(let id):
            return "Home not found: \(id)"
        case .roomNotFound(let id):
            return "Room not found: \(id)"
        case .accessoryNotFound(let id):
            return "Accessory not found: \(id)"
        case .sceneNotFound(let id):
            return "Scene not found: \(id)"
        case .characteristicNotFound(let type):
            return "Characteristic not found: \(type)"
        case .characteristicNotWritable(let type):
            return "Characteristic not writable: \(type)"
        case .invalidId(let id):
            return "Invalid ID format: \(id)"
        case .invalidRequest(let message):
            return "Invalid request: \(message)"
        case .readFailed(let error):
            return "Read failed: \(error.localizedDescription)"
        case .writeFailed(let error):
            return "Write failed: \(error.localizedDescription)"
        case .sceneExecutionFailed(let error):
            return "Scene execution failed: \(error.localizedDescription)"
        case .sceneCreationFailed(let error):
            return "Scene creation failed: \(error.localizedDescription)"
        case .sceneUpdateFailed(let error):
            return "Scene update failed: \(error.localizedDescription)"
        case .sceneDeletionFailed(let error):
            return "Scene deletion failed: \(error.localizedDescription)"
        case .automationNotFound(let id):
            return "Automation not found: \(id)"
        case .automationCreationFailed(let error):
            return "Automation creation failed: \(error.localizedDescription)"
        case .automationUpdateFailed(let error):
            return "Automation update failed: \(error.localizedDescription)"
        case .automationDeletionFailed(let error):
            return "Automation deletion failed: \(error.localizedDescription)"
        }
    }

    var code: String {
        if isInsufficientPrivileges {
            return "INSUFFICIENT_HOMEKIT_PRIVILEGES"
        }
        switch self {
        case .homeNotFound:
            return "HOME_NOT_FOUND"
        case .roomNotFound:
            return "ROOM_NOT_FOUND"
        case .accessoryNotFound:
            return "ACCESSORY_NOT_FOUND"
        case .sceneNotFound:
            return "SCENE_NOT_FOUND"
        case .characteristicNotFound:
            return "CHARACTERISTIC_NOT_FOUND"
        case .characteristicNotWritable:
            return "CHARACTERISTIC_NOT_WRITABLE"
        case .invalidId:
            return "INVALID_ID"
        case .invalidRequest:
            return "INVALID_REQUEST"
        case .readFailed:
            return "READ_FAILED"
        case .writeFailed:
            return "WRITE_FAILED"
        case .sceneExecutionFailed:
            return "SCENE_EXECUTION_FAILED"
        case .sceneCreationFailed:
            return "SCENE_CREATION_FAILED"
        case .sceneUpdateFailed:
            return "SCENE_UPDATE_FAILED"
        case .sceneDeletionFailed:
            return "SCENE_DELETION_FAILED"
        case .automationNotFound:
            return "AUTOMATION_NOT_FOUND"
        case .automationCreationFailed:
            return "AUTOMATION_CREATION_FAILED"
        case .automationUpdateFailed:
            return "AUTOMATION_UPDATE_FAILED"
        case .automationDeletionFailed:
            return "AUTOMATION_DELETION_FAILED"
        }
    }
}
