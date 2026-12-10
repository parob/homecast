// Answers Apple Home's request for live video with a tile's picture sent as
// very slow H.264, so that opening a tile plays it instead of failing. Without
// this an opened tile is declined, and the Home app says the camera is in use.
//
// Where the video goes depends on where the bridge is. In the house it is sent
// straight to the address the home gives. Behind the front door that address
// is a private one that cannot be reached, so the home is told to send to the
// front door instead, and the video goes back to wherever the home's first
// packet came from: both a phone and a home hub send one before any video has
// reached them (measured 2026-12-06). See `FrontDoorMedia`.
//
// What it is: SetupEndpoints/SelectedRTPStreamConfiguration handling, a
// VideoToolbox encoder fed the same JPEG the tile shows, RTP packetisation
// (RFC 6184, single NAL and FU-A), and SRTP/SRTCP (RFC 3711,
// AES_CM_128_HMAC_SHA1_80). No audio is ever sent.
import CommonCrypto
import CoreGraphics
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import Network
import VideoToolbox

// MARK: SRTP

struct SRTP {
    let rtpKey: Data, rtpAuth: Data, rtpSalt: Data
    let rtcpKey: Data, rtcpAuth: Data, rtcpSalt: Data

    init(masterKey: Data, masterSalt: Data) {
        func derive(_ label: UInt8, _ count: Int) -> Data {
            var x = [UInt8](masterSalt)                    // 14 bytes
            x[7] ^= label                                   // label || 48-bit index 0, right-aligned
            return SRTP.keystream(key: masterKey, iv: Data(x + [0, 0]), count: count)
        }
        rtpKey = derive(0, 16); rtpAuth = derive(1, 20); rtpSalt = derive(2, 14)
        rtcpKey = derive(3, 16); rtcpAuth = derive(4, 20); rtcpSalt = derive(5, 14)
    }

