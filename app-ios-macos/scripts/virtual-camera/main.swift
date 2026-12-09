// Command-line harness for the virtual camera bridge: the same Swift files the Mac
// app uses, run on their own so the accessory server can be tested without
// building or launching Homecast.
//
//   hap-harness <state-dir> [port]          serve a bridge holding what <state-dir>/items.json lists
//                                           (a clock camera when there is no such file)
//   hap-harness <state-dir> --frame <file>  draw one picture and exit (add --activity for the activity chart)
//
// With HOMECAST_FRONT_DOOR set, the bridge is reached through a front door instead of a port of its own.
import CoreImage
import CoreText
import Foundation
import ImageIO

/// A picture read from a file each time it is asked for.
final class PathImageSource: VirtualCameraSource {
    let url: URL
    init(_ path: String) { url = URL(fileURLWithPath: path) }
    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void) { completion(try? Data(contentsOf: url)) }
}

let arguments = CommandLine.arguments
let directory = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : FileManager.default.currentDirectoryPath)
try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

if arguments.contains("--srtp-self-test") {
    print(SRTP.selfTest() ? "SRTP key derivation matches RFC 3711" : "SRTP key derivation is WRONG")
    exit(SRTP.selfTest() ? 0 : 1)
}
if let flag = arguments.firstIndex(of: "--stream-self-test"), arguments.count > flag + 1 {
    // Encode, packetise, reassemble and decode a picture; write what came out the far end.
    let source: VirtualCameraSource = arguments.count > flag + 2 ? PathImageSource(arguments[flag + 2]) : ClockCameraSource()
    let passed = LiveStillStreamer.selfTest(source: source, output: URL(fileURLWithPath: arguments[flag + 1]))
    print(passed ? "the stream carries the picture" : "the stream did NOT decode")
    exit(passed ? 0 : 1)
}
if let flag = arguments.firstIndex(of: "--frame"), arguments.count > flag + 1 {
    let started = Date()
    guard let jpeg = arguments.contains("--activity") ? ActivitySource.draw() : ClockCameraSource.draw(width: 1280, height: 720, at: Date()) else {
        print("could not draw")
        exit(1)
    }
    try jpeg.write(to: URL(fileURLWithPath: arguments[flag + 1]))
    print("drew \(jpeg.count) bytes in \(Int(Date().timeIntervalSince(started) * 1000))ms")
    exit(0)
}

let port = arguments.count > 2 ? UInt16(arguments[2]) ?? 0 : 0
// HOMECAST_FRONT_DOOR=<host>:<control port>:<public port>:<pass> hosts the bridge
// the way a relay that is not in the house does: it listens on nothing and
// announces nothing, dials the front door, and serves whoever is joined to it.
let frontDoor: HAPFrontDoor? = {
    guard let said = ProcessInfo.processInfo.environment["HOMECAST_FRONT_DOOR"] else { return nil }
    let parts = said.split(separator: ":", maxSplits: 3).map(String.init)
    guard parts.count == 4, let control = UInt16(parts[1]), let open = UInt16(parts[2]) else {
        print("HOMECAST_FRONT_DOOR must be <host>:<control port>:<public port>:<pass>")
        exit(2)
    }
    return HAPFrontDoor(host: parts[0], controlPort: control, publicPort: open, pass: parts[3])
}()
let bridge = VirtualBridge(
    name: "Homecast Bridge",
    storageURL: directory.appendingPathComponent("identity.json"),
    port: port,
    frontDoor: frontDoor,
    log: { message in
        print("[bridge] \(message)")
        fflush(stdout)
    }
)
// A test rig wants to see every step; the app leaves this off.
let stamp = DateFormatter()
stamp.dateFormat = "HH:mm:ss.SSS"
bridge.trace = { message in
    print("[trace \(stamp.string(from: Date()))] \(message)")
    fflush(stdout)
    if message.contains("POST /resource") { Activity.shared.served() }
}
bridge.onPairingChange = {
    print("[bridge] pairing changed: \(bridge.isPaired ? "in a home" : "not in a home")")
    fflush(stdout)
}

