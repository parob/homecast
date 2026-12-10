import CoreGraphics
import CoreText
import Foundation
import ImageIO

// Things that exist only in software, shown in Apple Home.
//
// Apple's Home app has one place that shows an arbitrary picture: a camera
// tile. A virtual camera is a HomeKit camera accessory hosted by this Mac
// whose "lens" is whatever a `VirtualCameraSource` draws, so anything Homecast
// can render can appear in Apple Home, in the home's own tiles, for every
// member, at home and away.
//
// They are held by a bridge: one accessory the person adds to their home
// once, behind which Homecast adds and removes cameras as it likes. The home
// picks each change up by itself within seconds.
//
// It has to be this Mac: the home's hub only talks to accessories on its own
// network, so the bridge is hosted by a Homecast relay that lives there.
//
// What is here is the still picture, which is what the tile shows and
// refreshes. Live video (what opening the tile asks for) is not implemented:
// the camera declines the stream, and Home keeps showing the last still.

/// Whatever supplies a virtual camera's picture.
protocol VirtualCameraSource: AnyObject {
    /// Produce a JPEG of about the size asked for. Answer on any queue; nil if nothing can be drawn.
    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void)
}

/// One thing a bridge holds in Apple Home.
struct BridgedItem {
    /// The caller's own name for it. It must never change and never be given
    /// to something else: the home knows the accessory by the number the
    /// bridge keeps against this.
    let id: String
    /// What Apple Home calls it until the person renames it there.
    let name: String
    let model: String
    /// Its services, after the Accessory Information every accessory starts
    /// with. ADD NEW ONES AT THE END, and new characteristics at the end of
    /// their service: each one's number comes from its position, and a home
    /// that already holds the accessory remembers what every number was.
    /// Inserting above renumbers what follows, and that home then stops
    /// asking a camera for pictures (seen 2026-12-05).
    let services: [HAPService]
    /// Where its picture comes from, if it is a camera.
    let source: VirtualCameraSource?
    /// What plays when it is opened, if anything does. Kept here so the bridge
    /// can tell it when the controller watching has gone.
    let streamer: VirtualCameraStreamer?

    init(id: String, name: String, model: String, services: [HAPService], source: VirtualCameraSource? = nil,
         streamer: VirtualCameraStreamer? = nil) {
        self.id = id
        self.name = name
        self.model = model
        self.services = services
        self.source = source
        self.streamer = streamer
    }

    /// A camera whose picture is whatever `source` draws. With no `streamer`
    /// it declines live video, which is all the app does.
    static func camera(id: String, name: String, source: VirtualCameraSource,
                       extraServices: [HAPService] = [], streamer: VirtualCameraStreamer? = nil) -> BridgedItem {
        BridgedItem(id: id, name: name, model: "Virtual Camera",
                    services: cameraServices(streamer: streamer) + extraServices, source: source, streamer: streamer)
    }

