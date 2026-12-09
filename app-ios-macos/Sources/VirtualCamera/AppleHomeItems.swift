import CoreGraphics
import CoreText
import Foundation
import ImageIO

// Homecast's own things, as Apple Home sees them.
//
// A tile or a virtual accessory belongs to Homecast and works with no Apple
// Home at all. Showing one in Apple Home is a switch on it. This file is what
// that switch turns on: given the things that are switched on, it declares an
// accessory for each on the bridge, keeps their values and pictures current,
// and reports what a person does to them in the Home app.
//
//   tile     a camera whose picture Homecast draws
//   switch   a switch
//   sensor   a switch nobody may flip in Apple Home: shown as an occupancy
//            sensor, which reads "Detected" while it is on
//   mode     one accessory holding a switch per choice, only one of them on
//   number   a slider from 0 to 100, standing for a number in its own range
//
// Apple Home has no accessory for text, a date or a count, so those kinds of
// virtual accessory cannot be shown there and are never offered the switch.

/// One thing to show. `id` is Homecast's own id for it and must never be
/// given to something else: the home knows the accessory by the number the
/// bridge keeps against it.
struct AppleHomeThing: Equatable {
    enum Kind: String {
        case tile, sensor, mode, number
        case toggle = "switch"
    }

    var id: String
    var name: String
    var kind: Kind
    /// A mode's choices, in order.
    var choices: [String] = []
    /// A number's range.
    var minimum: Double = 0
    var maximum: Double = 100
    /// Whether an opened tile plays as video. Off, it declines and Apple Home
    /// keeps showing the last picture.
    var live = true

    /// What makes an accessory a different accessory. A new value is not part
    /// of it, so a thing that only changes value keeps its accessory, and with
    /// it every controller that is watching.
    fileprivate var shape: String {
        "\(kind.rawValue)|\(name)|\(choices.joined(separator: "\u{1F}"))|\(minimum)|\(maximum)|\(live)"
    }
}

/// The pictures behind one tile. Apple Home shows a still in a room's Cameras
/// strip, cropped to fit, and the video when the tile is opened; so the two
/// may be different drawings of the same thing.
final class TilePictures {
    /// What an opened tile plays.
    let whole: PlaceholderSource
    /// What the strip shows: the glance if one was given, otherwise the whole.
    let still: PlaceholderSource

    init(name: String) {
        whole = PlaceholderSource(name: name)
        still = PlaceholderSource(name: name)
    }

    func set(_ picture: Data?, glance: Data?) {
        whole.set(picture)
        still.set(glance ?? picture)
    }
}

/// A stored picture that is never nothing: until the first one arrives it
/// draws the tile's name, because a camera with no picture reads "No Response"
/// and looks broken.
final class PlaceholderSource: VirtualCameraSource {
    private let stored = StoredImageSource()
    private let name: String
    private let lock = NSLock()
    private var has = false

    init(name: String) { self.name = name }

    func set(_ image: Data?) {
        lock.lock()
        has = image != nil
        lock.unlock()
        stored.set(image)
    }

    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void) {
        lock.lock()
        let has = self.has
        lock.unlock()
        if has {
            stored.render(width: width, height: height, completion: completion)
        } else {
            let name = self.name
            DispatchQueue.global(qos: .userInitiated).async {
                completion(PlaceholderSource.draw(name, width: width, height: height))
            }
        }
    }

    static func draw(_ name: String, width requestedWidth: Int, height requestedHeight: Int) -> Data? {
        let width = max(320, min(1920, requestedWidth))
        let height = max(180, min(1080, requestedHeight))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, CGFloat(height) * 0.1, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, CGFloat(height) * 0.1, nil)
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)] as CFDictionary
        if let string = CFAttributedStringCreate(nil, name as CFString, attributes) {
            let line = CTLineCreateWithAttributedString(string)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            context.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2, y: (CGFloat(height) - bounds.height) / 2)
            CTLineDraw(line, context)
        }
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// Keeps a bridge's accessories in step with the things switched on to show.
///
/// Call it from one queue (the main queue, in the app) and never from inside
/// `onWrite`: declaring accessories waits on the bridge's own queue, which is
/// the queue a write arrives on.
final class AppleHomeItems {
    private let bridge: VirtualBridge
    /// Makes whatever answers a request for live video from a tile, given the
    /// picture to play and the tile's id. Nil, or returning nil, and tiles
    /// decline video.
    var makeStreamer: ((VirtualCameraSource, String) -> VirtualCameraStreamer?)?
    /// A person changed something in Apple Home: a switch flipped (Bool), a
    /// mode chosen (the index of the choice, Int) or a number moved (Double,
    /// in the thing's own range). Called on the main queue.
    var onWrite: ((_ thingID: String, _ value: Any) -> Void)?

