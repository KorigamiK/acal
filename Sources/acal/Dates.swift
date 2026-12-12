import Foundation

var cal: Calendar { Calendar.current }

func startOfDay(_ d: Date) -> Date { cal.startOfDay(for: d) }
func addDays(_ d: Date, _ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: d)! }
func at(_ day: Date, _ hm: (Int, Int)) -> Date {
    cal.date(bySettingHour: hm.0, minute: hm.1, second: 0, of: day)!
}

private nonisolated(unsafe) var formatterCache: [String: DateFormatter] = [:]
private let formatterLock = NSLock()

/// Cached en_US_POSIX formatter for a pattern. The cache is locked because tests run in
/// parallel; DateFormatter itself is thread-safe for formatting and parsing.
func fmt(_ pattern: String) -> DateFormatter {
    formatterLock.lock()
    defer { formatterLock.unlock() }
    if let f = formatterCache[pattern] { return f }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .current
    f.dateFormat = pattern
    formatterCache[pattern] = f
    return f
}

private let isoOut: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.timeZone = .current
    f.formatOptions = [.withInternetDateTime]
    return f
}()

func iso(_ d: Date) -> String { isoOut.string(from: d) }
func ymd(_ d: Date) -> String { fmt("yyyy-MM-dd").string(from: d) }
func hm(_ d: Date) -> String { fmt("HH:mm").string(from: d) }
func dayHeader(_ d: Date) -> String { fmt("EEE d MMM yyyy").string(from: d) }

struct When {
    let date: Date
    let hasTime: Bool
}

let weekdayNumbers: [String: Int] = [
    "sun": 1, "sunday": 1, "mon": 2, "monday": 2, "tue": 3, "tues": 3, "tuesday": 3,
    "wed": 4, "weds": 4, "wednesday": 4, "thu": 5, "thur": 5, "thurs": 5, "thursday": 5,
    "fri": 6, "friday": 6, "sat": 7, "saturday": 7,
]
let weekdayShort = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

/// "15:00", "9:30", "3pm", "3:30pm", "noon", "midnight". A bare number is not a time.
func parseTimeOfDay(_ raw: String) -> (Int, Int)? {
    var t = raw.lowercased().replacingOccurrences(of: " ", with: "")
    if t == "noon" { return (12, 0) }
    if t == "midnight" { return (0, 0) }
    var ampm: String?
    if t.hasSuffix("am") || t.hasSuffix("pm") {
        ampm = String(t.suffix(2))
        t = String(t.dropLast(2))
    }
    let parts = t.split(whereSeparator: { $0 == ":" || $0 == "." }).map(String.init)
    guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
          let h = Int(parts[0]) else { return nil }
    let m = parts.count == 2 ? Int(parts[1])! : 0
    if ampm == nil && parts.count == 1 { return nil }
    guard (0..<60).contains(m) else { return nil }
    var hour = h
    if let ap = ampm {
        guard (1...12).contains(h) else { return nil }
        if ap == "pm" && h != 12 { hour += 12 }
        if ap == "am" && h == 12 { hour = 0 }
    }
    guard (0..<24).contains(hour) else { return nil }
    return (hour, m)
}

/// A day with no time: today, tomorrow, fri, next mon, 2026-12-15, dec 15, 15 dec 2026.
func parseDay(_ raw: String, now: Date) -> Date? {
    let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
    let today = startOfDay(now)
    switch s {
    case "today": return today
    case "tomorrow", "tmrw", "tmr": return addDays(today, 1)
    case "yesterday": return addDays(today, -1)
    default: break
    }
    var words = s.split(separator: " ").map(String.init)
    var next = false
    if words.first == "next" { next = true; words.removeFirst() } else if words.first == "this" { words.removeFirst() }
    if words.count == 1, let wd = weekdayNumbers[words[0]] {
        var delta = (wd - cal.component(.weekday, from: today) + 7) % 7
        if next && delta == 0 { delta = 7 }
        return addDays(today, delta)
    }
    if words == ["week"] && next {
        // next Monday
        let delta = (2 - cal.component(.weekday, from: today) + 7) % 7
        return addDays(today, delta == 0 ? 7 : delta)
    }
    let body = words.joined(separator: " ")
    for f in ["yyyy-MM-dd", "yyyy/MM/dd", "d MMM yyyy", "d MMMM yyyy", "MMM d yyyy", "MMMM d yyyy",
              "MMM d, yyyy", "MMMM d, yyyy"] {
        if let d = fmt(f).date(from: body) { return startOfDay(d) }
    }
    for f in ["d MMM", "d MMMM", "MMM d", "MMMM d"] {
        if let d = fmt(f).date(from: body) {
            var c = cal.dateComponents([.month, .day], from: d)
            c.year = cal.component(.year, from: today)
            if let r = cal.date(from: c) {
                // "jan 3" in December means next year
                return r < addDays(today, -60) ? cal.date(byAdding: .year, value: 1, to: r)! : r
            }
        }
    }
    return nil
}

func wholeMinute(_ d: Date) -> Date { Date(timeIntervalSince1970: (d.timeIntervalSince1970 / 60).rounded(.down) * 60) }