    /// Home only treats an accessory as a camera — and only then asks it for
    /// pictures — when it is declared as fully as the cameras it already
    /// works with: two streams, the usual sizes at 30 frames a second, and
    /// audio with its microphone. Declared with one stream, three sizes at 15
    /// frames a second and no microphone, Home paired, wrote "active", and
    /// then never asked for a single picture: the tile read "No Response"
    /// (measured 2026-12-05, iOS and macOS 27, with or without a home hub).
    /// Which of those differences Home actually insists on has not been
    /// separated.
    ///
    /// The values are the ones a hap-nodejs camera publishes when it is
    /// configured the way homebridge-camera-ffmpeg configures one. They
    /// describe what a stream *could* be; see `declineStream`.
    static func cameraServices(streamer: VirtualCameraStreamer? = nil) -> [HAPService] {
        func streamManagement() -> HAPService {
            let setupEndpoints = HAPCharacteristic(type: "118", format: "tlv8", permissions: ["pr", "pw"], value: "AgEC")
            setupEndpoints.onWrite = { [weak setupEndpoints] written in
                if let streamer, let encoded = written as? String, let request = Data(base64Encoded: encoded),
                   let answer = streamer.setUp(request, for: setupEndpoints?.writtenBy) {
                    setupEndpoints?.value = answer.base64EncodedString()
                } else {
                    setupEndpoints?.value = declineStream(written)
                }
            }
            let selected = HAPCharacteristic(type: "117", format: "tlv8", permissions: ["pr", "pw"], value: "AQMCAQI=")
            selected.onWrite = { written in
                if let encoded = written as? String, let request = Data(base64Encoded: encoded) { streamer?.select(request) }
            }
            return HAPService(type: "110", characteristics: [
                HAPCharacteristic(type: "120", format: "tlv8", permissions: ["ev", "pr"], value: "AQEA"),
                HAPCharacteristic(type: "115", format: "tlv8", permissions: ["pr"], value: supportedAudio),
                HAPCharacteristic(type: "116", format: "tlv8", permissions: ["pr"], value: "AgEA"),
                HAPCharacteristic(type: "114", format: "tlv8", permissions: ["pr"], value: supportedVideo),
                HAPCharacteristic(type: "B0", format: "uint8", permissions: ["ev", "pr", "pw"], value: 1,
                                  extras: ["minValue": 0, "maxValue": 1, "minStep": 1, "valid-values": [0, 1]]),
                selected,
                setupEndpoints,
            ])
        }
        return [
            streamManagement(),
            // The microphone that declaring audio brings with it. Nothing is ever heard.
            HAPService(type: "112", characteristics: [
                HAPCharacteristic(type: "11A", format: "bool", permissions: ["ev", "pr", "pw"], value: 0),
                HAPCharacteristic(type: "119", format: "uint8", permissions: ["ev", "pr", "pw"], value: 100,
                                  extras: ["minValue": 0, "maxValue": 100, "minStep": 1, "unit": "percentage"]),
            ]),
            streamManagement(),
        ]
    }

    /// AAC-ELD at 16 kHz, no comfort noise.
    private static let supportedAudio = "AQ4BAQICCQEBAQIBAAMBAQIBAA=="

    /// H.264 — baseline, main and high profiles at levels 3.1, 3.2 and 4.0 —
    /// at eleven sizes from 320×180 to 1920×1080 and 1600×1200.
    private static let supportedVideo = "AcUBAQACHQEBAAAAAQEBAAABAQICAQAAAAIBAQAAAgECAwEAAwsBAkABAgK0AAMBHgAAAwsBAkABAgLwAAMBDwAAAwsBAkABAgLwAAMBHgAAAwsBAuABAgIOAQMBHgAAAwsBAuABAgJoAQMBHgAAAwsBAoACAgJoAQMBHgAAAwsBAoACAgLgAQMBHgAAAwsBAgAFAgLQAgMBHgAAAwsBAgAFAgLAAwMBHgAAAwsBAoAHAgI4BAMBHgAAAwsBAkAGAgKwBAMBHg=="

    /// The answer to "set up a video stream": the same session, marked as an error.
    /// Home reads this straight after writing its request, and stops waiting.
    private static func declineStream(_ written: Any) -> String {
        var answer = HAPTLV()
        if let encoded = written as? String, let request = Data(base64Encoded: encoded),
           let session = HAPTLV(request)[1] {
            answer.append(1, session)
        }
        answer.append(2, byte: 2)
        return answer.encoded.base64EncodedString()
    }
}

/// Answers a home that asks a camera for live video. The app has none, so
/// every camera declines; the seam exists so the command-line harness can try
/// one without the camera's declaration changing.
protocol VirtualCameraStreamer: AnyObject {
    /// The home's "set up a stream" request (TLV8). Return the reply, or nil
    /// to decline. `controller` is the connection that asked, as the bridge
    /// numbers them; it is named again in `controllerLeft` when it ends.
    func setUp(_ request: Data, for controller: Int?) -> Data?
    /// The home chose a stream configuration, or ended one (TLV8).
    func select(_ request: Data)
    /// A controller's connection ended. A controller that goes away mid-stream
    /// never says "end": whatever it was watching stops here, not when half a
    /// minute of silence has passed.
    func controllerLeft(_ controller: Int)
}

/// The accessory a person adds to their home once, and everything Homecast
/// then keeps behind it.
final class VirtualBridge: HAPAccessoryServerDelegate {
    let name: String
    /// Called on the main queue when the bridge is added to, or removed from, a home.
    var onPairingChange: (() -> Void)?

    private let server: HAPAccessoryServer
    private let numbersURL: URL
    private let lock = NSLock()
    private var items: [BridgedItem] = []
    private var numbers: Numbers
    /// The bridge's serial number: its accessory id without the colons. Every
    /// item's serial starts with it, which is how Homecast recognises its own
    /// accessories when they come back to it from Apple. Read once: asking the
    /// server for it while holding `lock` could wait for ever on a picture
    /// request that was waiting for `lock`.
    let serial: String

