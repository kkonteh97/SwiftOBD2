![EVMSwiftOBD2](Sources/Assets/Glossy%20EVMSwiftOBD2%20metallic%20wordmark.png)

[![Version](https://img.shields.io/github/v/tag/valexa/EVMSwiftOBD2?sort=semver&label=version)](https://github.com/valexa/EVMSwiftOBD2/releases) [![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://github.com/valexa/EVMSwiftOBD2/blob/main/LICENSE) [![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg)](http://makeapullrequest.com) ![Platform](https://img.shields.io/badge/platform-iOS%20%7C%20macOS-lightgrey) ![Swift Version](https://img.shields.io/badge/swift-5.7+-orange) ![iOS Version](https://img.shields.io/badge/iOS-14.0+-blue) ![macOS Version](https://img.shields.io/badge/macOS-12.0+-blue)

[![GitHub stars](https://img.shields.io/github/stars/valexa/EVMSwiftOBD2?style=social)](https://github.com/valexa/EVMSwiftOBD2/stargazers) [![GitHub forks](https://img.shields.io/github/forks/valexa/EVMSwiftOBD2?style=social)](https://github.com/valexa/EVMSwiftOBD2/network/members) [![GitHub contributors](https://img.shields.io/github/contributors/valexa/EVMSwiftOBD2)](https://github.com/valexa/EVMSwiftOBD2/graphs/contributors) [![GitHub last commit](https://img.shields.io/github/last-commit/valexa/EVMSwiftOBD2)](https://github.com/valexa/EVMSwiftOBD2/commits/main)

---

**EVMSwiftOBD2** is an actively maintained Swift package for communicating with vehicles through ELM327 and STN-compatible OBD-II adapters over Bluetooth LE, Apple MFi Bluetooth Classic (iOS), Wi-Fi TCP, and USB Serial. It powers [EvmetricsOBD](https://evmetrics.co.uk/obd/) on iOS and macOS and is forked from [kkonteh97/SwiftOBD2](https://github.com/kkonteh97/SwiftOBD2) by Kemo Konteh.

> **Module name:** The Swift package library and import name remain `SwiftOBD2` (`import SwiftOBD2`) for drop-in compatibility.

## Quick Start

```swift
import SwiftOBD2

let obdService = OBDService(connectionType: .bluetooth)
obdService.onConnectionStateChanged = { state in
    print("State: \(state)")
}

let info = try await obdService.startConnection()
print("Protocol: \(info.obdProtocol?.description ?? "Unknown")")

let readings = try await obdService.requestPIDs(
    [.mode1(.rpm), .mode1(.speed), .mode1(.coolantTemp)],
    unit: .metric
)
print("RPM: \(readings[.mode1(.rpm)]?.value ?? 0)")
```

### Requirements

- iOS 14.0+ / macOS 12.0+
- Xcode 14.0+
- Swift 5.7+ (`swift-tools-version: 5.7.1`)

---

## Installation

### Swift Package Manager (`Package.swift`)

```swift
dependencies: [
    .package(url: "https://github.com/valexa/EVMSwiftOBD2.git", from: "1.0.0")
]
```

Then add `"SwiftOBD2"` to your target's dependencies. Use `branch: "develop"` if you want the latest unreleased changes.

### Xcode

1. Open your iOS or macOS project in Xcode.
2. Go to **File > Add Package Dependencies...** and enter `https://github.com/valexa/EVMSwiftOBD2`.
3. Add the **SwiftOBD2** library product to your app target.

### Permissions and Capabilities

- **Bluetooth LE**: add `NSBluetoothAlwaysUsageDescription` to `Info.plist`. For background updates or state restoration, enable **Uses Bluetooth LE Accessories** under Background Modes.
- **Bluetooth Classic MFi (iOS)**: add the adapter manufacturer's protocol string(s) to `UISupportedExternalAccessoryProtocols` in `Info.plist`. App Review requires your app to be enrolled in the adapter maker's Apple MFi Product Plan (PPID). If no protocol strings are declared, MFi stays off cleanly.
- **USB Serial (iOS, MFi)**: add `com.scantool.stnobd` to `UISupportedExternalAccessoryProtocols` in `Info.plist` (requires MFi entitlement for App Store distribution).
- **USB Serial (macOS)**: no entitlement is required for POSIX `termios` serial access. Assign the selected `/dev/tty.*` device path to `ConfigurationService.shared.serialPath`.

---

## Key Features

### Connection Management & Retries

- Supports four transports via `ConnectionType`: `.bluetooth` (BLE), `.bluetoothMFi` (Apple MFi Bluetooth Classic on iOS; falls back to BLE on macOS), `.wifi` (TCP), and `.serial` (iOS MFi USB / macOS POSIX serial).
- Handles ELM327 initialisation (`ATZ`, `ATE0`, `ATL0`, `ATS0`, `ATH1`, protocol detection) and vehicle handshake automatically.
- Tracks `ConnectionState`: `.disconnected`, `.connecting`, `.connectedToAdapter`, `.connectedToVehicle`, `.error`.
- Exposes both plain Swift closure callbacks (for `@Observable` / non-Combine apps) and `@Published` Combine properties.
- Performs one automatic retry on transient transport drops during `startConnection`, while propagating definitive failures immediately (classified via `OBDService.isWorthRetrying(_:)`, e.g. `noProtocolFound`, `ignitionOff`, `noOBDService`, `MFiAccessoryError`, `CancellationError`).
- `OBDServiceError` conforms to `LocalizedError` so underlying transport and protocol errors surface readable descriptions.

### Apple MFi Bluetooth Classic Transport (iOS)

![iOS ExternalAccessory MFi](https://img.shields.io/badge/iOS-ExternalAccessory%20MFi-black)

`ConnectionType.bluetoothMFi` connects to MFi-certified Bluetooth Classic adapters (such as OBDLink MX+ and vLinker FS/MS) through `ExternalAccessory`:

- **`MFiProtocol.declared(in:)`** reads `UISupportedExternalAccessoryProtocols` from `Info.plist` in preference order; no adapter protocol strings are hardcoded in the library.
- **`MFiAccessoryBrowser.shared`** (`@MainActor`) tracks connected accessories, fires `onAccessoriesChanged`, and presents the system pairing sheet via `showPicker(nameFilter:)`.
- **`ExternalAccessoryDevice`** is a `Sendable`, `Hashable`, `Identifiable` value snapshot of `EAAccessory` with `adapterInfo(protocolString:)` mapped to the same keys as BLE Device Information Service (`Name`, `Manufacturer`, `Model`, `Serial Number`, `Hardware Revision`, `Firmware Revision`, `Protocol`).
- **`ConfigurationService.shared.mfiAccessorySerial`** lets callers pin a preferred adapter by serial number when multiple accessories are connected.
- **`MFiAccessoryError`** reports `.noDeclaredProtocols`, `.noAccessory`, `.sessionFailed(protocolString:)`, and `.commandInFlight`.

### BLE Reliability & Adapter Compatibility

- **Explicit discovery & restoration**: Bluetooth power-on never auto-scans or silently steals focus to a previously seen adapter; `willRestoreState` defers `discoverServices` until CoreBluetooth reports `.poweredOn`, and `retrievePeripheral(identifier:)` supports no-scan pending reconnects for a saved peripheral UUID.
- **Stable advertised names**: `onAdvertisedNameUpdated` delivers each peripheral's firmware-fixed advertisement local name separately from `CBPeripheral.name` (which iOS may overwrite with the GAP device name).
- **Write-type & MTU handling**: `2AF1` (`18F0` service, e.g. Vgate iCar Pro BLE) prefers `.withoutResponse` when advertised; standard `FFE1` / `FFF2` characteristics prefer `.withResponse` and fall back to `.withoutResponse` when only that property is advertised. Outbound commands are split into MTU-sized chunks (minimum 20 bytes), and both `.notify` and `.indicate` characteristics are subscribed.
- **Non-OBD fast fail**: connecting to a Bluetooth peripheral that exposes no supported OBD service (`FFE0`, `FFF0`, `18F0`) or no usable read/write characteristics fails immediately with `BLEManagerError.noOBDService` instead of waiting for a timeout or retrying.
- **Device Information Service (`0x180A`)**: reads manufacturer, model, serial, hardware/firmware/software revisions, system ID, and IEEE certification and publishes them via `adapterInfo` / `onAdapterInfoUpdated`.
- **ISSC/Microchip Transparent UART**: recognised and skipped cleanly to prevent spurious unknown-characteristic logs on RN4870/ISP1807 modules.

### Wi-Fi TCP & USB Serial

- **Wi-Fi (`WifiManager`)**: configurable via `ConfigurationService.shared.wifiHost` (default `192.168.0.10`) and `.wifiPort` (default `35000`). Handles `ATZ` reset disconnects by closing, waiting 1.5s, reconnecting, and returning a synthetic `ELM327 v2.1` so init continues seamlessly. Accumulates multi-segment TCP reads until the `>` prompt arrives and guards continuations with `ResumeOnce` / `ConnectOnce`.
- **iOS USB Serial (`SerialManager`)**: connects to MFi USB adapters over `com.scantool.stnobd` via `ExternalAccessory`.
- **macOS POSIX Serial (`MacSerialManager`)**: connects to any `/dev/tty.*` USB-to-serial adapter via POSIX file descriptors and `termios`, auto-probing baud rates in order `115200 → 38400 → 57600 → 9600`.

### 29-bit CAN, Multi-ECU & Protocol Safety

- **29-bit CAN framing**: Protocols 7 and 9 (`ISO 15765-4` 29-bit 500k/250k) parse 29-bit headers without 11-bit padding corruption.
- **Deterministic multi-ECU selection**: single-PID reads, VIN reads, status reads, freeze frames, and batched PID reads select the primary ECU response (matching PID echo and lowest source address) rather than arbitrary dictionary order.
- **Safe manual protocol sweep**: when auto-protocol (`ATSP0`) fails, the fallback sweep probes standard passenger-car OBD-II protocols only and excludes SAE J1939 (`protocolA`) and user CAN (`protocolB`, `protocolC`) so it does not inject error frames onto the bus.
- **Mid-session protocol switching**: `switchProtocol(_:)` sends `ATSPn` and reasserts `ATH1` without dropping the adapter connection.

### 6-PID Mode 01 Request Chunking

`requestPIDs(_:unit:)` splits requests larger than 6 PIDs (`OBDService.maxPIDsPerRequest = 6`) into SAE J1979-compliant CAN Mode 01 queries (1 mode byte + up to 6 PID bytes per 7-byte CAN frame) and merges all decoded measurements into a single dictionary, continuing cleanly if an individual chunk returns no data.

### Mode 02 Freeze Frame

`requestFreezeFrame(_:frame:)` queries `02 <PID> <frame#>` (default frame `0`) for a list of `OBDCommand.Mode1` PIDs and decodes each captured value with its Mode 01 decoder, omitting PIDs the ECU did not record.

### Trouble Codes (Mode 03 / 07 / 0A & UDS Service `$19`)

- **`scanForTroubleCodes()`** reads Mode `03` (`.confirmed`), Mode `07` (`.pending`), and Mode `0A` (`.permanent`), tags each `TroubleCode` with its `DTCStatus`, and merges duplicates per ECU by priority (`permanent > confirmed > pending > historical`). Properly strips CAN DTC count bytes and legacy `43 00` placeholders.
- **`scanForUDSDTCs(header:receiveFilter:)`** targets a specific ECU via `ATSH<header>` (and optional `ATCRA<receiveFilter>`), queries UDS Service `$19 $02` with status mask `AF` (falling back to `FF` if refused), filters out "test not completed" entries, appends the ISO 14229 failure-type byte (`-XX`), and maps the status byte to `DTCStatus`.
- **`clearTroubleCodes()`** sends Mode `04` to clear stored DTCs.

### CAN Bus Monitor Mode

`sendMonitorCommandInternal(_:duration:)` puts the ELM327 into streaming monitor mode (such as `"AT MA"` or `"AT MT hh"`) for a fixed duration and returns captured CAN frames across BLE, Wi-Fi, and Serial. On BLE, a bare carriage return is sent when the window closes and the `STOPPED>` acknowledgment is drained before returning.

### Expanded Mode 1 PIDs & Decoder Reliability

- Mode 1 covers SAE J1979 PIDs `0x00` through `0xC8` (groups A through G).
- `Status` (PID `0101`) exposes `MIL`, `dtcCount`, `ignitionType`, all 11 readiness monitors (`StatusTest`), and a public `init()`.
- Multi-byte UAS decoders enforce `minBytes: 2` to reject 1-byte unsupported default responses (such as `0x11`).
- Includes `CVNDecoder` (Mode `0906`), `UAS` `0x34` (`UnitDuration.minutes`), safe collection subscripting, and signed two's-complement decoding.

### Structured Logging (`OBDLogger` & Callbacks)

- **`OBDLogger.shared`** routes structured OSLog output across categories (`connection`, `communication`, `parsing`, `service`, `bluetooth`, `wifi`, `protocol`, `performance`, `error`). Configure with `isLoggingEnabled` and `minimumLogLevel`.
- **`OBDService.onLog`** and **`OBDServiceDelegate.logMessage(_:)`** surface live init, protocol detection, and optional command logs to your app UI.
- Set `ConfigurationService.shared.obdCommandLogging = true` to log every command and raw response, and `serialVerboseLogging = true` for verbose serial byte logs.

### Swift Concurrency (`Sendable`)

`OBDCommand` (and its nested mode enums), `ConnectionState`, `TroubleCode`, `DTCStatus`, `ECUID`, and `ExternalAccessoryDevice` conform to `Sendable`. `OBDService` and `ConfigurationService` carry `@unchecked Sendable`.

---

## `ConfigurationService` Settings

All values are persisted in `UserDefaults.standard` via `ConfigurationService.shared`:

| Property | Key | Default | Description |
|---|---|---|---|
| `connectionType` | `connectionType` | `.bluetooth` | Active transport (`ConnectionType`) |
| `wifiHost` | `wifiHost` | `"192.168.0.10"` | Wi-Fi adapter IP address |
| `wifiPort` | `wifiPort` | `"35000"` | Wi-Fi adapter TCP port |
| `serialPath` | `serialPath` | `""` | macOS serial device path (e.g. `/dev/tty.usbserial-110`) |
| `mfiAccessorySerial` | `mfiAccessorySerial` | `nil` | Preferred Apple MFi adapter serial number |
| `serialVerboseLogging` | `serialVerboseLogging` | `false` | Log verbose serial read/write traffic |
| `obdCommandLogging` | `obdCommandLogging` | `false` | Log every OBD command and raw response |

---

## `OBDService` Public API Overview

**Closure callbacks (no Combine required):**
- `onConnectionStateChanged: ((ConnectionState) -> Void)?`
- `onPeripheralsUpdated: (([CBPeripheral]) -> Void)?`
- `onScanningChanged: ((Bool) -> Void)?`
- `onAdapterInfoUpdated: (([String: String]) -> Void)?`
- `onAdvertisedNameUpdated: ((UUID, String) -> Void)?`
- `onLog: ((String) -> Void)?`

**Combine `@Published` properties:**
- `connectionState: ConnectionState`
- `isScanning: Bool`
- `connectedPeripheral: CBPeripheral?`
- `peripherals: [CBPeripheral]`
- `adapterInfo: [String: String]`
- `connectionType: ConnectionType`

**Key methods:**
- `startConnection(preferedProtocol:timeout:peripheral:) async throws -> OBDInfo`
- `stopConnection()`
- `scanForPeripherals() async throws`
- `retrievePeripheral(identifier:) async -> CBPeripheral?`
- `switchProtocol(_:) async throws`
- `sendCommand(_:) async throws -> Result<DecodeResult, DecodeError>`
- `requestPIDs(_:unit:) async throws -> [OBDCommand: MeasurementResult]`
- `startContinuousUpdates(_:unit:interval:) -> AnyPublisher<[OBDCommand: MeasurementResult], Error>`
- `getSupportedPIDs() async -> [OBDCommand]`
- `getStatus() async throws -> Result<DecodeResult, DecodeError>`
- `requestFreezeFrame(_:frame:) async -> [OBDCommand.Mode1: MeasurementResult]`
- `scanForTroubleCodes() async throws -> [ECUID: [TroubleCode]]`
- `scanForUDSDTCs(header:receiveFilter:) async throws -> [TroubleCode]`
- `clearTroubleCodes() async throws`
- `sendCommandInternal(_:retries:) async throws -> [String]`
- `sendMonitorCommandInternal(_:duration:) async throws -> [String]`
- `OBDService.isWorthRetrying(_:) -> Bool`

---

## Code Example (`@Observable` + `async/await`)

```swift
import CoreBluetooth
import Observation
import SwiftOBD2

@Observable
@MainActor
final class OBDViewModel {
    var connectionState: ConnectionState = .disconnected
    var peripherals: [CBPeripheral] = []
    var advertisedNames: [UUID: String] = [:]
    var measurements: [OBDCommand: MeasurementResult] = [:]
    var logs: [String] = []

    private let obdService = OBDService(connectionType: .bluetooth)

    init() {
        obdService.onConnectionStateChanged = { [weak self] state in
            self?.connectionState = state
        }
        obdService.onPeripheralsUpdated = { [weak self] list in
            self?.peripherals = list
        }
        obdService.onAdvertisedNameUpdated = { [weak self] id, name in
            self?.advertisedNames[id] = name
        }
        obdService.onLog = { [weak self] line in
            self?.logs.append(line)
        }
    }

    func scan() async throws {
        try await obdService.scanForPeripherals()
    }

    func connect(to peripheral: CBPeripheral? = nil) async throws {
        let info = try await obdService.startConnection(
            preferedProtocol: .protocol6,
            timeout: 10,
            peripheral: peripheral
        )
        print("Connected: \(info.obdProtocol?.description ?? "Unknown")")
    }

    func pollLiveMetrics() async throws {
        // Lists longer than 6 PIDs are automatically chunked into SAE J1979 frames
        measurements = try await obdService.requestPIDs(
            [
                .mode1(.rpm), .mode1(.speed), .mode1(.coolantTemp),
                .mode1(.engineLoad), .mode1(.intakeTemp), .mode1(.throttlePos),
                .mode1(.controlModuleVoltage)
            ],
            unit: .metric
        )
    }

    func readAllFaults(udsHeader: String? = nil, receiveFilter: String? = nil) async throws -> [TroubleCode] {
        let obdDTCs = try await obdService.scanForTroubleCodes().values.flatMap { $0 }
        guard let udsHeader else { return obdDTCs }
        let udsDTCs = try await obdService.scanForUDSDTCs(header: udsHeader, receiveFilter: receiveFilter)
        return obdDTCs + udsDTCs
    }

    func disconnect() {
        obdService.stopConnection()
    }
}
```

> If your app uses Combine, `OBDService` still conforms to `ObservableObject` and exposes `@Published` properties and `startContinuousUpdates(_:unit:interval:)`.

---

## Supported Connection Types

| Type | `ConnectionType` | Platform | Adapter Examples |
|---|---|---|---|
| Bluetooth LE | `.bluetooth` | iOS, macOS | OBDLink CX, Vgate iCar Pro BLE, Veepeak BLE, Carista BLE, generic `FFE0`/`FFF0`/`18F0` BLE adapters |
| Bluetooth Classic (MFi) | `.bluetoothMFi` | iOS (falls back to BLE on macOS) | OBDLink MX+, vLinker FS, vLinker MS (with declared `UISupportedExternalAccessoryProtocols`) |
| Wi-Fi TCP | `.wifi` | iOS, macOS | Veepeak Mini WiFi, generic Wi-Fi ELM327 adapters |
| USB Serial (MFi) | `.serial` | iOS | OBDLink EX (`com.scantool.stnobd`) |
| USB Serial (POSIX) | `.serial` | macOS | USB-to-serial ELM327/STN adapters at `/dev/tty.*` |

---

## Supported OBD Modes and Commands

| Mode | Description |
|---|---|
| Mode 01 | Live data: PIDs `0x00`–`0xC8` (full SAE J1979 range), readiness `Status` (`0101`), automatic 6-PID CAN chunking |
| Mode 02 | Freeze-frame snapshot (`requestFreezeFrame(_:frame:)`) |
| Mode 03 | Confirmed DTCs (`DTCStatus.confirmed`) |
| Mode 04 | Clear DTCs (`clearTroubleCodes()`) |
| Mode 06 | On-board monitoring test results (MIDs A–M) |
| Mode 07 | Pending DTCs (`DTCStatus.pending`) |
| Mode 09 | Vehicle information (VIN, calibration IDs, CVN) |
| Mode 0A | Permanent DTCs (`DTCStatus.permanent`) |
| UDS `$19` | Manufacturer-specific ECU DTCs via `scanForUDSDTCs(header:receiveFilter:)` with `DTCStatus` mapping |

---

## Troubleshooting

**Bluetooth LE connection fails immediately**
- Confirm `NSBluetoothAlwaysUsageDescription` is present in `Info.plist` and Bluetooth permission is granted.
- Verify the adapter is powered (OBD port powered / ignition on).
- If `BLEManagerError.noOBDService` is thrown, the selected Bluetooth device does not expose a supported OBD GATT service (`FFE0`, `FFF0`, or `18F0`).
- Prefer calling `scanForPeripherals()` and passing the user-selected `CBPeripheral` to `startConnection(peripheral:)`.

**Apple MFi Bluetooth Classic adapter is not listed or won't connect**
- Confirm the adapter's protocol string is listed verbatim in `Info.plist` under `UISupportedExternalAccessoryProtocols` (`MFiAccessoryError.noDeclaredProtocols` is thrown otherwise).
- Pair the adapter first in iOS Settings > Bluetooth or via `MFiAccessoryBrowser.shared.showPicker()`.

**Wi-Fi adapter times out during protocol detection**
- Some adapters need longer than 7 seconds on `SEARCHING...`; increase `timeout` in `startConnection` (15–20 seconds).
- Confirm `ConfigurationService.shared.wifiHost` and `.wifiPort` match your adapter.

**macOS serial adapter not found**
- Run `ls /dev/tty.*` in Terminal after connecting the cable and assign the path to `ConfigurationService.shared.serialPath` before calling `startConnection`.

**Unsupported PIDs return `.failure(.noData)`**
- Enable `ConfigurationService.shared.obdCommandLogging = true` and inspect raw responses via `onLog`.
- Multi-byte UAS decoders reject 1-byte placeholder replies (such as `0x11`) as `.failure(.noData)` rather than returning fabricated values.

**No data received from vehicle**
- Confirm the vehicle is OBD-II compatible and ignition is on.
- Omit `preferedProtocol` on first connect to let auto-detection and the safe OBD-II fallback sweep run.

### Getting Help

- [Start a discussion](https://github.com/valexa/EVMSwiftOBD2/discussions) for questions, bug reports, or adapter compatibility notes.
- Check out [EvmetricsOBD](https://evmetrics.co.uk/obd/) for a production app powered by EVMSwiftOBD2, or the upstream [SwiftOBD2App](https://github.com/kkonteh97/SwiftOBD2App) sample app.

---

## Contributing

Contributions are welcome! To contribute code:

1. Fork the repository.
2. Create a branch from `develop`.
3. Add or update unit tests and verify `swift test` passes.
4. Open a pull request against `develop`.

## License

Distributed under the MIT License. See [LICENSE](https://github.com/valexa/EVMSwiftOBD2/blob/main/LICENSE) for details.

---

## Support the Project

- **Star this repository** if EVMSwiftOBD2 helps your project.
- **Share adapter test reports** or start a topic in [Discussions](https://github.com/valexa/EVMSwiftOBD2/discussions).
- **Contribute code** via pull requests.

### Related Projects

- [EvmetricsOBD](https://evmetrics.co.uk/obd/) - EV, hybrid, petrol, and diesel OBD-II diagnostics app for iOS, iPadOS, macOS, CarPlay, and Android
- [SwiftOBD2](https://github.com/kkonteh97/SwiftOBD2) & [SwiftOBD2App](https://github.com/kkonteh97/SwiftOBD2App) - Upstream repository and sample iOS app

![EVMSwiftOBD2](Sources/Assets/playstore.jpg)