// What the bridge holds is whatever items.json lists, read again every second,
// so accessories can be added, changed and removed while Apple Home watches:
//
//   [{"id": "clock", "name": "Homecast Clock", "kind": "clock"},
//    {"id": "energy", "name": "Energy", "kind": "image", "path": "/abs/energy.jpg"},
//    {"id": "wash", "name": "Washing", "kind": "motion", "value": true},
//    {"id": "door", "name": "Front Door", "kind": "doorbell", "path": "/abs/door.jpg", "press": 1}]
//
// The kinds other than cameras exist here to try ideas out; the app has none of them.

/// A picture read from a file each time it is asked for, so the file can be redrawn underneath it.
final class FileImageSource: VirtualCameraSource {
    let url: URL
    init(_ path: String) { url = URL(fileURLWithPath: path) }
    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void) {
        completion(try? Data(contentsOf: url))
    }
}

/// What this bridge has really done, minute by minute: the data behind the
/// one tile here that is not a sample. It shows that a picture can be a live
/// chart of something true, redrawn every time Apple Home asks.
final class Activity {
    static let shared = Activity()
    private let lock = NSLock()
    private var perMinute: [Int: Int] = [:]
    private(set) var total = 0
    var held = 0

    func served() {
        lock.lock(); defer { lock.unlock() }
        let minute = Int(Date().timeIntervalSince1970 / 60)
        perMinute[minute, default: 0] += 1
        total += 1
        perMinute = perMinute.filter { $0.key > minute - 90 }
    }

    /// Pictures served in each of the last `count` minutes, oldest first; the last is the minute in progress.
    func recent(_ count: Int) -> [Int] {
        lock.lock(); defer { lock.unlock() }
        let minute = Int(Date().timeIntervalSince1970 / 60)
        return (0 ..< count).map { perMinute[minute - (count - 1 - $0)] ?? 0 }
    }
}

final class ActivitySource: VirtualCameraSource {
    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { completion(ActivitySource.draw()) }
    }

    static func draw() -> Data? {
        let width = 1280, height = 720
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let ink = CGColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 1)
        let muted = CGColor(red: 0.60, green: 0.65, blue: 0.72, alpha: 1)
        let faint = CGColor(red: 0.16, green: 0.20, blue: 0.27, alpha: 1)
        let blue = CGColor(red: 0.20, green: 0.55, blue: 0.93, alpha: 1)
        context.setFillColor(CGColor(red: 0.043, green: 0.063, blue: 0.094, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        func text(_ string: String, size: CGFloat, bold: Bool, colour: CGColor, right: CGFloat, y: CGFloat) {
            let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): colour,
            ]))
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            context.textPosition = CGPoint(x: right - lineWidth, y: y)
            CTLineDraw(line, context)
        }

        let minutes = Activity.shared.recent(30)
        let lastFull = minutes.count > 1 ? minutes[minutes.count - 2] : 0
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        // The title and figures keep to the right: Apple Home lays its own labels over the left corners.
        text("Homecast Bridge · last 30 minutes", size: 40, bold: true, colour: muted, right: 1216, y: 624)
        text("\(lastFull)", size: 150, bold: true, colour: ink, right: 1216, y: 462)
        text("pictures served in the last full minute", size: 34, bold: false, colour: muted, right: 1216, y: 412)
        text("\(Activity.shared.total) since it started · \(Activity.shared.held) accessories · drawn \(clock.string(from: Date()))",
             size: 30, bold: false, colour: muted, right: 1216, y: 364)

        // One bar a minute, the minute in progress last and paler.
        let top = max(1, minutes.max() ?? 1)
        let left: CGFloat = 64, base: CGFloat = 60, span: CGFloat = 1152, tallest: CGFloat = 270
        let slot = span / CGFloat(minutes.count)
        context.setFillColor(faint)
        context.fill(CGRect(x: left, y: base - 4, width: span, height: 3))
        for (index, count) in minutes.enumerated() {
            let barHeight = max(6, CGFloat(count) / CGFloat(top) * tallest)
            let bar = CGRect(x: left + CGFloat(index) * slot + 5, y: base, width: slot - 10, height: barHeight)
            context.setFillColor(count == 0 ? faint : (index == minutes.count - 1 ? blue.copy(alpha: 0.45) ?? blue : blue))
            context.addPath(CGPath(roundedRect: bar, cornerWidth: 6, cornerHeight: min(6, barHeight / 2), transform: nil))
            context.fillPath()
        }

        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// One listed item once it has been built: what the bridge holds, and the
