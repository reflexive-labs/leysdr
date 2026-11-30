// SPDX-License-Identifier: GPL-3.0-or-later

// Who has a radio the daemon cannot open. A claim refused with "access" or "busy" says only that
// something holds the interface; on macOS the IORegistry says what. Every process that claims a
// USB interface through IOKit (libusb included) leaves an `AppleUSBHostInterfaceUserClient` under
// that `IOUSBHostInterface`, and its `IOUserClientCreator` property reads "pid 2273, leylined".
// Clients attached to the device itself (`AppleUSBHostDeviceUserClient`) are not holders: a
// browser or any libusb program that merely lists devices makes one.

import Foundation
#if canImport(IOKit)
import IOKit
#endif

/// The process that holds a radio's USB interface.
package struct USBHolder: Hashable, Sendable {
    package var pid: Int32
    package var name: String

    package init(pid: Int32, name: String) {
        self.pid = pid
        self.name = name
    }

    /// The process name a second daemon goes by.
    package static let daemonName = "leylined"

    /// The USB vendor id every HackRF board enumerates with (Great Scott Gadgets / OpenMoko).
    package static let hackrfVendorID = 0x1D50

    /// Parses an `IOUserClientCreator` value, `"pid 2273, leylined"`. Nil for anything else.
    package static func parseCreator(_ text: String) -> USBHolder? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("pid "), let comma = trimmed.firstIndex(of: ",") else { return nil }
        let number = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4) ..< comma].trimmingCharacters(in: .whitespaces)
        let name = trimmed[trimmed.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        guard let pid = Int32(number), pid > 0, !name.isEmpty else { return nil }
        return USBHolder(pid: pid, name: name)
    }

    /// The holder to name among the interface clients found: one that is not this process, when
    /// there is one, since a failed claim of our own can leave a stale client beside the real
    /// holder's; otherwise our own (the stale-handle case); nil when there are none.
    package static func choose(_ candidates: [USBHolder], ownPID: Int32) -> USBHolder? {
        candidates.first { $0.pid != ownPID } ?? candidates.first
    }

    /// The registry's lookup for a radio: the HackRF vendor id narrows a HackRF's search; an RTL-SDR
    /// dongle comes under many vendor ids, so its serial alone is matched.
    package static func lookup(serial: String, driver: String) -> USBHolder? {
        lookup(serial: serial, vendorIDs: driver == HackRFDevice.driverName ? [hackrfVendorID] : nil)
    }

    /// Finds the process holding an interface of the USB device whose serial number is `serial`
    /// (and, when given, whose vendor id is one of `vendorIDs`). Nil when nothing holds it, when
    /// the device is not found, and on every platform without IOKit.
    package static func lookup(serial: String, vendorIDs: Set<Int>? = nil) -> USBHolder? {
        guard !serial.isEmpty else { return nil }
        #if canImport(IOKit)
        return choose(interfaceClients(serial: serial, vendorIDs: vendorIDs), ownPID: getpid())
        #else
        return nil
        #endif
    }

    #if canImport(IOKit)
    private static func interfaceClients(serial: String, vendorIDs: Set<Int>?) -> [USBHolder] {
        var devices: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &devices) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(devices) }
        var found: [USBHolder] = []
        while case let device = IOIteratorNext(devices), device != 0 {
            defer { IOObjectRelease(device) }
            guard let s = property(device, "USB Serial Number") as? String,
                  s.caseInsensitiveCompare(serial) == .orderedSame else { continue }
            if let vendorIDs {
                guard let vendor = property(device, "idVendor") as? Int, vendorIDs.contains(vendor) else { continue }
            }
            found += children(of: device).flatMap { child -> [USBHolder] in
                defer { IOObjectRelease(child) }
                guard IOObjectConformsTo(child, "IOUSBHostInterface") != 0 else { return [] }
                return children(of: child).compactMap { client in
                    defer { IOObjectRelease(client) }
                    guard IOObjectConformsTo(client, "AppleUSBHostInterfaceUserClient") != 0,
                          let creator = property(client, "IOUserClientCreator") as? String else { return nil }
                    return parseCreator(creator)
                }
            }
        }
        return found
    }

    /// The direct children of `entry` in the service plane; the caller releases each.
    private static func children(of entry: io_registry_entry_t) -> [io_registry_entry_t] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [io_registry_entry_t] = []
        while case let child = IOIteratorNext(iterator), child != 0 { out.append(child) }
        return out
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    #endif

    /// The `DEVICE_BUSY` sentence for a radio nothing can open: who has it and what to do. `radio`
    /// is the descriptor's model ("HackRF Pro"); empty reads "radio".
    package static func heldMessage(radio: String, holder: USBHolder?, ownPID: Int32 = getpid()) -> String {
        let radio = radio.isEmpty ? "radio" : radio
        guard let holder else {
            return "another program has the \(radio) (rtl_tcp, SDR++, GQRX?); quit it and retry"
        }
        if holder.pid == ownPID {
            return "the daemon is holding a stale handle on the \(radio); restart the daemon or replug the radio"
        }
        if holder.name == daemonName {
            return "a second leylined (pid \(holder.pid)) has the \(radio); only one daemon should run. Quit it and retry"
        }
        return "\(holder.name) (pid \(holder.pid)) has the \(radio); quit it and retry"
    }

    /// The holder a descriptor's `held_by` / `held_by_pid` features name, if both are there.
    package init?(features: [String: FeatureValue]) {
        guard case .text(let name)? = features[Self.nameFeature], case .integer(let pid)? = features[Self.pidFeature],
              let pid32 = Int32(exactly: pid) else { return nil }
        self.init(pid: pid32, name: name)
    }

    /// The feature keys a held radio's descriptor names its holder under.
    package static let nameFeature = "held_by"
    package static let pidFeature = "held_by_pid"
}