    /// Which accessory number each item was given. A number is never handed
    /// to a second item, even after the first is gone: to the home, a number
    /// that comes back is the old accessory returning, with its old room,
    /// name and automations.
    struct Numbers: Codable, Equatable {
        var next = 2          // 1 is the bridge itself
        var ids: [String: Int] = [:]
    }

    /// Everything the bridge must remember to be the same bridge again: who it
    /// is and which number each item has. Kept on this Mac, and handed to
    /// `onRememberedChange` so it can be kept somewhere that outlives it.
    struct Remembered: Codable {
        var identity: HAPIdentity
        var numbers: Numbers
    }

    /// Called on the main queue whenever what the bridge remembers changes.
    var onRememberedChange: ((Remembered) -> Void)?
    /// Called on the main queue when a controller's session begins or ends, or
    /// the home adds or removes one.
    var onActivityChange: (() -> Void)?
    /// Called on the main queue when what should be announced changes.
    var onAnnouncementChange: (() -> Void)?

    /// Step-by-step diagnostics from the accessory server. Set before `start()`.
    var trace: ((String) -> Void)? {
        get { server.trace }
        set { server.trace = newValue }
    }

    /// `remembered`, when given, is who this bridge is and what it numbered,
    /// from wherever that is kept. `frontDoor` is where it is reached when it
    /// is not in the house; without one it listens here and announces itself.
    init(name: String, storageURL: URL, port: UInt16 = 0, remembered: Remembered? = nil,
         frontDoor: HAPFrontDoor? = nil, log: @escaping (String) -> Void = { _ in }) {
        self.name = name
        numbersURL = storageURL.deletingPathExtension().appendingPathExtension("items.json")
        if let remembered {
            numbers = remembered.numbers
            VirtualBridge.save(numbers, to: numbersURL)
        } else {
            numbers = (try? JSONDecoder().decode(Numbers.self, from: Data(contentsOf: numbersURL))) ?? Numbers()
        }
        server = HAPAccessoryServer(name: name, model: "Homecast Bridge", category: HAPAccessoryServer.Category.bridge,
                                    accessories: [], storageURL: storageURL, port: port,
                                    identity: remembered?.identity, frontDoor: frontDoor, log: log)
        serial = server.deviceID.replacingOccurrences(of: ":", with: "")
        server.delegate = self
        server.onIdentityChange = { [weak self] _ in self?.rememberedChanged() }
        server.onSessionsChange = { [weak self] in self?.onActivityChange?() }
        server.onAnnouncementChange = { [weak self] in self?.onAnnouncementChange?() }
        server.onControllerLeft = { [weak self] controller in self?.controllerLeft(controller) }
        server.setAccessories(accessories(for: []))
    }

    private static func save(_ numbers: Numbers, to url: URL) {
        guard let data = try? JSONEncoder().encode(numbers) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Everything the bridge remembers, as it stands.
    var remembered: Remembered {
        let identity = server.remembered
        lock.lock()
        defer { lock.unlock() }
        return Remembered(identity: identity, numbers: numbers)
    }

    private func rememberedChanged() {
        let now = remembered
        DispatchQueue.main.async { [weak self] in self?.onRememberedChange?(now) }
    }

    /// Everything the bridge should hold, replacing what it held before.
    /// Items no longer listed leave the home; new ones join it.
    func setItems(_ replacement: [BridgedItem]) {
        lock.lock()
        var changed = false
        for item in replacement where numbers.ids[item.id] == nil {
            numbers.ids[item.id] = numbers.next
            numbers.next += 1
            changed = true
        }
        if changed { VirtualBridge.save(numbers, to: numbersURL) }
        items = replacement
        let list = accessories(for: replacement)
        lock.unlock()
        server.setAccessories(list)
        if changed { rememberedChanged() }
    }

    /// A controller's connection ended: whatever it was watching stops.
    func controllerLeft(_ controller: Int) {
        lock.lock()
        let streamers = items.compactMap(\.streamer)
        lock.unlock()
        for streamer in streamers { streamer.controllerLeft(controller) }
    }

    /// The thing an accessory number belongs to, if this bridge gave it out.
    func itemID(forAccessoryNumber number: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return numbers.ids.first { $0.value == number }?.key
    }

    /// The accessory number the home knows an item by, once it has been listed.
    func accessoryNumber(for id: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return numbers.ids[id]
    }

    var itemIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items.map(\.id)
    }

