@preconcurrency import CoreBluetooth
import Foundation
import Observation
import os
import TickCore

/// Talks to a Timeular tracker (the 8-sided ZEI) over Bluetooth LE and reports which side is up.
@MainActor @Observable
final class TimeularTracker: NSObject {
    enum State: Equatable {
        case unavailable(String)
        case notPaired
        case pairing
        case connecting
        case connected
    }

    private(set) var state: State = .notPaired
    /// The side last reported, shown in Settings so a side can be found by flipping the tracker.
    private(set) var currentSide: Int?
    private(set) var batteryPercent: Int?
    /// Why the last connection ended, if macOS said.
    private(set) var lastProblem: String?

    /// Called when the tracker is flipped to a side (1–8).
    @ObservationIgnored var onSide: (Int) -> Void = { _ in }

    private static let orientationService = CBUUID(string: "C7E70010-C847-11E6-8175-8C89A55D403C")
    private static let orientationCharacteristic = CBUUID(string: "C7E70012-C847-11E6-8175-8C89A55D403C")
    private static let batteryService = CBUUID(string: "180F")
    private static let batteryCharacteristic = CBUUID(string: "2A19")
    private static let savedKey = "timeularPeripheral"

    @ObservationIgnored private var central: CBCentralManager!
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var wantPairing = false
    @ObservationIgnored private let log = Logger(subsystem: "local.tick", category: "timeular")
    @ObservationIgnored private var awaitingInitialRead = false

    var isPaired: Bool { UserDefaults.standard.string(forKey: Self.savedKey) != nil }

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    /// Looks for a tracker in pairing mode and remembers the first one found.
    func beginPairing() {
        wantPairing = true
        guard central.state == .poweredOn else { return }
        disconnect()
        state = .pairing
        central.scanForPeripherals(withServices: nil)
    }

    func cancelPairing() {
        wantPairing = false
        central?.stopScan()
        refreshState()
    }

    func forget() {
        wantPairing = false
        central?.stopScan()
        disconnect()
        UserDefaults.standard.removeObject(forKey: Self.savedKey)
        currentSide = nil
        batteryPercent = nil
        refreshState()
    }

    private func disconnect() {
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        peripheral = nil
    }

    private func refreshState() {
        guard let central else { return }
        switch central.state {
        case .poweredOn:
            if wantPairing { state = .pairing } else if isPaired { state = peripheral?.state == .connected ? .connected : .connecting } else { state = .notPaired }
        case .poweredOff: state = .unavailable("Bluetooth is off")
        case .unauthorized: state = .unavailable("Bluetooth access denied: allow Tick in System Settings → Privacy & Security → Bluetooth")
        case .unsupported: state = .unavailable("Bluetooth is not available on this Mac")
        default: state = .unavailable("Waiting for Bluetooth…")
        }
    }

    /// (Re)issues the connection to the paired tracker. Safe to call at any time: a connect request
    /// without a timeout stays pending until the tracker is back in range.
    func reconnectSaved() {
        guard !wantPairing, central.state == .poweredOn,
              let text = UserDefaults.standard.string(forKey: Self.savedKey),
              let id = UUID(uuidString: text) else { return }
        if let old = peripheral { central.cancelPeripheralConnection(old) }
        guard let found = central.retrievePeripherals(withIdentifiers: [id]).first else {
            // Never forget the pairing on our own: look for the tracker by name instead.
            log.error("saved tracker not known to macOS, scanning")
            peripheral = nil
            central.scanForPeripherals(withServices: nil)
            return
        }
        peripheral = found
        found.delegate = self
        central.connect(found)
    }

    private static func looksLikeTimeular(_ name: String?) -> Bool {
        guard let name = name?.lowercased() else { return false }
        return name.contains("timeular") || name.contains("zei")
    }
}

extension TimeularTracker: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            log.info("bluetooth state \(central.state.rawValue)")
            if central.state == .poweredOn {
                if wantPairing { beginPairing() } else { reconnectSaved() }
            } else {
                // Connections do not survive Bluetooth going off; start clean when it is back.
                currentSide = nil
            }
            refreshState()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover found: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
            guard wantPairing || (isPaired && peripheral == nil),
                  Self.looksLikeTimeular(found.name) || Self.looksLikeTimeular(advertised)
                    || services.contains(Self.orientationService) else { return }
            central.stopScan()
            wantPairing = false
            log.info("adopting tracker \(found.identifier.uuidString)")
            peripheral = found
            found.delegate = self
            UserDefaults.standard.set(found.identifier.uuidString, forKey: Self.savedKey)
            state = .connecting
            central.connect(found)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect connected: CBPeripheral) {
        MainActor.assumeIsolated {
            lastProblem = nil
            connected.discoverServices([Self.orientationService, Self.batteryService])
            refreshState()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect failed: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            lastProblem = error?.localizedDescription
            log.error("connect failed: \(error?.localizedDescription ?? "?")")
            if peripheral === failed { central.connect(failed) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral gone: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            currentSide = nil
            if let error { lastProblem = error.localizedDescription }
            log.info("disconnected: \(error?.localizedDescription ?? "no error")")
            // Still paired: ask again, which waits until the tracker is back in range.
            if peripheral === gone, isPaired { central.connect(gone) }
            refreshState()
        }
    }
}

extension TimeularTracker: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            for service in peripheral.services ?? [] { peripheral.discoverCharacteristics(nil, for: service) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            for c in service.characteristics ?? [] {
                if c.uuid == Self.orientationCharacteristic {
                    peripheral.setNotifyValue(true, for: c)
                    // Remember the side it rests on now, without acting on it.
                    awaitingInitialRead = true
                    peripheral.readValue(for: c)
                } else if c.uuid == Self.batteryCharacteristic {
                    peripheral.readValue(for: c)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard error == nil, let byte = c.value?.first else { return }
            if c.uuid == Self.batteryCharacteristic {
                batteryPercent = Int(byte)
            } else if c.uuid == Self.orientationCharacteristic {
                let side = SideMap.side(fromOrientation: byte)
                let changed = side != currentSide
                currentSide = side
                // The first read only tells where it rests; it is not a flip.
                if awaitingInitialRead { awaitingInitialRead = false; return }
                if let side, changed { onSide(side) }
            }
        }
    }
}
