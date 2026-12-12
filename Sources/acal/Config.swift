import Foundation

enum Paths {
    static var configDir: URL {
        let env = ProcessInfo.processInfo.environment
        if let x = env["ACAL_CONFIG_DIR"], !x.isEmpty { return URL(fileURLWithPath: x) }
        if let x = env["XDG_CONFIG_HOME"], !x.isEmpty { return URL(fileURLWithPath: x).appendingPathComponent("acal") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/acal")
    }
    static var config: URL { configDir.appendingPathComponent("config.json") }
    static var rhythm: URL { configDir.appendingPathComponent("rhythm.json") }
}

struct Config {
    static let keys: [(key: String, help: String)] = [
        ("defaultCalendar", "calendar for new events (name, Account/Name or id); unset = Calendar.app's default"),
        ("defaultDuration", "length of new timed events: 30m, 1h, 1h30m"),
        ("defaultAlarms", "alerts for new timed events, before the start: 10m or 10m,1h; none = no alerts"),
        ("defaultAllDayAlarms", "alerts for new all-day events; +9h = 9:00 that day, 15h = 9:00 the day before; none"),
        ("defaultAvailability", "busy | free | tentative"),
        ("workHours", "window `free` searches each day: 09:00-18:00"),
        ("scope", "view = only calendars checked in Calendar.app (default) | all"),
    ]
    static let defaults: [String: String] = [
        "defaultDuration": "30m",
        "defaultAlarms": "10m",
        "defaultAllDayAlarms": "none",
        "defaultAvailability": "busy",
        "workHours": "09:00-18:00",
        "scope": "view",
    ]

    var user: [String: String]

    static func load() -> Config {
        var u: [String: String] = [:]
        if let d = try? Data(contentsOf: Paths.config),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for (k, v) in o { u[k] = "\(v)" }
        }
        return Config(user: u)
    }

    subscript(_ k: String) -> String? {
        if let v = user[k], !v.isEmpty { return v }
        return Config.defaults[k]
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Paths.configDir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: user, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: Paths.config, options: .atomic)
    }

    func validate(_ key: String, _ value: String) throws {
        switch key {
        case "defaultDuration": _ = try parseDuration(value)
        case "defaultAlarms", "defaultAllDayAlarms": _ = try parseAlarmOffsets(value)
        case "defaultAvailability":
            guard ["busy", "free", "tentative"].contains(value) else { throw CLIError("use busy, free or tentative") }
        case "workHours": _ = try parseWindow(value)
        case "scope": guard ["view", "all"].contains(value) else { throw CLIError("use view or all") }
        case "defaultCalendar": break
        default: throw CLIError("unknown config key \(key); keys: \(Config.keys.map(\.key).joined(separator: ", "))")
        }
    }
}

/// "10m,1h" -> [-600, -3600]; "+9h" -> [32400]; "none" -> []
func parseAlarmOffsets(_ s: String) throws -> [TimeInterval] {
    if ["none", "off", ""].contains(s.lowercased()) { return [] }
    return try s.split(separator: ",").map { raw in
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t == "0" || t == "start" { return 0 }
        if t.hasPrefix("+") { return try parseDuration(String(t.dropFirst())) }
        return -(try parseDuration(t.hasPrefix("-") ? String(t.dropFirst()) : t))
    }
}