/// characteristic a later edit to the file should move.
final class Built {
    let item: BridgedItem
    let signature: String
    let state: HAPCharacteristic?
    var lastValue: String
    var lastPress: Int
    /// For a kind where one listed value moves several characteristics at once.
    var apply: ((Double) -> Void)?
    init(item: BridgedItem, signature: String, state: HAPCharacteristic?, value: String, press: Int) {
        self.item = item; self.signature = signature; self.state = state; lastValue = value; lastPress = press
    }
}

/// A characteristic with the usual limits written out.
func characteristic(_ type: String, _ format: String, _ value: Any?, write: Bool = false, min: Double? = nil, max: Double? = nil,
                    step: Double? = nil, unit: String? = nil) -> HAPCharacteristic {
    var extras: [String: Any] = [:]
    if let min { extras["minValue"] = format == "float" ? min : Int(min) as Any }
    if let max { extras["maxValue"] = format == "float" ? max : Int(max) as Any }
    if let step { extras["minStep"] = format == "float" ? step : Int(step) as Any }
    if let unit { extras["unit"] = unit }
    return HAPCharacteristic(type: type, format: format, permissions: write ? ["ev", "pr", "pw"] : ["ev", "pr"], value: value, extras: extras)
}

/// What Apple Home asks for becomes what is so, the way a real accessory
/// answers once it has moved: without it Home shows "Locking…" for ever.
func follow(_ target: HAPCharacteristic, _ current: HAPCharacteristic, id: String, what: String) {
    target.onWrite = { written in
        print("[item] \(id): Apple Home set \(what) to \(written)")
        fflush(stdout)
        bridge.update(current, to: written, of: id)
    }
}

func said(_ target: HAPCharacteristic, id: String, what: String) {
    target.onWrite = { written in
        print("[item] \(id): Apple Home set \(what) to \(written)")
        fflush(stdout)
    }
}

func sensor(_ service: String, _ type: String, format: String, value: Any, extras: [String: Any] = [:]) -> (HAPService, HAPCharacteristic) {
    let characteristic = HAPCharacteristic(type: type, format: format, permissions: ["ev", "pr"], value: value, extras: extras)
    return (HAPService(type: service, characteristics: [characteristic]), characteristic)
}

