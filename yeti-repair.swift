// yeti-eeprom — Blue Yeti (CM6400) EEPROM dump / repair for macOS
//
// The Yeti's CM6400 codec stores its USB descriptor config in a 24C02 I2C
// EEPROM (256 bytes). When that config is corrupted the mic enumerates as a
// generic "USB Advanced Audio Device" (VID 0D8C / PID 016C, C-Media default)
// instead of a Blue Yeti (B58E / 9E84). The official-ish fix is C-Media's
// Windows-only Config6400.exe + CM_HID7.dll, which talks to the codec over
// USB HID vendor reports and rewrites the EEPROM through the codec's I2C
// master. This tool reimplements that HID protocol natively on macOS
// (IOKit), reverse-engineered from CM_HID7.dll (rmReadDataFromI2C /
// rmWriteDataIntoI2C / rmBurnEEPROM):
//
//   output report (ID 1, 16 bytes):
//     I2C setup : 01 00 00 00 00 80 09 <dev> <addr_lo> 00 <data...>
//                 dev = 0xA0 | ((addr >> 8) << 1)   (write)
//                 dev = 0xA1 | ((addr >> 8) << 1)   (read)
//     trigger   : 01 00 00 00 00 93 03 <len> 00 01 00 ...
//     read req  : 01 00 00 00 00 96 01 01 00 ...
//     clear irq : 01 00 00 00 00 FF 01 <cmd> 00 ...
//   input report (ID 1, 16 bytes):
//     read data : 01 xx xx xx xx 83 <flags&0x10> <data...>
//
// rmBurnEEPROM transfers 1 byte per transaction with 10 ms sleeps; this
// tool does the same by default for writes (256 bytes ≈ 8 s).
//
// Usage:
//   yeti-repair list
//   yeti-repair dump <file>
//   yeti-repair verify <file>
//   yeti-repair write <file> --serial S
//   yeti-repair repair <image> --serial 1234AB567C89 [--force]
// Options: --vid HEX --pid HEX --verbose
//
// The known-good image (firmware.bin in this repo) is a 256-byte Yeti
// EEPROM dump circulated with the Config6400 fix; its serial field is a
// placeholder and `--serial` overwrites it.

import Foundation
import IOKit.hid


// MARK: - globals / args

nonisolated(unsafe) var verbose = false
nonisolated(unsafe) var rxQueue: [[UInt8]] = []

func log(_ s: String) { print(s) }
func vlog(_ s: String) { if verbose { FileHandle.standardError.write(Data((s + "\n").utf8)) } }
func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }
func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + s + "\n").utf8))
    exit(1)
}

struct Options {
    var vid: Int? = nil
    var pid: Int? = nil
    var force = false
    var serial: String? = nil
    var positional: [String] = []
}

func parseArgs() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    while !args.isEmpty {
        let a = args.removeFirst()
        switch a {
        case "--verbose", "-v": verbose = true
        case "--force": o.force = true
        case "--vid": o.vid = Int(args.removeFirst(), radix: 16)
        case "--pid": o.pid = Int(args.removeFirst(), radix: 16)
        case "--serial": o.serial = args.removeFirst()
        default: o.positional.append(a)
        }
    }
    return o
}

// MARK: - HID device

final class Yeti {
    let device: IOHIDDevice
    var reportBuffer = [UInt8](repeating: 0, count: 64)

    init(device: IOHIDDevice) { self.device = device }

    var product: String {
        (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "?"
    }
    var vid: Int { (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int) ?? 0 }
    var pid: Int { (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int) ?? 0 }

    func open() {
        let cb: IOHIDReportCallback = { _, _, _, _, _, report, length in
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            rxQueue.append(bytes)
            if verbose {
                FileHandle.standardError.write(Data(("rx: " + bytes.map { String(format: "%02x", $0) }.joined(separator: " ") + "\n").utf8))
            }
        }
        let r = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess {
            die(String(format: "IOHIDDeviceOpen failed: 0x%08x%@",
                       UInt32(bitPattern: r),
                       r == kIOReturnNotPrivileged
                           ? " (not privileged — grant Input Monitoring to your terminal in System Settings > Privacy & Security)"
                           : ""))
        }
        IOHIDDeviceRegisterInputReportCallback(device, &reportBuffer, reportBuffer.count, cb, nil)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        pump(0.05)
    }

    func pump(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            CFRunLoopRunInMode(.defaultMode, 0.005, true)
        }
    }