    /// Change a value the home can see, and tell every controller watching it.
    /// `momentary` is for things that happen rather than are — a button press,
    /// a doorbell ring: the event is sent and nothing is left to read.
    func update(_ characteristic: HAPCharacteristic, to value: Any, of itemID: String, momentary: Bool = false) {
        lock.lock()
        let number = numbers.ids[itemID]
        lock.unlock()
        guard let number else { return }
        server.update(characteristic, to: value, accessoryID: number, momentary: momentary)
    }

    /// Call with the lock held.
    private func accessories(for items: [BridgedItem]) -> [HAPAccessory] {
        func information(name: String, model: String, serial: String) -> HAPService {
            HAPService(type: "3E", characteristics: [
                HAPCharacteristic(type: "14", format: "bool", permissions: ["pw"]),
                HAPCharacteristic(type: "20", format: "string", permissions: ["pr"], value: "Homecast", extras: ["maxLen": 64]),
                HAPCharacteristic(type: "21", format: "string", permissions: ["pr"], value: model, extras: ["maxLen": 64]),
                HAPCharacteristic(type: "23", format: "string", permissions: ["pr"], value: name, extras: ["maxLen": 64]),
                HAPCharacteristic(type: "30", format: "string", permissions: ["pr"], value: serial, extras: ["maxLen": 64]),
                HAPCharacteristic(type: "52", format: "string", permissions: ["pr"], value: "1.0.0"),
            ])
        }
        let bridge = HAPAccessory(accessoryID: 1, services: [
            information(name: name, model: "Homecast Bridge", serial: serial),
            HAPService(type: "A2", characteristics: [
                HAPCharacteristic(type: "37", format: "string", permissions: ["pr"], value: "1.1.0", extras: ["maxLen": 64]),
            ]),
        ])
        return [bridge] + items.compactMap { item in
            guard let number = numbers.ids[item.id] else { return nil }
            return HAPAccessory(accessoryID: number, services:
                [information(name: item.name, model: item.model, serial: "\(serial)-\(number)")] + item.services)
        }
    }

    var setupCode: String { server.setupCode }
    var setupURI: String { server.setupURI }
    var isPaired: Bool { server.isPaired }
    var port: UInt16? { server.port }
    /// How many controllers the home has registered with the bridge.
    var controllerCount: Int { server.controllerCount }
    /// How many of them have a session open right now.
    var sessionCount: Int { server.sessionCount }
    /// How many of those have stayed: see `HAPAccessoryServer.steadyAfter`.
    var steadySessionCount: Int { server.steadySessionCount }
    /// How many times the setup code has been tried and been wrong.
    var failedSetupAttempts: Int { server.failedSetupAttempts }
    /// Whether it has been tried wrong so often that it is no longer accepted.
    /// Only a new bridge, with a new code, can be added after that.
    var setupIsLocked: Bool { server.setupIsLocked }
    /// What to announce for Apple Home to find the bridge.
    var announcement: HAPAnnouncement { server.announcement }
    var frontDoor: HAPFrontDoor? { server.frontDoor }
    func renew(pass: String) { server.renew(pass: pass) }

    func start() throws { try server.start() }
    func stop() { server.stop() }
    func removeFromHome() { server.removeAllPairings() }

    // MARK: HAPAccessoryServerDelegate

    func accessoryServer(_ server: HAPAccessoryServer, imageFor accessoryID: Int, width: Int, height: Int,
                         completion: @escaping (Data?) -> Void) {
        lock.lock()
        let source = items.first { numbers.ids[$0.id] == accessoryID }?.source
        lock.unlock()
        guard let source else {
            completion(nil)
            return
        }
        source.render(width: width, height: height, completion: completion)
    }

    func accessoryServerDidChangePairing(_ server: HAPAccessoryServer) {
        onPairingChange?()
    }
}

/// A picture someone else made: the latest one handed over is what the
/// camera shows. This is how anything drawn outside this file — by the web
/// app, say — becomes a tile.
final class StoredImageSource: VirtualCameraSource {
    private let lock = NSLock()
    private var image: Data?

    init(_ image: Data? = nil) { self.image = image }