func build(_ entry: [String: Any]) -> Built? {
    guard let id = entry["id"] as? String, let kind = entry["kind"] as? String else { return nil }
    let name = entry["name"] as? String ?? id
    let path = entry["path"] as? String
    let raw = entry["value"]
    let value = raw.map { "\($0)" } ?? ""
    let press = entry["press"] as? Int ?? 0
    // Renaming or re-pointing an item rebuilds it; a new value or press does not.
    let signature = "\(kind)|\(name)|\(path ?? "")|\((entry["choices"] as? [String] ?? []).joined(separator: ","))|\(entry["live"] as? Bool == true)|\(entry["glance"] as? String ?? "")"
    let truth = (raw as? Bool) ?? ((raw as? Int).map { $0 != 0 } ?? false)
    let number = (raw as? Double) ?? (raw as? Int).map(Double.init) ?? 0
    func picture() -> VirtualCameraSource { path.map { FileImageSource($0) } ?? ClockCameraSource() }
    // "glance": a second drawing for the still. Apple Home shows the still in a room's Cameras strip,
    // cropped to fit, and shows the video when the tile is opened: so the still can be drawn for the
    // crop while the video keeps the whole picture.
    func still(_ whole: VirtualCameraSource) -> VirtualCameraSource { (entry["glance"] as? String).map { FileImageSource($0) } ?? whole }
    var state: HAPCharacteristic?
    let item: BridgedItem
    switch kind {
    case "clock", "image":
        // "live": answer a request for live video with the still as slow video (see LiveStill.swift).
        let source = picture()
        let streamer = entry["live"] as? Bool == true ? LiveStillStreamer(source: source, frontDoor: frontDoor, log: { print("[item] \(id): \($0)"); fflush(stdout) }) : nil
        item = .camera(id: id, name: name, source: still(source), streamer: streamer)
    case "activity":
        // The one tile drawn from real data: what this bridge has served.
        let source = ActivitySource()
        let streamer = entry["live"] as? Bool == true ? LiveStillStreamer(source: source, frontDoor: frontDoor, log: { print("[item] \(id): \($0)"); fflush(stdout) }) : nil
        item = .camera(id: id, name: name, source: source, streamer: streamer)
    case "doorbell":
        // A camera with a button: a press is what makes Home send its picture as a notification.
        let pressed = HAPCharacteristic(type: "73", format: "uint8", permissions: ["ev", "pr"], value: nil,
                                        extras: ["minValue": 0, "maxValue": 2, "minStep": 1])
        state = pressed
        let source = picture()
        let streamer = entry["live"] as? Bool == true ? LiveStillStreamer(source: source, frontDoor: frontDoor, log: { print("[item] \(id): \($0)"); fflush(stdout) }) : nil
        item = .camera(id: id, name: name, source: still(source), extraServices: [HAPService(type: "121", characteristics: [pressed])], streamer: streamer)
    case "motioncamera":
        let (service, characteristic) = sensor("85", "22", format: "bool", value: truth)
        state = characteristic
        let source = picture()
        let streamer = entry["live"] as? Bool == true ? LiveStillStreamer(source: source, frontDoor: frontDoor, log: { print("[item] \(id): \($0)"); fflush(stdout) }) : nil
        item = .camera(id: id, name: name, source: source, extraServices: [service], streamer: streamer)
    case "motion":
        let (service, characteristic) = sensor("85", "22", format: "bool", value: truth)
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "occupancy":
        let (service, characteristic) = sensor("86", "71", format: "uint8", value: truth ? 1 : 0, extras: ["minValue": 0, "maxValue": 1, "minStep": 1])
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "contact":
        let (service, characteristic) = sensor("80", "6A", format: "uint8", value: truth ? 1 : 0, extras: ["minValue": 0, "maxValue": 1, "minStep": 1])
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "leak":
        let (service, characteristic) = sensor("83", "70", format: "uint8", value: truth ? 1 : 0, extras: ["minValue": 0, "maxValue": 1, "minStep": 1])
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "temperature":
        let (service, characteristic) = sensor("8A", "11", format: "float", value: number,
                                               extras: ["minValue": -270, "maxValue": 100, "minStep": 0.1, "unit": "celsius"])
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "humidity":
        let (service, characteristic) = sensor("82", "10", format: "float", value: number,
                                               extras: ["minValue": 0, "maxValue": 100, "minStep": 1, "unit": "percentage"])
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "light":
        let (service, characteristic) = sensor("84", "6B", format: "float", value: max(0.0001, number),
                                               extras: ["minValue": 0.0001, "maxValue": 100000, "unit": "lux"])
        state = characteristic
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [service])
    case "switch":
        let on = HAPCharacteristic(type: "25", format: "bool", permissions: ["ev", "pr", "pw"], value: truth)
        on.onWrite = { written in
            print("[item] \(id): Apple Home set the switch to \(written)")
            fflush(stdout)
        }
        state = on
        item = BridgedItem(id: id, name: name, model: "Virtual Switch", services: [HAPService(type: "49", characteristics: [on])])
    case "button":
        let pressed = HAPCharacteristic(type: "73", format: "uint8", permissions: ["ev", "pr"], value: nil,
                                        extras: ["minValue": 0, "maxValue": 2, "minStep": 1])
        state = pressed
        item = BridgedItem(id: id, name: name, model: "Virtual Button", services: [HAPService(type: "89", characteristics: [pressed])])
    case "dimmer":
        // A number from 0 to 100 that Apple Home shows as a slider.
        let on = characteristic("25", "bool", number > 0, write: true)
        let level = characteristic("8", "int", Int(number), write: true, min: 0, max: 100, step: 1, unit: "percentage")
        said(on, id: id, what: "power"); said(level, id: id, what: "level")
        state = level
        item = BridgedItem(id: id, name: name, model: "Virtual Number", services: [HAPService(type: "43", characteristics: [on, level])])
    case "thermostat":
        let doing = characteristic("F", "uint8", 1, min: 0, max: 2, step: 1)
        let mode = characteristic("33", "uint8", 1, write: true, min: 0, max: 3, step: 1)
        let now = characteristic("11", "float", number, min: -270, max: 100, step: 0.1, unit: "celsius")
        let wanted = characteristic("35", "float", 21.0, write: true, min: 10, max: 38, step: 0.5, unit: "celsius")
        let units = characteristic("36", "uint8", 0, write: true, min: 0, max: 1, step: 1)
        said(mode, id: id, what: "mode"); said(wanted, id: id, what: "target"); said(units, id: id, what: "units")
        state = now
        item = BridgedItem(id: id, name: name, model: "Virtual Thermostat", services: [HAPService(type: "4A", characteristics: [doing, mode, now, wanted, units])])
    case "valve":
        // A timer: Apple Home counts down a valve's remaining time by itself.
        let active = characteristic("B0", "uint8", number > 0 ? 1 : 0, write: true, min: 0, max: 1, step: 1)
        let inUse = characteristic("D2", "uint8", number > 0 ? 1 : 0, min: 0, max: 1, step: 1)
        let type = characteristic("D5", "uint8", 0, min: 0, max: 3, step: 1)
        let length = characteristic("D3", "uint32", 600, write: true, min: 0, max: 3600, step: 1, unit: "seconds")
        let left = characteristic("D4", "uint32", Int(number), min: 0, max: 3600, step: 1, unit: "seconds")
        active.onWrite = { written in
            let on = (written as? Int ?? ((written as? Bool) == true ? 1 : 0)) != 0
            print("[item] \(id): Apple Home set the timer \(on ? "running" : "stopped")")
            fflush(stdout)
            bridge.update(inUse, to: on ? 1 : 0, of: id)
            bridge.update(left, to: on ? (length.value as? Int ?? 600) : 0, of: id)
        }
        said(length, id: id, what: "length")
        state = left
        let made = Built(item: BridgedItem(id: id, name: name, model: "Virtual Timer", services: [HAPService(type: "D0", characteristics: [active, inUse, type, length, left])]),
                         signature: signature, state: state, value: value, press: press)
        made.apply = { seconds in
            bridge.update(active, to: seconds > 0 ? 1 : 0, of: id)
            bridge.update(inUse, to: seconds > 0 ? 1 : 0, of: id)
        }
        return made
    case "security":
        // Home, away, night, off: a mode the whole home shares.
        let now = characteristic("66", "uint8", Int(number), min: 0, max: 4, step: 1)
        let wanted = characteristic("67", "uint8", Int(number), write: true, min: 0, max: 3, step: 1)
        follow(wanted, now, id: id, what: "the mode")
        state = now
        item = BridgedItem(id: id, name: name, model: "Virtual Mode", services: [HAPService(type: "7E", characteristics: [now, wanted])])
    case "lock":
        let now = characteristic("1D", "uint8", truth ? 1 : 0, min: 0, max: 3, step: 1)
        let wanted = characteristic("1E", "uint8", truth ? 1 : 0, write: true, min: 0, max: 1, step: 1)
        follow(wanted, now, id: id, what: "the lock")
        state = now
        item = BridgedItem(id: id, name: name, model: "Virtual Lock", services: [HAPService(type: "45", characteristics: [now, wanted])])
    case "garage":
        let now = characteristic("E", "uint8", truth ? 0 : 1, min: 0, max: 4, step: 1)
        let wanted = characteristic("32", "uint8", truth ? 0 : 1, write: true, min: 0, max: 1, step: 1)
        let blocked = characteristic("24", "bool", false)
        follow(wanted, now, id: id, what: "the door")
        state = now
        item = BridgedItem(id: id, name: name, model: "Virtual Door", services: [HAPService(type: "41", characteristics: [now, wanted, blocked])])
    case "blind":
        let now = characteristic("6D", "uint8", Int(number), min: 0, max: 100, step: 1, unit: "percentage")
        let wanted = characteristic("7C", "uint8", Int(number), write: true, min: 0, max: 100, step: 1, unit: "percentage")
        let moving = characteristic("72", "uint8", 2, min: 0, max: 2, step: 1)
        follow(wanted, now, id: id, what: "the position")
        state = now
        item = BridgedItem(id: id, name: name, model: "Virtual Position", services: [HAPService(type: "8C", characteristics: [now, wanted, moving])])
    case "fan":
        let active = characteristic("B0", "uint8", number > 0 ? 1 : 0, write: true, min: 0, max: 1, step: 1)
        let speed = characteristic("29", "float", number, write: true, min: 0, max: 100, step: 1, unit: "percentage")
        said(active, id: id, what: "power"); said(speed, id: id, what: "speed")
        state = speed
        item = BridgedItem(id: id, name: name, model: "Virtual Fan", services: [HAPService(type: "B7", characteristics: [active, speed])])
    case "airquality":
        let quality = characteristic("95", "uint8", Int(number), min: 0, max: 5, step: 1)
        state = quality
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [HAPService(type: "8D", characteristics: [quality])])
    case "co2":
        let detected = characteristic("92", "uint8", number > 1000 ? 1 : 0, min: 0, max: 1, step: 1)
        let level = characteristic("93", "float", number, min: 0, max: 100000)
        state = level
        let made = Built(item: BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [HAPService(type: "97", characteristics: [detected, level])]),
                         signature: signature, state: state, value: value, press: press)
        made.apply = { level in bridge.update(detected, to: level > 1000 ? 1 : 0, of: id) }
        return made
    case "smoke":
        let detected = characteristic("76", "uint8", truth ? 1 : 0, min: 0, max: 1, step: 1)
        state = detected
        item = BridgedItem(id: id, name: name, model: "Virtual Sensor", services: [HAPService(type: "87", characteristics: [detected])])
    case "outlet":
        let on = characteristic("25", "bool", truth, write: true)
        let inUse = characteristic("26", "bool", truth)
        said(on, id: id, what: "power")
        state = on
        item = BridgedItem(id: id, name: name, model: "Virtual Outlet", services: [HAPService(type: "47", characteristics: [on, inUse])])
    case "modes":
        // One accessory holding a switch per choice, only one of them on.
        let choices = entry["choices"] as? [String] ?? ["One", "Two"]
        var switches: [HAPCharacteristic] = []
        var services: [HAPService] = []
        for (index, choice) in choices.enumerated() {
            let on = characteristic("25", "bool", index == Int(number), write: true)
            let label = HAPCharacteristic(type: "23", format: "string", permissions: ["pr"], value: choice, extras: ["maxLen": 64])
            // Since iOS 16 Home names every service after its accessory unless it also carries a Configured Name.
            let shown = HAPCharacteristic(type: "E3", format: "string", permissions: ["ev", "pr", "pw"], value: choice, extras: ["maxLen": 64])
            switches.append(on)
            services.append(HAPService(type: "49", characteristics: entry["plain"] as? Bool == true ? [on, label] : [on, label, shown]))
        }
        for (index, on) in switches.enumerated() {
            on.onWrite = { written in
                print("[item] \(id): Apple Home chose \(choices[index]) = \(written)")
                fflush(stdout)
                guard (written as? Bool) == true || (written as? Int) == 1 else { return }
                for (other, off) in switches.enumerated() where other != index { bridge.update(off, to: false, of: id) }
            }
        }
        item = BridgedItem(id: id, name: name, model: "Virtual Mode", services: services)
    default:
        print("[item] \(id): unknown kind \(kind)")
        return nil
    }
    return Built(item: item, signature: signature, state: state, value: value, press: press)
}

