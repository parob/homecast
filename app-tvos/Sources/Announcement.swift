import Foundation

/// What to say on the home's network for a bridge: where it is and its public
/// record. Nothing in it is secret; it is what any accessory broadcasts.
struct Announcement: Codable, Equatable {
    var name: String
    var host: String
    var port: Int
    var txt: [String: String]

    /// From a push, or from the server's answer.
    init?(_ value: Any?) {
        guard let value = value as? [String: Any],
              let host = value["host"] as? String, !host.isEmpty,
              let port = (value["port"] as? NSNumber)?.intValue, port > 0,
              let txt = value["txt"] as? [String: String], txt["id"]?.isEmpty == false else { return nil }
        self.name = value["name"] as? String ?? "Homecast"
        self.host = host
        self.port = port
        self.txt = txt
    }
}

/// The two things this app asks Homecast, neither of which needs an account.
///
/// An Apple TV is in the home and signed in to nothing. It can see Homecast's
/// bridge among the home's accessories and read its serial number, so it asks
/// by serial and is told only what the bridge would broadcast anyway.
enum HomecastServer {
    /// Staging and local servers can be pointed at with
    /// `defaults write cloud.homecast.tv apiBase https://…`.
    static var base: URL {
        UserDefaults.standard.string(forKey: "apiBase").flatMap(URL.init(string:)) ?? URL(string: "https://api.homecast.cloud")!
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// What to announce for the bridge with this serial, or nil: no such
    /// bridge, one whose relay is in the house, or the server not reached.
    static func announcement(serial: String) async -> Announcement? {
        guard let safe = serial.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        var request = URLRequest(url: base.appendingPathComponent("rest/apple-home/announcement/\(safe)"))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Announcement(try? JSONSerialization.jsonObject(with: data))
    }

    /// Ask to be woken when this bridge needs announcing.
    static func register(serial: String, token: String) async {
        var request = URLRequest(url: base.appendingPathComponent("rest/apple-home/announcer"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["serial": serial, "token": token, "platform": "tvos"])
        _ = try? await session.data(for: request)
    }
}

/// The last thing each bridge was known to need saying, kept so that the hub
/// can be told where to look even when Homecast cannot be reached.
enum Remembered {
    private static let key = "announcements"

    static func announcement(for serial: String) -> Announcement? {
        guard let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data], let data = all[serial] else { return nil }
        return try? JSONDecoder().decode(Announcement.self, from: data)
    }

    static func keep(_ announcement: Announcement, for serial: String) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
        all[serial] = try? JSONEncoder().encode(announcement)
        UserDefaults.standard.set(all, forKey: key)
    }
}