    func send(_ report: [UInt8]) {
        var buf = report + [UInt8](repeating: 0, count: max(0, 16 - report.count))
        buf = Array(buf.prefix(16))
        vlog("tx: " + hex(buf))
        let wire = buf
        for attempt in 0...10 {
            let r = wire.withUnsafeBufferPointer {
                IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(buf[0]), $0.baseAddress!, wire.count)
            }
            if r == kIOReturnSuccess { return }
            if attempt == 10 {
                die(String(format: "IOHIDDeviceSetReport failed: 0x%08x", UInt32(bitPattern: r)))
            }
            vlog(String(format: "SetReport failed 0x%08x, retry %d", UInt32(bitPattern: r), attempt + 1))
            pump(0.05)
        }
    }

    func clearIRQ(_ cmd: UInt8) {
        send([0x01, 0, 0, 0, 0, 0xff, 0x01, cmd])
    }

    /// Read `len` (1...8) EEPROM bytes at `addr`, mirroring rmReadDataFromI2C.
    func readChunk(addr: Int, len: Int) -> [UInt8]? {
        rxQueue.removeAll()
        clearIRQ(0x83)
        pump(0.01)
        let dev = UInt8(0xa1 | UInt8((addr >> 8) << 1))
        send([0x01, 0, 0, 0, 0, 0x80, 0x09, dev, UInt8(addr & 0xff), 0])
        pump(0.01)
        send([0x01, 0, 0, 0, 0, 0x93, 0x03, UInt8(len), 0x82, 0x01])
        pump(0.01)
        send([0x01, 0, 0, 0, 0, 0x96, 0x01, 0x01])
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            pump(0.01)
            for report in rxQueue {
                // response: byte5 = 0x83, byte6 flags (bit 0x10), data from byte7.
                // Tolerate a missing report-ID byte (shift by one).
                for shift in [0, -1] {
                    let i = 5 + shift
                    if report.count > i + 1, report[i] == 0x83, report[i + 1] & 0x10 != 0 {
                        let data = Array(report.dropFirst(i + 2))
                        if data.count >= len {
                            clearIRQ(0x93)
                            pump(0.01)
                            return Array(data.prefix(len))
                        }
                    }
                }
            }
        }
        return nil
    }

    func readEEPROM() -> [UInt8] {
        var out: [UInt8] = []
        var addr = 0
        while addr < 256 {
            let len = min(8, 256 - addr)
            guard let data = readChunk(addr: addr, len: len) else {
                die(String(format: "read timed out at addr 0x%02x (got %d/256 bytes)", addr, out.count))
            }
            out += data
            addr += len
            if addr % 32 == 0 { vlog("read \(addr)/256") }
        }
        return out
    }

    /// Write one chunk (1...6 bytes), mirroring rmWriteDataIntoI2C.
    func writeChunk(addr: Int, data: [UInt8]) {
        pump(0.01)
        let dev = UInt8(0xa0 | UInt8((addr >> 8) << 1))
        send([0x01, 0, 0, 0, 0, 0x80, 0x09, dev, UInt8(addr & 0xff), 0] + data)
        pump(0.01)
        send([0x01, 0, 0, 0, 0, 0x93, 0x03, UInt8(data.count), 0x80, 0x01])
    }

    func writeEEPROM(_ image: [UInt8]) {
        precondition(image.count == 256)
        var addr = 0
        while addr < 256 {
            let len = min(1, 256 - addr)
            writeChunk(addr: addr, data: Array(image[addr..<(addr + len)]))
            addr += len
            if addr % 32 == 0 { log("wrote \(addr)/256") }
        }
        pump(0.05)
    }
}

// IOHIDManager must stay alive for the lifetime of its devices; releasing
// it tears down the connection and SetReport then silently does nothing.
nonisolated(unsafe) var retainedManager: IOHIDManager?

