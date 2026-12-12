import Foundation
#if os(iOS)
import ExternalAccessory
#endif

// MARK: - Protocol strings

/// The ExternalAccessory protocol strings of the Apple MFi OBD adapters.
///
/// iOS only opens an `EASession` for a protocol string the app lists in its Info.plist under
/// `UISupportedExternalAccessoryProtocols`. That list is the source of truth for which adapters
/// the app talks to, and its order is the order of preference: `declared(in:)` reads it. The
/// constants here are for the app's own use (labels, analytics); nothing connects through a
/// string that isn't declared.
///
/// Add a string to the Info.plist only once the adapter maker has added the app to its Apple MFi
/// Product Plan, and only in a release whose App Review notes carry the Product Plan ID: App
/// Review rejects a declared protocol it can't match to a plan.
public enum MFiProtocol {
    /// OBD Solutions, OBDLink MX+ (Product Plan 221699-0001).
    public static let obdLink = "com.obdlink"
    /// Vgate, vLinker FS and vLinker MS (Product Plans 649626-099130, 649626-112572), as Vgate's
    /// parameters file `BT_WIFI_PARA_20240924` gives it. Vgate support's emails wrote it with a space
    /// after the dot; the file has none. Strings match character for character, so check it against
    /// what the adapter reports before declaring it.
    public static let vgate = "com.vgatemall"

    public static let infoPlistKey = "UISupportedExternalAccessoryProtocols"

    /// The protocol strings the app declares, in its Info.plist order. Empty while the app declares
    /// none, which keeps MFi support switched off.
    public static func declared(in bundle: Bundle = .main) -> [String] {
        declared(from: bundle.object(forInfoDictionaryKey: infoPlistKey))
    }

    static func declared(from value: Any?) -> [String] {
        guard let list = value as? [String] else { return [] }
        var seen = Set<String>()
        return list.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: - Accessory

/// A connected Apple MFi accessory, copied out of `EAAccessory` so it can cross threads and be
/// compared. `connectionID` changes on every connection: remember an adapter by
/// `serialNumber` (or `name` and `modelNumber`), never by `connectionID`.
public struct ExternalAccessoryDevice: Identifiable, Hashable, Sendable {
    public var id: Int { connectionID }

    public let connectionID: Int
    public let name: String
    public let manufacturer: String
    public let modelNumber: String
    public let serialNumber: String
    public let firmwareRevision: String
    public let hardwareRevision: String
    /// Every protocol string the accessory reports, declared by the app or not.
    public let protocolStrings: [String]

    public init(
        connectionID: Int,
        name: String,
        manufacturer: String,
        modelNumber: String,
        serialNumber: String,
        firmwareRevision: String,
        hardwareRevision: String,
        protocolStrings: [String]
    ) {
        self.connectionID = connectionID
        self.name = name
        self.manufacturer = manufacturer
        self.modelNumber = modelNumber
        self.serialNumber = serialNumber
        self.firmwareRevision = firmwareRevision
        self.hardwareRevision = hardwareRevision
        self.protocolStrings = protocolStrings
    }

    /// The first of `declared` this accessory speaks, matched exactly. Nil when it speaks none.
    public func protocolString(in declared: [String]) -> String? {
        declared.first { protocolStrings.contains($0) }
    }

    /// The accessory's details under the keys the BLE transport uses for its Device Information
    /// Service, plus `Name` and `Protocol`. Empty values are left out.
    public func adapterInfo(protocolString: String?) -> [String: String] {
        let pairs: [(String, String?)] = [
            ("Name", name),
            ("Manufacturer", manufacturer),
            ("Model", modelNumber),
            ("Serial Number", serialNumber),
            ("Hardware Revision", hardwareRevision),
            ("Firmware Revision", firmwareRevision),
            ("Protocol", protocolString),
        ]
        var info: [String: String] = [:]
        for (key, value) in pairs {
            if let value, !value.isEmpty { info[key] = value }
        }
        return info
    }

    /// Picks the accessory to connect to and the protocol to open it with.
    ///
    /// An accessory whose serial number is `preferredSerial` wins if it speaks a declared protocol.
    /// Otherwise the first accessory, in `declared` order, then by `connectionID`. Nil when no
    /// accessory speaks a declared protocol.
    public static func select(
        from accessories: [ExternalAccessoryDevice],
        declared: [String],
        preferredSerial: String? = nil
    ) -> (accessory: ExternalAccessoryDevice, protocolString: String)? {
        let usable = accessories.compactMap { accessory in
            accessory.protocolString(in: declared).map { (accessory: accessory, protocolString: $0) }
        }
        if let preferredSerial, !preferredSerial.isEmpty,
           let match = usable.first(where: { $0.accessory.serialNumber == preferredSerial }) {
            return match
        }
        return usable.min { lhs, rhs in
            let l = declared.firstIndex(of: lhs.protocolString) ?? .max
            let r = declared.firstIndex(of: rhs.protocolString) ?? .max
            return l != r ? l < r : lhs.accessory.connectionID < rhs.accessory.connectionID
        }
    }
}

#if os(iOS)
extension ExternalAccessoryDevice {
    public init(_ accessory: EAAccessory) {
        self.init(
            connectionID: accessory.connectionID,
            name: accessory.name,
            manufacturer: accessory.manufacturer,
            modelNumber: accessory.modelNumber,
            serialNumber: accessory.serialNumber,
            firmwareRevision: accessory.firmwareRevision,
            hardwareRevision: accessory.hardwareRevision,
            protocolStrings: accessory.protocolStrings
        )
    }
}
#endif