    private final class Built {
        let thing: AppleHomeThing
        let item: BridgedItem
        var pictures: TilePictures?
        var on: HAPCharacteristic?
        var detected: HAPCharacteristic?
        var level: HAPCharacteristic?
        var choices: [HAPCharacteristic] = []

        init(thing: AppleHomeThing, item: BridgedItem) {
            self.thing = thing
            self.item = item
        }
    }

    private var built: [String: Built] = [:]
    private var order: [String] = []

    init(bridge: VirtualBridge) {
        self.bridge = bridge
    }

    /// The ids being shown, in order.
    var shown: [String] { order }

    /// Everything to show, replacing what was shown before. A thing no longer
    /// listed leaves Apple Home; a new one joins it; one whose name or shape
    /// changed is declared again under the number it already had.
    func set(_ things: [AppleHomeThing]) {
        var next: [String: Built] = [:]
        var changed = things.map(\.id) != order
        for thing in things {
            if let existing = built[thing.id], existing.thing.shape == thing.shape {
                next[thing.id] = existing
            } else {
                next[thing.id] = build(thing, keeping: built[thing.id]?.pictures)
                changed = true
            }
        }
        built = next
        order = things.map(\.id)
        if changed { bridge.setItems(order.compactMap { next[$0]?.item }) }
    }

    /// A thing's value in Homecast changed: tell Apple Home.
    func setValue(_ value: Any, of id: String) {
        guard let entry = built[id] else { return }
        let truth = (value as? Bool) ?? ((value as? NSNumber).map { $0.doubleValue != 0 } ?? false)
        switch entry.thing.kind {
        case .tile:
            break
        case .toggle:
            if let on = entry.on { bridge.update(on, to: truth, of: id) }
        case .sensor:
            if let detected = entry.detected { bridge.update(detected, to: truth ? 1 : 0, of: id) }
        case .mode:
            let chosen = (value as? Int) ?? (value as? NSNumber)?.intValue
                ?? (value as? String).flatMap { entry.thing.choices.firstIndex(of: $0) }
            guard let chosen else { return }
            for (index, choice) in entry.choices.enumerated() { bridge.update(choice, to: index == chosen, of: id) }
        case .number:
            guard let number = (value as? Double) ?? (value as? NSNumber)?.doubleValue else { return }
            if let level = entry.level { bridge.update(level, to: AppleHomeItems.percent(number, in: entry.thing), of: id) }
        }
    }

    /// A tile was drawn again. `glance`, when given, is a second drawing made
    /// for the cropped strip.
    func setPicture(_ picture: Data?, glance: Data?, of id: String) {
        built[id]?.pictures?.set(picture, glance: glance)
    }

    // MARK: Declaring

    private func wrote(_ id: String, _ value: Any) {
        DispatchQueue.main.async { [weak self] in self?.onWrite?(id, value) }
    }

    private static func truth(_ written: Any) -> Bool {
        (written as? Bool) ?? ((written as? NSNumber).map { $0.doubleValue != 0 } ?? false)
    }

    static func percent(_ number: Double, in thing: AppleHomeThing) -> Int {
        guard thing.maximum > thing.minimum else { return 0 }
        return Int((max(0, min(1, (number - thing.minimum) / (thing.maximum - thing.minimum))) * 100).rounded())
    }

    static func number(_ percent: Double, in thing: AppleHomeThing) -> Double {
        thing.minimum + max(0, min(100, percent)) / 100 * (thing.maximum - thing.minimum)
    }

