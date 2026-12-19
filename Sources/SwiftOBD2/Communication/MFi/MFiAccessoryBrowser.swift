#if os(iOS)
import ExternalAccessory
import Foundation

/// Watches the Apple MFi accessories connected to the device and lists those that speak a
/// protocol the app declares, for the app's adapter list. It works whatever the connection type,
/// so MFi adapters can be listed beside Bluetooth LE ones.
///
/// Main thread only. Changes arrive through `onAccessoriesChanged`, a plain callback (no Combine).
@MainActor
public final class MFiAccessoryBrowser {
    public static let shared = MFiAccessoryBrowser()

    /// Connected accessories that speak a declared protocol, by `connectionID`.
    public private(set) var accessories: [ExternalAccessoryDevice] = []
    public var onAccessoriesChanged: (([ExternalAccessoryDevice]) -> Void)?

    /// The protocol strings to list accessories for; the app's Info.plist list by default.
    public var declaredProtocols: [String] = MFiProtocol.declared() {
        didSet { refresh() }
    }

    private var observers: [NSObjectProtocol] = []

    public init() {}

    /// Starts listening for accessories connecting and disconnecting. Safe to call more than once.
    public func start() {
        guard observers.isEmpty else { return }
        EAAccessoryManager.shared().registerForLocalNotifications()
        let center = NotificationCenter.default
        for name in [Notification.Name.EAAccessoryDidConnect, .EAAccessoryDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            })
        }
        refresh()
    }

    /// Reads the connected accessories again.
    public func refresh() {
        let list = EAAccessoryManager.shared().connectedAccessories
            .map(ExternalAccessoryDevice.init)
            .filter { $0.protocolString(in: declaredProtocols) != nil }
            .sorted { $0.connectionID < $1.connectionID }
        guard list != accessories else { return }
        accessories = list
        onAccessoriesChanged?(list)
    }

    /// Shows the system sheet for pairing a Bluetooth MFi accessory. `nameFilter` limits it to
    /// names such as "vLinker" or "OBDLink". An accessory that is already connected counts as
    /// success. Throws `EABluetoothAccessoryPickerError` (`.resultCancelled` when the user closes
    /// the sheet, `.resultNotFound`, `.resultFailed`).
    public func showPicker(nameFilter: NSPredicate? = nil) async throws {
        start()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            EAAccessoryManager.shared().showBluetoothAccessoryPicker(withNameFilter: nameFilter) { error in
                if let pickerError = error as? EABluetoothAccessoryPickerError,
                   pickerError.code == .alreadyConnected {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        refresh()
    }
}
#endif
