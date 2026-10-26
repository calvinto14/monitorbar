// DDC/CI engine for Apple Silicon.
// Adapted from MonitorControl (MIT License), Copyright © MonitorControl.
// @JoniVR, @theOneyouseek, @waydabber and others. Original:
// https://github.com/MonitorControl/MonitorControl (Support/Arm64DDC.swift)

import Foundation
import IOKit
import CoreGraphics

let DDC_ADDRESS: UInt8 = 0x37   // 7-bit DDC/CI I2C address
let DDC_DATA_ADDRESS: UInt8 = 0x51

enum VCP {
    static let brightness: UInt8 = 0x10
    static let contrast: UInt8 = 0x12
    static let volume: UInt8 = 0x62
    static let power: UInt8 = 0xD6
    static let input: UInt8 = 0x60
}

struct DDCService {
    let displayID: CGDirectDisplayID
    let service: UnsafeMutableRawPointer? // IOAVService
    let productName: String
    let manufacturerID: String
}

enum DDC {
    // MARK: - Read / Write

    static func read(_ service: UnsafeMutableRawPointer?, command: UInt8) -> (current: UInt16, max: UInt16)? {
        var send: [UInt8] = [command]
        var reply = [UInt8](repeating: 0, count: 11)
        guard communicate(service, send: &send, reply: &reply) else { return nil }
        let max = UInt16(reply[6]) * 256 + UInt16(reply[7])
        let current = UInt16(reply[8]) * 256 + UInt16(reply[9])
        return (current, max)
    }

    static func write(_ service: UnsafeMutableRawPointer?, command: UInt8, value: UInt16) -> Bool {
        var send: [UInt8] = [command, UInt8(value >> 8), UInt8(value & 255)]
        var reply: [UInt8] = []
        return communicate(service, send: &send, reply: &reply)
    }

    private static func communicate(_ service: UnsafeMutableRawPointer?, send: inout [UInt8], reply: inout [UInt8]) -> Bool {
        guard let service,
              let writeI2C = PrivateSymbols.IOAVServiceWriteI2C,
              let readI2C = PrivateSymbols.IOAVServiceReadI2C else { return false }
        var packet: [UInt8] = [UInt8(0x80 | (send.count + 1)), UInt8(send.count)] + send + [0]
        packet[packet.count - 1] = checksum(
            chk: send.count == 1 ? DDC_ADDRESS << 1 : DDC_ADDRESS << 1 ^ DDC_DATA_ADDRESS,
            data: &packet, start: 0, end: packet.count - 2)
        var success = false
        for _ in 0...4 { // retries
            usleep(10_000)
            for _ in 1...2 { writeI2C(service, UInt32(DDC_ADDRESS), UInt32(DDC_DATA_ADDRESS), &packet, UInt32(packet.count)) == 0 ? () : () }
            success = writeI2C(service, UInt32(DDC_ADDRESS), UInt32(DDC_DATA_ADDRESS), &packet, UInt32(packet.count)) == 0
            if !reply.isEmpty {
                usleep(40_000)
                if readI2C(service, UInt32(DDC_ADDRESS), 0, &reply, UInt32(reply.count)) == 0 {
                    success = checksum(chk: 0x50, data: &reply, start: 0, end: reply.count - 2) == reply[reply.count - 1]
                }
            }
            if success { return true }
            usleep(20_000)
        }
        return success
    }

    private static func checksum(chk: UInt8, data: inout [UInt8], start: Int, end: Int) -> UInt8 {
        var chkd = chk
        for i in start...end { chkd ^= data[i] }
        return chkd
    }

    // MARK: - Registry matching (match CGDirectDisplayID -> IOAVService)

    struct IOregService {
        var edidUUID: String = ""
        var manufacturerID: String = ""
        var productName: String = ""
        var serialNumber: Int64 = 0
        var ioDisplayLocation: String = ""
        var service: UnsafeMutableRawPointer?
        var serviceLocation: Int = 0
    }