    /// A JPEG. Home is not particular about its size matching what it asked for.
    func set(_ image: Data?) {
        lock.lock()
        self.image = image
        lock.unlock()
    }

    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void) {
        lock.lock()
        let image = self.image
        lock.unlock()
        completion(image)
    }
}

// MARK: - A first picture: the time

/// A clock. It is the test card for virtual cameras: every still is visibly
/// different from the last, so a glance at the tile shows whether Apple Home
/// is really fetching new pictures and how stale the one on screen is.
final class ClockCameraSource: VirtualCameraSource {
    func render(width: Int, height: Int, completion: @escaping (Data?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(ClockCameraSource.draw(width: width, height: height, at: Date()))
        }
    }

    static func draw(width requestedWidth: Int, height requestedHeight: Int, at now: Date) -> Data? {
        let width = max(320, min(1920, requestedWidth))
        let height = max(180, min(1080, requestedHeight))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let ink = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let muted = CGColor(red: 0.56, green: 0.60, blue: 0.66, alpha: 1)
        let accent = CGColor(red: 0.31, green: 0.55, blue: 1, alpha: 1)

        context.setFillColor(CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // The face, on the left.
        let centre = CGPoint(x: w * 0.27, y: h * 0.5)
        let radius = h * 0.34
        context.setStrokeColor(muted)
        context.setLineWidth(max(2, h * 0.008))
        context.strokeEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
        context.setLineCap(.round)
        for tick in 0 ..< 12 {
            let angle = CGFloat(tick) / 12 * 2 * .pi
            let inner = radius * (tick % 3 == 0 ? 0.82 : 0.90)
            context.move(to: point(centre, angle, inner))
            context.addLine(to: point(centre, angle, radius * 0.96))
        }
        context.strokePath()

        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: now)
        let seconds = CGFloat(parts.second ?? 0)
        let minutes = CGFloat(parts.minute ?? 0) + seconds / 60
        let hours = CGFloat((parts.hour ?? 0) % 12) + minutes / 60
        hand(context, centre, angle: hours / 12 * 2 * .pi, length: radius * 0.52, width: h * 0.022, colour: ink)
        hand(context, centre, angle: minutes / 60 * 2 * .pi, length: radius * 0.78, width: h * 0.014, colour: ink)
        hand(context, centre, angle: seconds / 60 * 2 * .pi, length: radius * 0.86, width: h * 0.006, colour: accent)
        context.setFillColor(accent)
        let hub = h * 0.018
        context.fillEllipse(in: CGRect(x: centre.x - hub, y: centre.y - hub, width: hub * 2, height: hub * 2))

        // The same time in words and figures, on the right.
        let time = DateFormatter()
        time.dateFormat = "HH:mm"
        let date = DateFormatter()
        date.dateFormat = "EEEE d MMMM"
        let stamp = DateFormatter()
        stamp.dateFormat = "HH:mm:ss"
        let left = w * 0.54
        text(context, time.string(from: now), size: h * 0.26, bold: true, colour: ink, at: CGPoint(x: left, y: h * 0.48))
        text(context, date.string(from: now), size: h * 0.062, bold: false, colour: muted, at: CGPoint(x: left, y: h * 0.36))
        text(context, "Picture taken \(stamp.string(from: now))", size: h * 0.045, bold: false, colour: muted,
             at: CGPoint(x: left, y: h * 0.26))
        text(context, "Homecast", size: h * 0.05, bold: true, colour: accent, at: CGPoint(x: left, y: h * 0.80))

        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// A point on the dial: the angle runs clockwise from twelve o'clock.
    private static func point(_ centre: CGPoint, _ angle: CGFloat, _ distance: CGFloat) -> CGPoint {
        CGPoint(x: centre.x + sin(angle) * distance, y: centre.y + cos(angle) * distance)
    }

    private static func hand(_ context: CGContext, _ centre: CGPoint, angle: CGFloat, length: CGFloat,
                             width: CGFloat, colour: CGColor) {
        context.setStrokeColor(colour)
        context.setLineWidth(max(1.5, width))
        context.move(to: centre)
        context.addLine(to: point(centre, angle, length))
        context.strokePath()
    }

    private static func text(_ context: CGContext, _ string: String, size: CGFloat, bold: Bool, colour: CGColor,
                             at origin: CGPoint) {
        let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): colour,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        context.textPosition = origin
        CTLineDraw(line, context)
    }
}