    /// AES in counter mode: the last two bytes of the block count up.
    static func keystream(key: Data, iv: Data, count: Int) -> Data {
        var out = Data(capacity: count + 16)
        var block = [UInt8](iv)
        var counter = 0
        while out.count < count {
            block[14] = UInt8((counter >> 8) & 0xFF) ^ iv[iv.startIndex + 14]
            block[15] = UInt8(counter & 0xFF) ^ iv[iv.startIndex + 15]
            var encrypted = [UInt8](repeating: 0, count: 16)
            var moved = 0
            key.withUnsafeBytes { keyBytes in
                _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyBytes.baseAddress, key.count, nil, block, 16, &encrypted, 16, &moved)
            }
            out.append(contentsOf: encrypted)
            counter += 1
        }
        return out.prefix(count)
    }

    private static func iv(salt: Data, ssrc: UInt32, index: UInt64) -> Data {
        var iv = [UInt8](salt) + [0, 0]
        for byte in 0 ..< 4 { iv[4 + byte] ^= UInt8((ssrc >> (24 - 8 * UInt32(byte))) & 0xFF) }
        for byte in 0 ..< 6 { iv[8 + byte] ^= UInt8((index >> (40 - 8 * UInt64(byte))) & 0xFF) }
        return Data(iv)
    }

    private static func tag(_ key: Data, _ message: Data) -> Data {
        Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: key))).prefix(10)
    }

    /// An RTP packet (12-byte header, no extensions) made into an SRTP one.
    func protect(rtp packet: Data, ssrc: UInt32, sequence: UInt16, rollover: UInt32) -> Data {
        let index = (UInt64(rollover) << 16) | UInt64(sequence)
        let payload = packet.dropFirst(12)
        let stream = SRTP.keystream(key: rtpKey, iv: SRTP.iv(salt: rtpSalt, ssrc: ssrc, index: index), count: payload.count)
        var out = Data(packet.prefix(12))
        out.append(Data(zip(payload, stream).map { $0 ^ $1 }))
        var authenticated = out
        authenticated.append(contentsOf: [UInt8(rollover >> 24), UInt8((rollover >> 16) & 0xFF), UInt8((rollover >> 8) & 0xFF), UInt8(rollover & 0xFF)])
        out.append(SRTP.tag(rtpAuth, authenticated))
        return out
    }

    /// An RTCP packet made into an SRTCP one.
    func protect(rtcp packet: Data, ssrc: UInt32, index: UInt32) -> Data {
        let body = packet.dropFirst(8)
        let stream = SRTP.keystream(key: rtcpKey, iv: SRTP.iv(salt: rtcpSalt, ssrc: ssrc, index: UInt64(index)), count: body.count)
        var out = Data(packet.prefix(8))
        out.append(Data(zip(body, stream).map { $0 ^ $1 }))
        let marked = index | 0x8000_0000                    // E: encrypted
        out.append(contentsOf: [UInt8(marked >> 24), UInt8((marked >> 16) & 0xFF), UInt8((marked >> 8) & 0xFF), UInt8(marked & 0xFF)])
        out.append(SRTP.tag(rtcpAuth, out))
        return out
    }

    /// An SRTCP packet from the other side, checked and opened; nil if its tag does not match.
    func open(rtcp packet: Data) -> Data? {
        guard packet.count >= 8 + 4 + 10 else { return nil }
        let bytes = [UInt8](packet)
        let tagged = Data(bytes[0 ..< bytes.count - 10])
        guard SRTP.tag(rtcpAuth, tagged) == Data(bytes[(bytes.count - 10)...]) else { return nil }
        let word = bytes[(bytes.count - 14) ..< (bytes.count - 10)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let body = Data(bytes[8 ..< bytes.count - 14])
        guard word & 0x8000_0000 != 0 else { return Data(bytes[0 ..< 8]) + body }
        let sender = bytes[4 ..< 8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let stream = SRTP.keystream(key: rtcpKey, iv: SRTP.iv(salt: rtcpSalt, ssrc: sender, index: UInt64(word & 0x7FFF_FFFF)), count: body.count)
        return Data(bytes[0 ..< 8]) + Data(zip(body, stream).map { $0 ^ $1 })
    }

    /// RFC 3711 appendix B.3: the keys its example master key and salt derive.
    static func selfTest() -> Bool {
        func hex(_ string: String) -> Data {
            var data = Data(); var text = Substring(string)
            while text.count >= 2 { data.append(UInt8(text.prefix(2), radix: 16)!); text = text.dropFirst(2) }
            return data
        }
        let srtp = SRTP(masterKey: hex("E1F97A0D3E018BE0D64FA32C06DE4139"), masterSalt: hex("0EC675AD498AFEEBB6960B3AABE6"))
        return srtp.rtpKey == hex("C61E7A93744F39EE10734AFE3FF7A087")
            && srtp.rtpSalt == hex("30CBBC08863D8C85D49DB34A9AE1")
            && srtp.rtpAuth == hex("CEBE321F6FF7716B6FD4AB49AF256A156D38BAA4")
    }
}

// MARK: The stream

final class LiveStillStreamer: VirtualCameraStreamer {
    private let source: VirtualCameraSource
    private let log: (String) -> Void
    fileprivate let queue = DispatchQueue(label: "live-still")

    fileprivate var socket: Int32 = -1
    private var spare: Int32 = -1
    /// Where the bridge is reached when it is not in the house, and the shared
    /// connection video travels over in that case.
    /// Asked each time a stream is set up, never kept: the pass in it is
    /// replaced every time the relay is told what to host, and one held from
    /// when a tile was made is refused two days later.
    private let currentDoor: () -> HAPFrontDoor?
    private var frontDoor: HAPFrontDoor? { currentDoor() }
    private var media: FrontDoorMedia?
    /// Who the video goes to through the front door: whoever's first packet
    /// passed this stream's own check. Nil until one has.
    private var viewer: FrontDoorMedia.Address?
    /// The connection that set the stream up, as the bridge numbers them.
    private var controller: Int?
    /// Set by the self-test so packets can be made with nowhere to send them.
    fileprivate var discarding = false
    fileprivate var srtp: SRTP?
    private var session = Data()
    private let ssrc = UInt32.random(in: 1 ... 0x7FFF_FFFF)
    /// LIVE_FIRST_SEQUENCE starts the counter just short of its wrap, to test the wrap in seconds
    /// rather than waiting an hour for it.
    private var sequence = ProcessInfo.processInfo.environment["LIVE_FIRST_SEQUENCE"].flatMap { UInt16($0) } ?? UInt16.random(in: 0 ..< 1000)
    private var rollover: UInt32 = 0
    private var rtcpIndex: UInt32 = 0
    private var packets: UInt32 = 0, octets: UInt32 = 0
    private var payloadType: UInt8 = 99
    private var mtu = 1200
    private var width = 1280, height = 720
    private var bitrate = 300
    private var encoder: VTCompressionSession?
    private var timer: DispatchSourceTimer?
    private var reader: DispatchSourceRead?
    private var frame = 0
    private var heard = 0
    private var unreadable = 0, reports = 0, reportedLost = 0
    private var reportedHighest: UInt32 = 0
    private var firstSequence: UInt16 = 0
    private var started = Date()
    private let framesPerSecond = 4

    convenience init(source: VirtualCameraSource, frontDoor: HAPFrontDoor? = nil, log: @escaping (String) -> Void) {
        self.init(source: source, door: { frontDoor }, log: log)
    }

    /// `door` is asked for the front door as it stands whenever a stream begins.
    init(source: VirtualCameraSource, door: @escaping () -> HAPFrontDoor?, log: @escaping (String) -> Void) {
        self.source = source
        self.currentDoor = door
        self.log = log
    }

    private var ready: Bool { socket >= 0 || media != nil || discarding }

    // The home says where it will listen and which keys to use; we say where we send from.
    func setUp(_ request: Data, for controller: Int?) -> Data? {
        queue.sync { () -> Data? in
            stopLocked()
            self.controller = controller
            let tlv = HAPTLV(request)
            guard let id = tlv[1], let address = tlv[3].map(HAPTLV.init), let video = tlv[4].map(HAPTLV.init),
                  let host = address[2].flatMap({ String(data: $0, encoding: .utf8) }),
                  let portBytes = address[3], portBytes.count == 2 else { log("live: could not read the request"); return nil }
            let port = UInt16(portBytes[portBytes.startIndex]) | UInt16(portBytes[portBytes.startIndex + 1]) << 8
            let isV6 = address.byte(1) == 1
            guard video.byte(1) == 0, let key = video[2], let salt = video[3], key.count == 16, salt.count == 14 else {
                log("live: the home asked for a cipher this cannot do"); return nil
            }
            let local: String, localPort: UInt16
            if let door = frontDoor {
                // Not in the house. The address the home gave is private and
                // cannot be reached from here; it is told the front door's, and
                // the video follows its first packet back.
                guard !isV6 else { log("live: the front door carries IPv4 only"); return nil }
                srtp = SRTP(masterKey: key, masterSalt: salt)
                session = id
                viewer = nil
                let shared = FrontDoorMedia.shared(for: door)
                media = shared
                shared.listen(self) { [weak self] data, from in self?.queue.async { self?.heard(data, from: from) } }
                (local, localPort) = (door.host, door.publicPort)
                log("live: set up through the front door; the home was told to send to port \(localPort)")
            } else {
                guard let (opened, address, sendingFrom) = LiveStillStreamer.connect(host: host, port: port, v6: isV6) else {
                    log("live: could not open a route to the controller (\(isV6 ? "IPv6" : "IPv4"))"); return nil
                }
                socket = opened
                spare = Darwin.socket(isV6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0)       // an audio port nobody uses
                srtp = SRTP(masterKey: key, masterSalt: salt)
                session = id
                listen()
                (local, localPort) = (address, sendingFrom)
                log("live: set up for a controller on \(isV6 ? "IPv6" : "IPv4") port \(port); sending from port \(localPort)")
            }

            func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
            func le32(_ value: UInt32) -> Data { Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]) }
            var ours = HAPTLV()
            ours.append(1, byte: isV6 ? 1 : 0)
            ours.append(2, Data(local.utf8))
            ours.append(3, le16(localPort))
            ours.append(4, le16(localPort &+ 1))
            var answer = HAPTLV()
            answer.append(1, id)
            answer.append(2, byte: 0)
            answer.append(3, ours.encoded)
            answer.append(4, tlv[4] ?? Data())                 // the same keys, both ways
            answer.append(5, tlv[5] ?? Data())
            answer.append(6, le32(ssrc))
            answer.append(7, le32(ssrc &+ 1))
            return answer.encoded
        }
    }

    func select(_ request: Data) {
        queue.async {
            let tlv = HAPTLV(request)
            let command = tlv[1].map(HAPTLV.init)?.byte(2) ?? 255
            if command == 1 {
                if let video = tlv[2].map(HAPTLV.init) {
                    if let attributes = video[3].map(HAPTLV.init), let w = attributes[1], let h = attributes[2], w.count == 2, h.count == 2 {
                        self.width = Int(w[w.startIndex]) | Int(w[w.startIndex + 1]) << 8
                        self.height = Int(h[h.startIndex]) | Int(h[h.startIndex + 1]) << 8
                    }
                    if let rtp = video[4].map(HAPTLV.init) {
                        if let type = rtp.byte(1) { self.payloadType = type }
                        if let rate = rtp[3], rate.count == 2 { self.bitrate = Int(rate[rate.startIndex]) | Int(rate[rate.startIndex + 1]) << 8 }
                        if let size = rtp[5], size.count == 2 { self.mtu = min(1378, Int(size[size.startIndex]) | Int(size[size.startIndex + 1]) << 8) }
                    }
                }
                self.log("live: start \(self.width)x\(self.height), payload type \(self.payloadType), \(self.bitrate) kbps, packets up to \(self.mtu)")
                self.startLocked()
            } else if command == 0 {
                // The report's highest sequence number carries the count of wraps in its top half.
                let accepted = self.reports > 0 ? Int(self.reportedHighest) - Int(self.firstSequence) + 1 : 0
                self.log("live: the home ended the stream after \(Int(Date().timeIntervalSince(self.started)))s; sent \(self.packets) packets, heard back \(self.heard) times"
                    + " (\(self.reports) reports about our stream, \(self.unreadable) unreadable); it had accepted \(accepted) packets and counted \(self.reportedLost) lost")
                self.stopLocked()
            } else {
                self.log("live: command \(command)")
            }
        }
    }

    /// The controller that asked for this stream has gone. It never said
    /// "end", so without this the stream ran on, encoding and sending to
    /// nobody, until thirty seconds of silence had passed.
    func controllerLeft(_ controller: Int) {
        queue.async {
            guard self.controller == controller, self.isSetUp else { return }
            self.log("live: the controller watching went away; stopped after \(self.packets) packets")
            self.stopLocked()
        }
    }

    /// Whether a stream has been set up and not ended. Call on the queue.
    private var isSetUp: Bool { srtp != nil }
    /// Whether a stream is set up or playing, for whoever is outside.
    var isStreaming: Bool { queue.sync { isSetUp } }

    // MARK: Sockets

    fileprivate static func connect(host: String, port: UInt16, v6: Bool) -> (Int32, String, UInt16)? {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: v6 ? AF_INET6 : AF_INET, ai_socktype: SOCK_DGRAM, ai_protocol: IPPROTO_UDP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var candidates = [host]
        if v6, host.lowercased().hasPrefix("fe80"), !host.contains("%") {
            // A link-local address means nothing without its interface: try each.
            var list: UnsafeMutablePointer<ifaddrs>?
            if getifaddrs(&list) == 0 {
                var names = Set<String>()
                var cursor = list
                while let entry = cursor { names.insert(String(cString: entry.pointee.ifa_name)); cursor = entry.pointee.ifa_next }
                freeifaddrs(list)
                candidates = names.sorted().map { "\(host)%\($0)" }
            }
        }
        for candidate in candidates {
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(candidate, String(port), &hints, &result) == 0, let info = result else { continue }
            defer { freeaddrinfo(result) }
            let opened = Darwin.socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
            guard opened >= 0 else { continue }
            guard Darwin.connect(opened, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else { close(opened); continue }
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let named = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(opened, $0, &length) } }
            guard named == 0 else { close(opened); continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            var service = [CChar](repeating: 0, count: Int(NI_MAXSERV))
            let described = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, length, &text, socklen_t(text.count), &service, socklen_t(service.count), NI_NUMERICHOST | NI_NUMERICSERV) } }
            guard described == 0, let localPort = UInt16(String(cString: service)) else { close(opened); continue }
            let local = String(cString: text).split(separator: "%").first.map(String.init) ?? String(cString: text)
            return (opened, local, localPort)
        }
        return nil
    }

    /// Whatever the controller sends back (its receiver reports) is counted: proof it is listening.
    private func listen() {
        let reading = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        let descriptor = socket
        reading.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0, let self else { return }
            self.heard(Data(buffer[0 ..< count]), from: nil)
        }
        reading.resume()
        reader = reading
    }

    /// Something arrived for this stream. Through the front door it may be
    /// from anyone at all, so it counts only if it passes the stream's own
    /// check; the first that does says where the video is to go.
    private func heard(_ packet: Data, from: FrontDoorMedia.Address?) {
        guard let opened = srtp?.open(rtcp: packet) else {
            if from == nil { heard += 1; unreadable += 1 }
            return
        }
        heard += 1
        lastHeard = Date()
        if let from, from != viewer {
            viewer = from
            log("live: the home is listening; sending through the front door")
        }
        do {
            // The controller's receiver report says how much of what we sent it has accepted.
            let report = opened
            let bytes = [UInt8](report)
            var offset = 0
            while offset + 8 <= bytes.count {                               // a compound packet: walk its parts
                let blocks = Int(bytes[offset] & 0x1F), kind = bytes[offset + 1]
                let words = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                var block = offset + (kind == 200 ? 28 : 8)
                if kind == 200 || kind == 201 {
                    for _ in 0 ..< blocks where block + 24 <= bytes.count {
                        let about = bytes[block ..< block + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                        if about == self.ssrc {
                            self.reportedLost = Int(bytes[block + 5]) << 16 | Int(bytes[block + 6]) << 8 | Int(bytes[block + 7])
                            self.reportedHighest = bytes[block + 8 ..< block + 12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                            self.reports += 1
                        }
                        block += 24
                    }
                }
                offset += (words + 1) * 4
            }
        }
    }

    /// Send one packet to whoever is watching, by whichever route this stream uses.
    private func emit(_ packet: Data) {
        if let media {
            guard let viewer else { return }        // nobody has spoken yet: nowhere to send
            media.send(packet, to: viewer)
        } else if socket >= 0 {
            _ = packet.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, packet.count, 0) }
        }
    }

    // MARK: Encoding and sending

    fileprivate func startLocked() {
        guard ready, srtp != nil else { return }
        started = Date(); lastHeard = Date(); frame = 0; packets = 0; octets = 0; heard = 0
        unreadable = 0; reports = 0; reportedLost = 0; reportedHighest = 0; firstSequence = sequence
        // Each stream has new keys and the home counts its wraps from nought, so ours must too:
        // carried over from a stream that ran past 65,536 packets, every packet would fail its check.
        rollover = 0
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { log("live: no encoder (\(status))"); return }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate * 1000))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: framesPerSecond))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: framesPerSecond * 2))
        VTCompressionSessionPrepareToEncodeFrames(created)
        encoder = created

        let ticking = DispatchSource.makeTimerSource(queue: queue)
        ticking.schedule(deadline: .now(), repeating: 1.0 / Double(framesPerSecond))
        ticking.setEventHandler { [weak self] in self?.tick() }
        ticking.resume()
        timer = ticking
    }

    fileprivate func stopLocked() {
        timer?.cancel(); timer = nil
        reader?.cancel(); reader = nil
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        if socket >= 0 { close(socket); socket = -1 }
        if spare >= 0 { close(spare); spare = -1 }
        media?.stopListening(self)
        media = nil
        viewer = nil
        srtp = nil
        controller = nil
    }

    private var latest: CVPixelBuffer?
    private var drawing = false
    /// The self-test listens here: every RTP payload before it is encrypted, and whether it ends a picture.
    var onPayload: ((Data, Bool) -> Void)?
    private var lastHeard = Date()

    private func tick() {
        guard let encoder else { return }
        // Fetch the picture again about once a second; encode whatever is newest on every tick.
        if frame % framesPerSecond == 0, !drawing {
            drawing = true
            let w = width, h = height
            source.render(width: w, height: h) { [weak self] jpeg in
                let buffer = jpeg.flatMap { LiveStillStreamer.pixels(from: $0, width: w, height: h) }
                self?.queue.async { if let buffer { self?.latest = buffer }; self?.drawing = false }
            }
        }
        // A controller that vanished never says "end": stop when it has been silent for half a minute.
        if onPayload == nil, Date().timeIntervalSince(lastHeard) > 30 {
            log("live: nothing heard from the controller for 30s; stopped after \(packets) packets")
            stopLocked()
            return
        }
        guard let latest else { return }
        let time = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(framesPerSecond))
        let number = frame
        frame += 1
        VTCompressionSessionEncodeFrame(encoder, imageBuffer: latest, presentationTimeStamp: time, duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample else { return }
            self?.queue.async { self?.send(sample, frame: number) }
        }
        if number % (framesPerSecond * 2) == 0 { report() }
    }

    private static func pixels(from jpeg: Data, width: Int, height: Int) -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func send(_ sample: CMSampleBuffer, frame number: Int) {
        guard ready, let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var units: [Data] = []
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            for index in 0 ..< 2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   let pointer { units.append(Data(bytes: pointer, count: size)) }
            }
        }
        var length = 0
        var base: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &base) == kCMBlockBufferNoErr,
              let base else { return }
        let bytes = Data(bytes: base, count: length)
        var offset = 0
        while offset + 4 <= bytes.count {                                   // four-byte lengths, then the unit
            let size = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard size > 0, offset + size <= bytes.count else { break }
            units.append(bytes.subdata(in: offset ..< offset + size))
            offset += size
        }
        let timestamp = UInt32(truncatingIfNeeded: Int(Double(number) / Double(framesPerSecond) * 90000))
        let room = mtu - 12 - 10 - 2
        for (index, unit) in units.enumerated() {
            let last = index == units.count - 1
            if unit.count <= room {
                packet(unit, marker: last, timestamp: timestamp)
            } else {
                let header = unit[unit.startIndex]
                var rest = unit.dropFirst()
                var first = true
                while !rest.isEmpty {
                    let piece = rest.prefix(room)
                    rest = rest.dropFirst(piece.count)
                    var payload = Data([(header & 0xE0) | 28, (first ? 0x80 : 0) | (rest.isEmpty ? 0x40 : 0) | (header & 0x1F)])
                    payload.append(piece)
                    packet(payload, marker: last && rest.isEmpty, timestamp: timestamp)
                    first = false
                }
            }
        }
    }

    private func packet(_ payload: Data, marker: Bool, timestamp: UInt32) {
        guard let srtp else { return }
        onPayload?(payload, marker)
        var header = Data([0x80, (marker ? 0x80 : 0) | payloadType, UInt8(sequence >> 8), UInt8(sequence & 0xFF)])
        header.append(contentsOf: [UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 8) & 0xFF), UInt8(timestamp & 0xFF)])
        header.append(contentsOf: [UInt8(ssrc >> 24), UInt8((ssrc >> 16) & 0xFF), UInt8((ssrc >> 8) & 0xFF), UInt8(ssrc & 0xFF)])
        let protected = srtp.protect(rtp: header + payload, ssrc: ssrc, sequence: sequence, rollover: rollover)
        emit(protected)
        packets &+= 1; octets &+= UInt32(payload.count)
        if sequence == UInt16.max { rollover &+= 1 }
        sequence &+= 1
        lastTimestamp = timestamp
    }

    private var lastTimestamp: UInt32 = 0

    /// A sender report, so the home knows the stream is alive between frames.
    private func report() {
        guard let srtp, ready else { return }
        let now = Date().timeIntervalSince1970 + 2_208_988_800
        let seconds = UInt32(now), fraction = UInt32((now - floor(now)) * 4_294_967_296)
        var body = Data([0x80, 200, 0, 6])
        for value in [ssrc, seconds, fraction, lastTimestamp, packets, octets] {
            body.append(contentsOf: [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
        }
        let protected = srtp.protect(rtcp: body, ssrc: ssrc, index: rtcpIndex)
        rtcpIndex += 1
        emit(protected)
    }
}


// MARK: Video through the front door

/// The one connection a bridge's video travels over when the bridge is not in
/// the house. The front door turns each packet the home sends to the bridge's
/// port into a frame on this connection, saying who sent it, and sends each
/// frame from here to the address it names. Every tile on the bridge shares
/// it: the front door keeps one per bridge.
///
/// A frame is `D`, a two-byte length, four bytes of address, two of port, and
/// the packet.
final class FrontDoorMedia {
    struct Address: Equatable {
        var host: [UInt8]       // four bytes
        var port: UInt16
    }

    private static var open: [String: FrontDoorMedia] = [:]
    private static let lock = NSLock()

    static func shared(for door: HAPFrontDoor) -> FrontDoorMedia {
        lock.lock()
        defer { lock.unlock() }
        let key = "\(door.host):\(door.controlPort):\(door.publicPort)"
        if let existing = open[key] {
            existing.door = door            // a newer pass
            return existing
        }
        let made = FrontDoorMedia(door)
        open[key] = made
        return made
    }

    private var door: HAPFrontDoor
    private let queue = DispatchQueue(label: "cloud.homecast.front-door-media")
    private var connection: NWConnection?
    private var joined = false
    private var listeners: [ObjectIdentifier: (Data, Address) -> Void] = [:]
    private var buffer = Data()

    private init(_ door: HAPFrontDoor) { self.door = door }

    func listen(_ owner: AnyObject, _ handler: @escaping (Data, Address) -> Void) {
        queue.async {
            self.listeners[ObjectIdentifier(owner)] = handler
            self.dialIfNeeded()
        }
    }

    func stopListening(_ owner: AnyObject) {
        queue.async {
            self.listeners[ObjectIdentifier(owner)] = nil
            if self.listeners.isEmpty {
                self.connection?.cancel()
                self.connection = nil
                self.joined = false
            }
        }
    }

    func send(_ packet: Data, to address: Address) {
        queue.async {
            guard self.joined, let connection = self.connection, address.host.count == 4 else { return }
            let length = UInt16(6 + packet.count)
            var frame = Data([0x44, UInt8(length >> 8), UInt8(length & 0xFF)])
            frame.append(contentsOf: address.host)
            frame.append(contentsOf: [UInt8(address.port >> 8), UInt8(address.port & 0xFF)])
            frame.append(packet)
            connection.send(content: frame, completion: .contentProcessed { _ in })
        }
    }

    private func dialIfNeeded() {
        guard connection == nil, !listeners.isEmpty, let port = NWEndpoint.Port(rawValue: door.controlPort) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let dialled = NWConnection(host: NWEndpoint.Host(door.host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        connection = dialled
        joined = false
        buffer = Data()
        dialled.stateUpdateHandler = { [weak self, weak dialled] state in
            guard let self, let dialled, self.connection === dialled else { return }
            switch state {
            case .ready:
                let hello = (try? JSONSerialization.data(withJSONObject: ["pass": self.door.pass, "kind": "media"])) ?? Data()
                dialled.send(content: hello + Data("\n".utf8), completion: .contentProcessed { _ in })
                self.receive(dialled)
            case .failed, .cancelled:
                self.connection = nil
                self.joined = false
                // A stream is waiting on it: try again shortly.
                self.queue.asyncAfter(deadline: .now() + 1) { self.dialIfNeeded() }
            default:
                break
            }
        }
        dialled.start(queue: queue)
    }

    private func receive(_ dialled: NWConnection) {
        dialled.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self, weak dialled] data, _, complete, error in
            guard let self, let dialled, self.connection === dialled else { return }
            if let data { self.buffer.append(data) }
            self.drain()
            if complete || error != nil { dialled.cancel() } else { self.receive(dialled) }
        }
    }

    private func drain() {
        if !joined {
            // First, the front door's answer to the hello: one line.
            guard let end = buffer.firstIndex(of: 0x0A) else { return }
            let line = Data(buffer[buffer.startIndex ..< end])
            buffer = Data(buffer[(end + 1)...])
            let answer = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            guard answer?["ok"] as? Bool == true else { connection?.cancel(); return }
            joined = true
        }
        while buffer.count >= 3 {
            let bytes = [UInt8](buffer.prefix(3))
            let length = Int(bytes[1]) << 8 | Int(bytes[2])
            guard buffer.count >= 3 + length else { return }
            let body = [UInt8](buffer.dropFirst(3).prefix(length))
            buffer = Data(buffer.dropFirst(3 + length))
            guard bytes[0] == 0x44, length >= 6 else { continue }
            let from = Address(host: Array(body[0 ..< 4]), port: UInt16(body[4]) << 8 | UInt16(body[5]))
            let packet = Data(body[6...])
            // Every stream is offered it; the one whose keys it was sealed with takes it.
            for handler in listeners.values { handler(packet, from) }
        }
    }
}

// MARK: Self-test

extension LiveStillStreamer {
    /// Runs the real encoder and packetiser on a picture for a few seconds,
    /// puts the packets back together the way a receiver does (RFC 6184), and
    /// decodes the result. Writes the decoded picture as a PNG to look at.
    /// It proves the stream carries the picture; it says nothing about SRTP,
    /// which Apple's own receiver reports cover.
    static func selfTest(source: VirtualCameraSource, output: URL) -> Bool {
        let streamer = LiveStillStreamer(source: source, log: { print("  \($0)") })
        var units: [Data] = [], partial = Data(), pictures = 0
        var decoded: CVPixelBuffer?
        var format: CMVideoFormatDescription?
        var decoder: VTDecompressionSession?
        let lock = NSLock()

        func decode(_ unit: Data) {
            let kind = unit[unit.startIndex] & 0x1F
            guard kind == 1 || kind == 5, let format else { return }
            if decoder == nil {
                let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
                VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                             imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &decoder)
            }
            guard let decoder else { return }
            var framed = Data([UInt8(unit.count >> 24), UInt8((unit.count >> 16) & 0xFF), UInt8((unit.count >> 8) & 0xFF), UInt8(unit.count & 0xFF)])
            framed.append(unit)
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: framed.count, blockAllocator: nil, customBlockSource: nil,
                                                     offsetToData: 0, dataLength: framed.count, flags: 0, blockBufferOut: &block) == noErr, let block else { return }
            framed.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: framed.count) }
            var sample: CMSampleBuffer?
            var size = framed.count
            guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
            VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr, let image { decoded = image; pictures += 1 }
            }
        }

        streamer.onPayload = { payload, _ in
            lock.lock(); defer { lock.unlock() }
            let first = payload[payload.startIndex]
            var unit: Data?
            if first & 0x1F == 28 {                                  // a piece of a larger unit
                let header = payload[payload.startIndex + 1]
                if header & 0x80 != 0 { partial = Data([(first & 0xE0) | (header & 0x1F)]) }
                partial.append(payload.dropFirst(2))
                if header & 0x40 != 0 { unit = partial; partial = Data() }
            } else {
                unit = payload
            }
            guard let unit else { return }
            units.append(unit)
            let kind = unit[unit.startIndex] & 0x1F
            if kind == 8, format == nil, let sps = units.last(where: { $0[$0.startIndex] & 0x1F == 7 }) {
                let made: OSStatus = sps.withUnsafeBytes { spsBytes in unit.withUnsafeBytes { ppsBytes in
                    let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!, ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                    let sizes = [sps.count, unit.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                                                                              parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                } }
                if made != noErr { print("  could not read the stream's parameters (\(made))") }
            }
            decode(unit)
        }

        // A socket that goes nowhere and keys of zeroes: only the packets matter here.
        guard let (opened, _, _) = connect(host: "127.0.0.1", port: 9, v6: false) else { return false }
        streamer.queue.sync {
            streamer.socket = opened
            streamer.srtp = SRTP(masterKey: Data(count: 16), masterSalt: Data(count: 14))
            streamer.startLocked()
        }
        Thread.sleep(forTimeInterval: 4)
        streamer.queue.sync { streamer.stopLocked() }
        lock.lock(); defer { lock.unlock() }
        let kinds = Dictionary(grouping: units, by: { $0[$0.startIndex] & 0x1F }).mapValues(\.count)
        print("  units by kind: \(kinds.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")); pictures decoded: \(pictures)")
        guard let decoded else { return false }
        CVPixelBufferLockBaseAddress(decoded, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(decoded), width: CVPixelBufferGetWidth(decoded), height: CVPixelBufferGetHeight(decoded),
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(decoded), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) && pictures > 0
    }
}
