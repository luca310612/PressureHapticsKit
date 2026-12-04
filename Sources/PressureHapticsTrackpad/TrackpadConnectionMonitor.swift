import AppKit
import Foundation
import IOKit.hid
import PressureHapticsCore

/// A live HID touchpad service, independently identified by I/O Registry ID.
public struct TrackpadHIDDevice: Sendable, Hashable, Identifiable {
    public let id: UInt64
    public let name: String
    public let transport: String?
}

/// Watches HID touchpad services and workspace power transitions.
/// HID registry IDs and OMS input IDs are distinct namespaces.
@MainActor
public final class TrackpadConnectionMonitor {
    public enum Event: Sendable, Hashable {
        case connected(TrackpadHIDDevice), disconnected(TrackpadHIDDevice)
        case willSleep, didWake
    }

    private var known: [UInt64: TrackpadHIDDevice] = [:]
    private var task: Task<Void, Never>?
    private let observers: PowerObservers
    public let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation

    public init() {
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        let sink = continuation
        observers = PowerObservers { sleeping in sink.yield(sleeping ? .willSleep : .didWake) }
        known = Dictionary(devices().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                self?.refresh()
            }
        }
    }

    deinit {
        task?.cancel()
        continuation.finish()
    }

    public func devices() -> [TrackpadHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: kHIDPage_Digitizer,
            kIOHIDDeviceUsageKey: kHIDUsage_Dig_TouchPad
        ] as CFDictionary)
        guard let devices = IOHIDManagerCopyDevices(manager) else { return [] }
        return (devices as NSSet).compactMap { value in
            let device = value as! IOHIDDevice
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id) == KERN_SUCCESS else { return nil }
            let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Touchpad"
            let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String
            return .init(id: id, name: name, transport: transport)
        }.sorted { $0.id < $1.id }
    }

    private func refresh() {
        let next = Dictionary(devices().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in known.keys.sorted() where next[id] == nil {
            if let device = known[id] { continuation.yield(.disconnected(device)) }
        }
        for id in next.keys.sorted() where known[id] == nil {
            if let device = next[id] { continuation.yield(.connected(device)) }
        }
        known = next
    }
}

private final class PowerObservers {
    private let center = NSWorkspace.shared.notificationCenter
    private let tokens: [any NSObjectProtocol]

    init(receive: @escaping @Sendable (Bool) -> Void) {
        tokens = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in receive(true) },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in receive(false) }
        ]
    }

    deinit {
        for token in tokens { center.removeObserver(token) }
    }
}

@MainActor
enum TrackpadPower {
    private static let monitor = TrackpadConnectionMonitor()
    private static let task = Task { @MainActor in
        for await event in monitor.events {
            switch event {
            case .willSleep:
                HapticOutputGuard.trackpad.setSuspended(true)
            case .didWake:
                HapticOutputGuard.trackpad.setSuspended(false)
            case .disconnected:
                HapticOutputGuard.trackpad.invalidatePendingOutput()
            case .connected:
                continue
            }
            TrackpadPressureHaptics.activeInstance?.resetForHardwareTransition()
        }
    }

    static func observe() { _ = task }
}