func findDevices(_ o: Options) -> [Yeti] {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    retainedManager = manager
    let pairs: [(Int, Int)]
    if let v = o.vid, let p = o.pid {
        pairs = [(v, p)]
    } else {
        // corrupted (C-Media default) first, then healthy Blue Yeti
        pairs = [(0x0d8c, 0x016c), (0xb58e, 0x9e84)]
    }
    let matching: [[String: Any]] = pairs.map {
        [kIOHIDVendorIDKey: $0.0, kIOHIDProductIDKey: $0.1]
    }
    IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
    guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
    return set.map { Yeti(device: $0) }
        .sorted { ($0.vid, $0.pid) < ($1.vid, $1.pid) }
}

func requireDevice(_ o: Options) -> Yeti {
    let devices = findDevices(o)
    guard let d = devices.first else {
        die("no Yeti / USB Advanced Audio Device found (looked for 0d8c:016c and b58e:9e84)")
    }
    log(String(format: "device: %@ (%04x:%04x)", d.product, d.vid, d.pid))
    d.open()
    return d
}

// MARK: - image helpers

func describe(_ image: [UInt8]) -> String {
    func str(_ range: Range<Int>) -> String {
        String(bytes: image[range].filter { $0 >= 0x20 && $0 < 0x7f }, encoding: .ascii) ?? ""
    }
    let vid = Int(image[5]) | (Int(image[7]) << 8)
    let pid = Int(image[9]) | (Int(image[11]) << 8)
    return String(format: "header %@  VID/PID in image %04x:%04x  mfr \"%@\"  product \"%@\"  serial \"%@\"",
                  hex(Array(image[0..<4])), vid, pid,
                  str(0x4f..<0x5f), str(0x60..<0x76), str(0x77..<0x8d))
}

func hexdump(_ image: [UInt8]) {
    for base in stride(from: 0, to: image.count, by: 16) {
        let row = Array(image[base..<min(base + 16, image.count)])
        let ascii = row.map { (0x20..<0x7f).contains(Int($0)) ? String(UnicodeScalar($0)) : "." }.joined()
        let h = hex(row)
        log(String(format: "%04x  ", base) + h + String(repeating: " ", count: max(0, 47 - h.count)) + "  " + ascii)
    }
}

func save(_ image: [UInt8], to path: String) {
    do { try Data(image).write(to: URL(fileURLWithPath: path)) }
    catch { die("cannot write \(path): \(error)") }
    log("saved \(path) (\(image.count) bytes)")
}

func loadImage(_ path: String) -> [UInt8] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        die("cannot read \(path)")
    }
    guard data.count == 256 else { die("\(path) is \(data.count) bytes, expected 256") }
    return [UInt8](data)
}

// MARK: - main

func applySerial(_ image: inout [UInt8], _ serial: String) {
    let bytes = [UInt8](serial.utf8)
    guard bytes.count <= 22, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else {
        die("--serial must be printable ASCII, at most 22 characters")
    }
    image[0x76] = UInt8(2 + bytes.count * 2) // USB string descriptor length
    image.replaceSubrange(0x77..<0x8d, with: bytes + [UInt8](repeating: 0xff, count: 22 - bytes.count))
}

let opts = parseArgs()
guard let cmd = opts.positional.first else {
    log("usage: yeti-repair list|dump <file>|verify <file>|write <file> --serial 1234AB567C89|repair <image> --serial 1234AB567C89 [--force] [--vid HEX --pid HEX] [--verbose]")
    exit(2)
}