var built: [String: Built] = [:]
var order: [String] = []
let itemsURL = directory.appendingPathComponent("items.json")

func reconcile() {
    var entries: [[String: Any]] = [["id": "clock", "name": "Homecast Clock", "kind": "clock"]]
    if let data = try? Data(contentsOf: itemsURL) {
        guard let listed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }   // mid-write
        entries = listed
    }
    var next: [String: Built] = [:]
    var nextOrder: [String] = []
    var changed = false
    for entry in entries {
        guard let id = entry["id"] as? String, let fresh = build(entry) else { continue }
        nextOrder.append(id)
        if let existing = built[id], existing.signature == fresh.signature {
            next[id] = existing
            // The same accessory with a new value or another press: tell the home.
            if let state = existing.state {
                if fresh.lastPress != existing.lastPress {
                    existing.lastPress = fresh.lastPress
                    bridge.update(state, to: 0, of: id, momentary: true)
                    print("[item] \(id): pressed")
                } else if fresh.lastValue != existing.lastValue, let value = fresh.state?.value {
                    existing.lastValue = fresh.lastValue
                    bridge.update(state, to: value, of: id)
                    existing.apply?(Double(fresh.lastValue) ?? 0)
                    print("[item] \(id): now \(fresh.lastValue)")
                }
            }
        } else {
            next[id] = fresh
            changed = true
        }
    }
    if nextOrder != order { changed = true }
    built = next
    order = nextOrder
    if changed {
        bridge.setItems(order.compactMap { built[$0]?.item })
        Activity.shared.held = order.count
        print("[bridge] now holds \(order.count): \(order.joined(separator: ", "))")
    }
    fflush(stdout)
}