/// +2h, -30m, +3d, -1w, +1mo (relative to now; d/w/mo snap to the start of that day)
private func parseRelative(_ s: String, now: Date) -> When? {
    guard let re = try? NSRegularExpression(pattern: #"^([+-])(\d+)\s*(m|min|mins|h|hr|hrs|d|w|wk|mo)$"#),
          let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
    let sign = s[Range(m.range(at: 1), in: s)!] == "-" ? -1 : 1
    let n = Int(s[Range(m.range(at: 2), in: s)!])! * sign
    switch String(s[Range(m.range(at: 3), in: s)!]) {
    case "m", "min", "mins": return When(date: wholeMinute(now.addingTimeInterval(Double(n) * 60)), hasTime: true)
    case "h", "hr", "hrs": return When(date: wholeMinute(now.addingTimeInterval(Double(n) * 3600)), hasTime: true)
    case "d": return When(date: addDays(startOfDay(now), n), hasTime: false)
    case "w", "wk": return When(date: addDays(startOfDay(now), 7 * n), hasTime: false)
    default: return When(date: cal.date(byAdding: .month, value: n, to: startOfDay(now))!, hasTime: false)
    }
}

func parseWhen(_ raw: String, now: Date = Date()) throws -> When {
    let s = raw.trimmingCharacters(in: .whitespaces)
    let l = s.lowercased()
    if l == "now" { return When(date: now, hasTime: true) }
    if let r = parseRelative(l, now: now) { return r }

    let isoIn = ISO8601DateFormatter()
    for o: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
        isoIn.formatOptions = o
        if let d = isoIn.date(from: s) { return When(date: d, hasTime: true) }
    }
    for f in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
        if let d = fmt(f).date(from: s) { return When(date: d, hasTime: true) }
    }

    var tokens: [String] = []
    for t in l.split(separator: " ").map(String.init) where t != "at" && t != "@" {
        if (t == "am" || t == "pm"), let last = tokens.popLast() { tokens.append(last + t) } else { tokens.append(t) }
    }
    if let last = tokens.last, let t = parseTimeOfDay(last) {
        let dayPart = tokens.dropLast().joined(separator: " ")
        if let d = dayPart.isEmpty ? startOfDay(now) : parseDay(dayPart, now: now) {
            return When(date: at(d, t), hasTime: true)
        }
    } else if tokens.count > 1, let t = parseTimeOfDay(tokens[0]),
              let d = parseDay(tokens.dropFirst().joined(separator: " "), now: now) {
        return When(date: at(d, t), hasTime: true)
    } else if let d = parseDay(tokens.joined(separator: " "), now: now) {
        return When(date: d, hasTime: false)
    }

    // Last resort: Foundation's natural-language detector ("next tuesday at 4").
    if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
       let m = det.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let d = m.date {
        return When(date: d, hasTime: true)
    }
    throw CLIError("can't read date \"\(raw)\"; try 2026-12-15 14:00, tomorrow 3pm, fri 10:00, +2h, +3d")
}

/// End of a range: a bare day means "through the end of that day".
func rangeEnd(_ w: When) -> Date { w.hasTime ? w.date : addDays(startOfDay(w.date), 1) }

/// 30m, 1h, 1h30m, 1.5h, 2d, 90 (minutes)
func parseDuration(_ raw: String) throws -> TimeInterval {
    let t = raw.lowercased().replacingOccurrences(of: " ", with: "")
    if let n = Double(t) { return n * 60 }
    let re = try! NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)([a-z]+)"#)
    var total = 0.0
    var consumed = 0
    for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
        let n = Double(t[Range(m.range(at: 1), in: t)!])!
        let unit = String(t[Range(m.range(at: 2), in: t)!])
        let secs: Double
        switch unit {
        case "w", "wk", "wks", "week", "weeks": secs = 604_800
        case "d", "day", "days": secs = 86400
        case "h", "hr", "hrs", "hour", "hours": secs = 3600
        case "m", "min", "mins", "minute", "minutes": secs = 60
        default: throw CLIError("bad duration unit in \"\(raw)\"")
        }
        total += n * secs
        consumed += m.range.length
    }
    guard consumed == t.count, total > 0 else { throw CLIError("can't read duration \"\(raw)\"; try 30m, 1h, 1h30m") }
    return total
}

func formatDuration(_ s: TimeInterval) -> String {
    let mins = Int((s / 60).rounded())
    if mins < 60 { return "\(mins)m" }
    return mins % 60 == 0 ? "\(mins / 60)h" : "\(mins / 60)h\(mins % 60)m"
}

/// "09:00-18:00"
func parseWindow(_ s: String) throws -> ((Int, Int), (Int, Int)) {
    let parts = s.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2, let a = parseTimeOfDay(parts[0]), let b = parseTimeOfDay(parts[1]) else {
        throw CLIError("bad time window \"\(s)\"; use HH:MM-HH:MM")
    }
    return (a, b)
}

/// "daily", "weekdays", "weekends", "mon-fri", "mon,wed,fri"
func parseDays(_ s: String) throws -> Set<Int> {
    switch s.lowercased() {
    case "daily", "everyday", "every day", "all": return Set(1...7)
    case "weekdays": return Set(2...6)
    case "weekends", "weekend": return [1, 7]
    default: break
    }
    var out = Set<Int>()
    for part in s.lowercased().split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
        let ends = part.split(separator: "-").map(String.init)
        guard let a = weekdayNumbers[ends[0]] else { throw CLIError("bad day \"\(part)\"") }
        if ends.count == 2 {
            guard let b = weekdayNumbers[ends[1]] else { throw CLIError("bad day \"\(part)\"") }
            var d = a
            while true { out.insert(d); if d == b { break }; d = d % 7 + 1 }
        } else {
            out.insert(a)
        }
    }
    return out
}