    static func services(for displayIDs: [CGDirectDisplayID]) -> [DDCService] {
        let ioregServices = scanIoreg()
        var matches: [DDCService] = []
        var takenLocations: [Int] = []
        for displayID in displayIDs {
            var best: (Int, IOregService?) = (0, nil)
            for svc in ioregServices where !takenLocations.contains(svc.serviceLocation) {
                let score = matchScore(displayID: displayID, svc: svc)
                if score > best.0 { best = (score, svc) }
            }
            if best.0 > 0, let svc = best.1 {
                takenLocations.append(svc.serviceLocation)
                matches.append(DDCService(displayID: displayID, service: svc.service, productName: svc.productName, manufacturerID: svc.manufacturerID))
                NSLog("MonitorBar: matched display %u (score %d) -> %@", displayID, best.0, svc.productName)
            }
        }
        NSLog("MonitorBar: registry scan found %d DDC services; %d displays requested; %d matched", ioregServices.count, displayIDs.count, matches.count)
        return matches
    }

    private static func matchScore(displayID: CGDirectDisplayID, svc: IOregService) -> Int {
        var score = 0
        // Public CG APIs give us EDID-level identity without CoreDisplay
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        let serial = CGDisplaySerialNumber(displayID)
        if !svc.edidUUID.isEmpty {
            let vendorHex = String(format: "%04X", vendor).uppercased()
            let productHex = String(format: "%02X%02X", UInt8(truncatingIfNeeded: model), UInt8(truncatingIfNeeded: model >> 8)).uppercased()
            if svc.edidUUID.hasPrefix(vendorHex) { score += 3 }
            if svc.edidUUID.dropFirst(4).prefix(4) == productHex { score += 2 }
        }
        if serial != 0, svc.serialNumber != 0, serial == svc.serialNumber { score += 2 }
        return score
    }

    private static func scanIoreg() -> [IOregService] {
        var services: [IOregService] = []
        guard let createWithService = PrivateSymbols.IOAVServiceCreateWithService else { return services }
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        var iterator = io_iterator_t()
        defer { IOObjectRelease(iterator) }
        guard IORegistryEntryCreateIterator(root, "IOService", IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return services }

        var svc = IOregService()
        var location = 0
        let name = UnsafeMutablePointer<CChar>.allocate(capacity: MemoryLayout<io_name_t>.size)
        defer { name.deallocate() }
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != MACH_PORT_NULL, IORegistryEntryGetName(entry, name) == KERN_SUCCESS else { break }
            let entryName = String(cString: name)
            if entryName.contains("AppleCLCD2") || entryName.contains("IOMobileFramebufferShim") {
                svc = IOregService()
                location += 1
                svc.serviceLocation = location
                let path = UnsafeMutablePointer<CChar>.allocate(capacity: MemoryLayout<io_string_t>.size)
                defer { path.deallocate() }
                IORegistryEntryGetPath(entry, kIOServicePlane, path)
                svc.ioDisplayLocation = String(cString: path)
                if let uuid = IORegistryEntryCreateCFProperty(entry, "EDID UUID" as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively))?.takeRetainedValue() as? String {
                    svc.edidUUID = uuid
                }
                if let attrs = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively))?.takeRetainedValue() as? [String: Any],
                   let product = attrs["ProductAttributes"] as? [String: Any] {
                    svc.manufacturerID = product["ManufacturerID"] as? String ?? ""
                    svc.productName = product["ProductName"] as? String ?? ""
                    svc.serialNumber = product["SerialNumber"] as? Int64 ?? 0
                }
            } else if entryName.contains("DCPAVServiceProxy") {
                if let loc = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively))?.takeRetainedValue() as? String,
                   loc == "External" {
                    svc.service = createWithService(kCFAllocatorDefault, entry)
                    if svc.service != nil { services.append(svc) }
                }
            }
            IOObjectRelease(entry)
        }
        return services
    }
}