switch cmd {
case "watch":
    let yeti = requireDevice(opts)
    log("watching input reports for 3s (verbose recommended)")
    yeti.pump(3.0)
case "probe":
    // probe <addr-hex> <byte-hex>: write one byte, read it back.
    let yeti = requireDevice(opts)
    let addr = Int(opts.positional.dropFirst().first ?? "0", radix: 16) ?? 0
    let byte = UInt8(opts.positional.dropFirst(2).first ?? "43", radix: 16) ?? 0x43
    log(String(format: "before: %@", hex(yeti.readChunk(addr: addr, len: 1) ?? [])))
    yeti.writeChunk(addr: addr, data: [byte])
    yeti.pump(0.2)
    log(String(format: "after:  %@", hex(yeti.readChunk(addr: addr, len: 1) ?? [])))
case "list":
    let devices = findDevices(opts)
    if devices.isEmpty { log("no matching device") }
    for d in devices {
        log(String(format: "%@ (%04x:%04x)", d.product, d.vid, d.pid))
    }

case "dump":
    guard opts.positional.count > 1 else { die("dump needs an output file") }
    let yeti = requireDevice(opts)
    let image = yeti.readEEPROM()
    log(describe(image))
    hexdump(image)
    save(image, to: opts.positional[1])

case "verify":
    guard opts.positional.count > 1 else { die("verify needs a file") }
    let expected = loadImage(opts.positional[1])
    let yeti = requireDevice(opts)
    let image = yeti.readEEPROM()
    let diffs = zip(image, expected).enumerated().filter { $0.element.0 != $0.element.1 }
    if diffs.isEmpty {
        log("verify OK: EEPROM matches \(opts.positional[1]) byte for byte")
    } else {
        log("verify FAILED: \(diffs.count) byte(s) differ, first at " +
            diffs.prefix(8).map { String(format: "0x%02x (eeprom %02x != file %02x)", $0.offset, $0.element.0, $0.element.1) }.joined(separator: ", "))
        exit(1)
    }

case "write":
    guard opts.positional.count > 1 else { die("write needs an image file") }
    guard let serial = opts.serial else { die("write requires --serial 1234AB567C89 (the serial number on the microphone label)") }
    var image = loadImage(opts.positional[1])
    applySerial(&image, serial)
    log("image: " + describe(image))
    let yeti = requireDevice(opts)
    let before = yeti.readEEPROM()
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    save(before, to: "yeti-repair-backup-\(stamp).bin")
    yeti.writeEEPROM(image)
    let after = yeti.readEEPROM()
    if after == image {
        log("write OK and verified. Unplug and replug the Yeti — it should enumerate as \"Yeti Stereo Microphone\".")
    } else {
        let n = zip(after, image).filter { $0 != $1 }.count
        die("write verification failed: \(n) byte(s) differ (backup of previous contents saved)")
    }

case "repair":
    guard opts.positional.count > 1 else { die("repair needs a known-good image file (e.g. firmware.bin)") }
    guard opts.serial != nil else { die("repair requires --serial 1234AB567C89 (the serial number on the microphone label)") }
    let knownGood = loadImage(opts.positional[1])
    let yeti = requireDevice(opts)
    let current = yeti.readEEPROM()
    log("current: " + describe(current))
    hexdump(current)
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    save(current, to: "yeti-repair-backup-\(stamp).bin")

    let diffCount = zip(current, knownGood).filter { $0 != $1 }.count
    let needle = [UInt8]("Yeti Stereo Microphone".utf8)
    let stringsIntact = (0...(current.count - needle.count)).contains { Array(current[$0..<($0 + needle.count)]) == needle }
    var target: [UInt8]
    if stringsIntact && diffCount <= 32 {
        // Corruption confined to the header area: keep this unit's own
        // config/serial, restore only the first 16 bytes.
        target = current
        target.replaceSubrange(0..<16, with: knownGood[0..<16])
        log("plan: \(diffCount) byte(s) differ from known-good and strings are intact — restoring header (first 16 bytes) only, keeping unit config")
    } else {
        target = knownGood
        // Transplant this unit's serial (0x77 length + string) if readable.
        let serial = current[0x77..<0x8d]
        if serial.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
            target.replaceSubrange(0x77..<0x8d, with: current[0x77..<0x8d])
            log("plan: writing known-good image with this unit's serial transplanted (\(diffCount) byte(s) differ)")
        } else {
            log("plan: writing known-good image as-is (\(diffCount) byte(s) differ, serial not readable)")
        }
    }
    if let serial = opts.serial {
        applySerial(&target, serial)
        log("plan: serial set to \"\(serial)\"")
    }
    log("target:  " + describe(target))
    if target == current && !opts.force {
        log("EEPROM already looks healthy; nothing to write (use --force to write anyway). If it still enumerates as USB Advanced Audio Device, replug it.")
        exit(0)
    }
    yeti.writeEEPROM(target)
    let after = yeti.readEEPROM()
    if after == target {
        log("repair OK and verified. Unplug and replug the Yeti — it should enumerate as \"Yeti Stereo Microphone\" (b58e:9e84).")
    } else {
        let n = zip(after, target).filter { $0 != $1 }.count
        die("repair verification failed: \(n) byte(s) differ (backup saved, safe to retry)")
    }

default:
    die("unknown command: \(cmd)")
}
