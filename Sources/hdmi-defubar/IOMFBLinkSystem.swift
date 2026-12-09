import Darwin
import DefubarCore
import Foundation
import IOKit
import os

/// Reads and sets display link color modes through the private
/// IOMobileFramebuffer digital-out-mode API, as `~/git/best-display/g70b-rgbd`
/// did. Signatures were derived from the disassembly on macOS 26.6.1: Get
/// stores two ids (color element, timing element), Set takes the same pair,
/// GetSupported returns arrays of color and timing element dictionaries.
///
/// The symbols are looked up at run time instead of linking the private
/// framework, so a macOS update that removes them turns this feature off
/// (`isAvailable` false) rather than stopping the app from launching.
/// Not thread-safe; the coordinator uses it from one serial queue.
final class IOMFBLinkSystem: DisplayLinkSystem {
    private typealias OpenFn = @convention(c) (
        io_service_t, mach_port_t, UInt32, UnsafeMutablePointer<UnsafeMutableRawPointer?>
    ) -> kern_return_t
    private typealias GetModeFn = @convention(c) (
        UnsafeMutableRawPointer, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt32>
    ) -> kern_return_t
    private typealias SetModeFn = @convention(c) (
        UnsafeMutableRawPointer, UInt32, UInt32
    ) -> kern_return_t
    private typealias GetSupportedFn = @convention(c) (
        UnsafeMutableRawPointer,
        UnsafeMutablePointer<Unmanaged<CFArray>?>,
        UnsafeMutablePointer<Unmanaged<CFArray>?>
    ) -> kern_return_t

    private struct API {
        let open: OpenFn
        let getMode: GetModeFn
        let setMode: SetModeFn
        let getSupported: GetSupportedFn
    }

    /// An open framebuffer and the service it belongs to, which is kept
    /// retained while the framebuffer is in use. The framebuffer is a
    /// CoreFoundation object (type "IOMobileFramebuffer") returned retained
    /// by IOMobileFramebufferOpen; releasing it closes its IOKit connection.
    private struct Handle {
        let service: io_service_t
        let framebuffer: UnsafeMutableRawPointer

        func close() {
            Unmanaged<CFTypeRef>.fromOpaque(framebuffer).release()
            IOObjectRelease(service)
        }
    }

    private let api: API?
    /// Open framebuffers by registry entry id. A replugged display gets a new
    /// service and so a new entry; stale ones are dropped on lookup.
    private var handles: [UInt64: Handle] = [:]
    private let log = Logger(subsystem: "dk.ulrik.hdmi-defubar", category: "link")

    init() {
        api = Self.loadAPI()
        if api == nil {
            log.error("IOMobileFramebuffer digital-out-mode API not found; link color control off")
        }
    }

    deinit {
        handles.values.forEach { $0.close() }
    }

    var isAvailable: Bool { api != nil }

    func state(forMatchKey key: String) -> LinkState? {
        guard let api, let fb = framebuffer(forMatchKey: key) else { return nil }
        var color: UInt32 = 0
        var timing: UInt32 = 0
        guard api.getMode(fb, &color, &timing) == KERN_SUCCESS else { return nil }
        var colors: Unmanaged<CFArray>?
        var timings: Unmanaged<CFArray>?
        guard api.getSupported(fb, &colors, &timings) == KERN_SUCCESS,
              let array = colors?.takeUnretainedValue() as? [[String: Any]] else { return nil }
        // The arrays belong to the framebuffer object and are not released.
        return LinkState(currentID: color, timingID: timing,
                         supported: array.compactMap(LinkColorElement.init(dictionary:)))
    }

    func setColor(_ id: UInt32, timing: UInt32, forMatchKey key: String) -> Bool {
        guard let api, let fb = framebuffer(forMatchKey: key) else { return false }
        let result = api.setMode(fb, id, timing)
        log.notice("set color element \(id) timing \(timing) on \(key, privacy: .public): 0x\(String(result, radix: 16), privacy: .public)")
        return result == KERN_SUCCESS
    }

    // MARK: - Lookup

    private static func loadAPI() -> API? {
        let path = "/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer"
        guard let lib = dlopen(path, RTLD_LAZY),
              let open = dlsym(lib, "IOMobileFramebufferOpen"),
              let getMode = dlsym(lib, "IOMobileFramebufferGetDigitalOutMode"),
              let setMode = dlsym(lib, "IOMobileFramebufferSetDigitalOutMode"),
              let getSupported = dlsym(lib, "IOMobileFramebufferGetSupportedDigitalOutModes")
        else { return nil }
        return API(open: unsafeBitCast(open, to: OpenFn.self),
                   getMode: unsafeBitCast(getMode, to: GetModeFn.self),
                   setMode: unsafeBitCast(setMode, to: SetModeFn.self),
                   getSupported: unsafeBitCast(getSupported, to: GetSupportedFn.self))
    }

    /// Finds the display's framebuffer by hardware identity, never by
    /// enumeration order: `LegacyManufacturerID` and `SerialNumber` (or
    /// `ProductID` without a serial) form the same match key CoreGraphics'
    /// vendor, serial and model numbers do.
    private func framebuffer(forMatchKey key: String) -> UnsafeMutableRawPointer? {
        guard let api else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLCD2"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var live = Set<UInt64>()
        var found: UnsafeMutableRawPointer?
        while case let service = IOIteratorNext(iterator), service != 0 {
            var entryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &entryID)
            live.insert(entryID)
            guard found == nil, Self.matchKey(of: service) == key else {
                IOObjectRelease(service)
                continue
            }
            if let handle = handles[entryID] {
                found = handle.framebuffer
                IOObjectRelease(service)
                continue
            }
            var fb: UnsafeMutableRawPointer?
            if api.open(service, mach_task_self_, 0, &fb) == KERN_SUCCESS, let fb {
                handles[entryID] = Handle(service: service, framebuffer: fb)
                found = fb
            } else {
                log.error("could not open the framebuffer of \(key, privacy: .public)")
                IOObjectRelease(service)
            }
        }
        // Unplugged displays: Their registry entries are gone, so close
        // what was opened for them.
        for (entryID, handle) in handles where !live.contains(entryID) {
            handle.close()
            handles.removeValue(forKey: entryID)
        }
        return found
    }

    private static func matchKey(of service: io_service_t) -> String? {
        guard let attributes = IORegistryEntryCreateCFProperty(
                service, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
              let product = attributes["ProductAttributes"] as? [String: Any],
              let vendor = (product["LegacyManufacturerID"] as? NSNumber)?.uint32Value
        else { return nil }
        let serial = (product["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
        let model = (product["ProductID"] as? NSNumber)?.uint32Value ?? 0
        // External displays only: The built-in panel has no link to fix.
        return DisplayFingerprint(vendor: vendor, model: model, serial: serial, isBuiltin: false)
            .matchKey
    }
}