    private func build(_ thing: AppleHomeThing, keeping pictures: TilePictures?) -> Built {
        let id = thing.id
        switch thing.kind {
        case .tile:
            let pictures = pictures ?? TilePictures(name: thing.name)
            let streamer = thing.live ? makeStreamer?(pictures.whole, id) : nil
            let entry = Built(thing: thing, item: .camera(id: id, name: thing.name, source: pictures.still, streamer: streamer))
            entry.pictures = pictures
            return entry

        case .toggle:
            let on = HAPCharacteristic(type: "25", format: "bool", permissions: ["ev", "pr", "pw"], value: false)
            on.onWrite = { [weak self] written in self?.wrote(id, AppleHomeItems.truth(written)) }
            let entry = Built(thing: thing, item: BridgedItem(id: id, name: thing.name, model: "Virtual Switch",
                                                             services: [HAPService(type: "49", characteristics: [on])]))
            entry.on = on
            return entry

        case .sensor:
            let detected = HAPCharacteristic(type: "71", format: "uint8", permissions: ["ev", "pr"], value: 0,
                                             extras: ["minValue": 0, "maxValue": 1, "minStep": 1])
            let entry = Built(thing: thing, item: BridgedItem(id: id, name: thing.name, model: "Virtual Sensor",
                                                             services: [HAPService(type: "86", characteristics: [detected])]))
            entry.detected = detected
            return entry

        case .mode:
            var switches: [HAPCharacteristic] = []
            var services: [HAPService] = []
            for choice in thing.choices {
                let on = HAPCharacteristic(type: "25", format: "bool", permissions: ["ev", "pr", "pw"], value: false)
                let label = HAPCharacteristic(type: "23", format: "string", permissions: ["pr"], value: choice, extras: ["maxLen": 64])
                // Since iOS 16 Home names every service after its accessory unless it also carries a Configured Name.
                let shown = HAPCharacteristic(type: "E3", format: "string", permissions: ["ev", "pr", "pw"], value: choice, extras: ["maxLen": 64])
                switches.append(on)
                services.append(HAPService(type: "49", characteristics: [on, label, shown]))
            }
            for (index, on) in switches.enumerated() {
                on.onWrite = { [weak self] written in
                    guard let self else { return }
                    if AppleHomeItems.truth(written) {
                        for (other, off) in switches.enumerated() where other != index { self.bridge.update(off, to: false, of: id) }
                        self.wrote(id, index)
                    } else {
                        // A mode always has one choice. Switching the chosen one off chooses nothing, so it goes back on.
                        self.bridge.update(on, to: true, of: id)
                    }
                }
            }
            let entry = Built(thing: thing, item: BridgedItem(id: id, name: thing.name, model: "Virtual Mode", services: services))
            entry.choices = switches
            return entry

        case .number:
            let on = HAPCharacteristic(type: "25", format: "bool", permissions: ["ev", "pr", "pw"], value: true)
            let level = HAPCharacteristic(type: "8", format: "int", permissions: ["ev", "pr", "pw"], value: 0,
                                          extras: ["minValue": 0, "maxValue": 100, "minStep": 1, "unit": "percentage"])
            level.onWrite = { [weak self] written in
                let percent = (written as? Double) ?? (written as? NSNumber)?.doubleValue ?? 0
                self?.wrote(id, AppleHomeItems.number(percent, in: thing))
            }
            on.onWrite = { [weak self] written in
                // Apple Home's slider has an off. A number has no off, so off is its lowest value.
                if !AppleHomeItems.truth(written) { self?.wrote(id, thing.minimum) }
            }
            let entry = Built(thing: thing, item: BridgedItem(id: id, name: thing.name, model: "Virtual Number",
                                                             services: [HAPService(type: "43", characteristics: [on, level])]))
            entry.level = level
            return entry
        }
    }
}

// MARK: - Recognising Homecast's own accessories

/// Whether an accessory in a home is one of Homecast's own, come back from
/// Apple.
///
/// Once a bridge is in a home, the relay sees its tiles as cameras and its
/// switches as accessories like any others. Listed, a virtual switch shows
/// twice in Homecast, a tile turns up in Cameras and is captured from Apple
/// (which asks the hub, which asks Homecast for a picture it drew), and a
/// write can echo. So they are left out of everything the relay reads.
///
/// The serial number decides: every accessory on a bridge carries one that
/// starts with the bridge's, and Homecast knows the serials of its own
/// bridges. A home reads an accessory's serial some time after it lists the
/// accessory, so until then what the accessory says about itself is taken at
/// its word, and nothing of Homecast's slips through in the gap.
enum AppleHomeOwnRule {
    static let manufacturer = "Homecast"
    static let bridgeModel = "Homecast Bridge"
    static let itemModelPrefix = "Virtual "

    static func isOwn(manufacturer: String?, model: String?, serial: String?, serials: Set<String>) -> Bool {
        if let serial, !serial.isEmpty, !serials.isEmpty {
            return serials.contains { serial == $0 || serial.hasPrefix($0 + "-") }
        }
        guard manufacturer == AppleHomeOwnRule.manufacturer, let model else { return false }
        return model == bridgeModel || model.hasPrefix(itemModelPrefix)
    }
}