reconcile()
// HOMECAST_ANNOUNCE_FILE=<path> keeps a copy of what should be announced for the
// bridge, for something else to announce: an app inside the house, when the
// bridge itself is not there. One "key=value" a line, each record entry as "txt=k=v".
if let path = ProcessInfo.processInfo.environment["HOMECAST_ANNOUNCE_FILE"] {
    let write = {
        let said = bridge.announcement
        var lines = ["name=\(said.name)", "port=\(frontDoor?.publicPort ?? said.port)"]
        lines += said.txt.keys.sorted().map { "txt=\($0)=\(said.txt[$0] ?? "")" }
        try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
    bridge.onAnnouncementChange = write
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: write)
}

try bridge.start()
let pairing = """
Homecast Bridge — virtual cameras (test harness)

In Apple Home on an iPhone or iPad on the same network as this Mac:
  +  →  Add Accessory  →  More options…  →  "Homecast Bridge"
  It will warn that the accessory is uncertified: choose Add Anyway.

Setup code: \(bridge.setupCode)
Setup URI (for a QR code): \(bridge.setupURI)

"""
try pairing.write(to: directory.appendingPathComponent("PAIRING.txt"), atomically: true, encoding: .utf8)

// The same setup details as a QR code, which Apple's Home app scans directly.
if let filter = CIFilter(name: "CIQRCodeGenerator") {
    filter.setValue(Data(bridge.setupURI.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    if let scaled = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 14, y: 14)),
       let image = CIContext().createCGImage(scaled, from: scaled.extent) {
        let png = NSMutableData()
        if let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) {
                try? (png as Data).write(to: directory.appendingPathComponent("PAIRING-QR.png"))
            }
        }
    }
}
print("[bridge] started; \(bridge.isPaired ? "already in a home" : "waiting to be added"); pairing details in \(directory.path)/PAIRING.txt")
fflush(stdout)
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in reconcile() }
RunLoop.main.run()
