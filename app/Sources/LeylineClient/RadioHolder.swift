// SPDX-License-Identifier: Apache-2.0

import Foundation
import LeylineProto

/// Who holds a radio the daemon cannot open, in the window's words. The daemon marks such a radio
/// IN_USE with the feature `held_externally`, and where it could identify the holder (macOS) adds
/// `held_by` (the process name) and `held_by_pid`. A holder whose pid is the daemon's own is the
/// daemon keeping a stale handle, which a restart of the engine clears; a holder named `leylined`
/// with another pid is a second daemon. The daemon's refusal (`DEVICE_BUSY`) says the same in a
/// terminal's line; the window says it once, in these sentences, wherever the radio is shown.
public enum RadioHolder: Sendable, Equatable {
    /// A program that is not Leyline's, by its process name; its pid is not shown.
    case otherProgram(name: String, pid: Int64?)
    /// A `leylined` that is not the one the window is connected to.
    case secondDaemon(pid: Int64?)
    /// The connected daemon itself, on a handle it no longer uses.
    case staleHandle
    /// Held, but the daemon could not say by what.
    case unknown

    /// The process name a daemon reports for itself in `held_by`.
    public static let daemonProcessName = "leylined"

    /// The holder of `d`, or nil when no other program holds it. `daemonPID` is the connected
    /// daemon's (`DaemonInfo.pid`), 0 when not known.
    public init?(_ d: Leyline_V1_DeviceDescriptor, daemonPID: Int64) {
        guard Self.isHeldExternally(d) else { return nil }
        let name = Self.text(d, "held_by")
        let pid = Self.integer(d, "held_by_pid")
        if let pid, daemonPID > 0, pid == daemonPID {
            self = .staleHandle
        } else if name == Self.daemonProcessName {
            self = .secondDaemon(pid: pid)
        } else if let name {
            self = .otherProgram(name: name, pid: pid)
        } else {
            self = .unknown
        }
    }

    /// Whether the daemon reports another program holding the radio.
    public static func isHeldExternally(_ d: Leyline_V1_DeviceDescriptor) -> Bool {
        guard d.state == .inUse, case .flag(true)? = d.features["held_externally"]?.value else {
            return false
        }
        return true
    }

    /// What is wrong and what to do, as one or two sentences about `radio`, the device's model.
    public func sentence(radio: String) -> String {
        let the = radio.isEmpty ? "the radio" : "the " + radio
        switch self {
        case .otherProgram(let name, _):
            return "\(name) is using \(the). Quit it, then try again."
        case .secondDaemon(let pid):
            let which = pid.map { " (pid \($0))" } ?? ""
            let quit = pid.map { "Quit leylined \($0) in Activity Monitor" } ?? "Quit it"
            return "A second Leyline engine\(which) is holding \(the). \(quit), then try again."
        case .staleHandle:
            return
                "The engine lost its hold on \(the). Restart the engine, or unplug the radio and plug it back in."
        case .unknown:
            return "Another program is using \(the). Quit it, then try again."
        }
    }

    /// `sentence(radio:)` for the device's own model, else its driver.
    public func sentence(for d: Leyline_V1_DeviceDescriptor) -> String {
        sentence(radio: d.model.isEmpty ? d.driver : d.model)
    }

    /// Whether a restart of the engine clears it: only the daemon's own stale handle. A second
    /// daemon or another program is untouched by restarting the one the window talks to.
    public var offersRestart: Bool { self == .staleHandle }

    /// The device menu's state line under the radio's name, in place of "connected, in use".
    public var stateWords: String {
        switch self {
        case .otherProgram(let name, _): "connected, in use by \(name)"
        case .secondDaemon: "connected, in use by a second engine"
        case .staleHandle: "connected, held by the engine"
        case .unknown: "connected, in use by another program"
        }
    }

    /// The button that restarts the engine, where `offersRestart`.
    public static let restartTitle = "Restart engine"

    /// The radio a refusal is about, when another program holds it: the error's target when it
    /// names a device, else `deviceID` (the radio the window acted on), else the one radio held.
    public static func heldDevice(
        target: String, deviceID: String?, in devices: [Leyline_V1_DeviceDescriptor]
    ) -> Leyline_V1_DeviceDescriptor? {
        if let d = devices.first(where: { $0.deviceID == target }) {
            return isHeldExternally(d) ? d : nil
        }
        if let id = deviceID, let d = devices.first(where: { $0.deviceID == id }) {
            return isHeldExternally(d) ? d : nil
        }
        return devices.first(where: isHeldExternally)
    }

    /// A refusal's reason as the window shows it: the holder's sentence for `DEVICE_BUSY` (or a
    /// failed job that carries no code) on a radio another program holds, else the daemon's
    /// message, else its code.
    public static func reason(
        code: String, message: String, target: String = "", deviceID: String?,
        devices: [Leyline_V1_DeviceDescriptor], daemonPID: Int64
    ) -> String {
        let raw = message.isEmpty ? code : message
        guard code == "DEVICE_BUSY" || code.isEmpty,
            let d = heldDevice(target: target, deviceID: deviceID, in: devices),
            let holder = RadioHolder(d, daemonPID: daemonPID)
        else { return raw }
        return holder.sentence(for: d)
    }

    /// Whether a refusal says nothing the window does not already: `DEVICE_BUSY` on a radio
    /// another program holds, whose holder the device chip, its tooltip and the device menu name.
    /// The window's own tune at launch and on reconnecting, which nobody asked for, is then only
    /// logged; a tune the person asked for still puts the sentence in the strip, where they look.
    public static func saysItself(
        _ e: LeylineError, deviceID: String?, devices: [Leyline_V1_DeviceDescriptor]
    ) -> Bool {
        e.code == "DEVICE_BUSY"
            && heldDevice(target: e.target, deviceID: deviceID, in: devices) != nil
    }

    /// `reason(code:message:…)` for a `LeylineError`.
    public static func reason(
        _ e: LeylineError, deviceID: String?, devices: [Leyline_V1_DeviceDescriptor],
        daemonPID: Int64
    ) -> String {
        reason(
            code: e.code, message: e.message, target: e.target, deviceID: deviceID,
            devices: devices, daemonPID: daemonPID)
    }

    private static func text(_ d: Leyline_V1_DeviceDescriptor, _ key: String) -> String? {
        guard case .text(let s)? = d.features[key]?.value, !s.isEmpty else { return nil }
        return s
    }

    private static func integer(_ d: Leyline_V1_DeviceDescriptor, _ key: String) -> Int64? {
        guard case .integer(let n)? = d.features[key]?.value, n > 0 else { return nil }
        return n
    }
}
