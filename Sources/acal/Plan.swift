import EventKit
import Foundation

typealias Interval = (start: Date, end: Date)

/// Sort and merge overlapping intervals.
func merge(_ xs: [Interval]) -> [Interval] {
    var out: [Interval] = []
    for x in xs.sorted(by: { $0.start < $1.start }) {
        if let last = out.last, x.start <= last.end {
            out[out.count - 1].end = max(last.end, x.end)
        } else {
            out.append(x)
        }
    }
    return out
}

/// Free gaps inside `window` not covered by `busy` (which must be merged).
func gaps(in window: Interval, busy: [Interval]) -> [Interval] {
    var out: [Interval] = []
    var cursor = window.start
    for b in busy where b.end > window.start && b.start < window.end {
        if b.start > cursor { out.append((cursor, min(b.start, window.end))) }
        cursor = max(cursor, b.end)
        if cursor >= window.end { break }
    }
    if cursor < window.end { out.append((cursor, window.end)) }
    return out
}

func roundUp(_ d: Date, minutes: Int = 5) -> Date {
    let step = Double(minutes * 60)
    return Date(timeIntervalSince1970: (d.timeIntervalSince1970 / step).rounded(.up) * step)
}

// MARK: rhythm

struct Block {
    var name: String
    var slug: String
    var calendar: String?
    var days: Set<Int>
    var start: (Int, Int)?
    var window: ((Int, Int), (Int, Int))?
    var duration: TimeInterval
    var minDuration: TimeInterval
    var alarm: String?
    var notes: String?
    var location: String?
    var availability: String?
    /// Rotating variants (e.g. Push, Pull, Legs): each session is titled "name · variant", continuing
    /// from the last session in the calendar, so a skipped or moved day never breaks the sequence.
    var rotate: [String] = []
    var rotateStart: String?

    var daysLabel: String {
        days == Set(1...7) ? "daily" : days == Set(2...6) ? "weekdays" : days == Set(2...7) ? "mon-sat" : days == [1, 7] ? "weekends"
            : [2, 3, 4, 5, 6, 7, 1].filter(days.contains).map { weekdayShort[$0] }.joined(separator: ",")
    }
}

struct Rhythm {
    var buffer: TimeInterval
    var blocks: [Block]

    static func slugify(_ s: String) -> String {
        let lowered = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(lowered).split(separator: "-").joined(separator: "-")
    }

    static func load(_ path: URL) throws -> Rhythm {
        guard let data = try? Data(contentsOf: path) else {
            throw CLIError("no rhythm at \(path.path); create one with `acal rhythm init`")
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["blocks"] as? [[String: Any]] else {
            throw CLIError("\(path.path): expected {\"blocks\": [...]}")
        }
        let buffer = try (root["buffer"] as? String).map(parseDuration) ?? 0
        var seen = Set<String>()
        let blocks = try raw.enumerated().map { i, b -> Block in
            func s(_ k: String) -> String? { (b[k] as? String) ?? (b[k] as? NSNumber)?.stringValue }
            guard let name = s("name"), !name.isEmpty else { throw CLIError("block \(i + 1): missing name") }
            let ctx = "block \"\(name)\""
            guard let dur = s("duration") else { throw CLIError("\(ctx): missing duration") }
            let start = try s("start").map { v -> (Int, Int) in
                guard let t = parseTimeOfDay(v) else { throw CLIError("\(ctx): bad start \(v)") }
                return t
            }
            let window = try s("window").map(parseWindow)
            guard start != nil || window != nil else { throw CLIError("\(ctx): needs start or window") }
            let slug = s("id") ?? slugify(name)
            guard seen.insert(slug).inserted else { throw CLIError("\(ctx): duplicate id \(slug); add a unique \"id\"") }
            let duration = try parseDuration(dur)
            let rotate = (b["rotate"] as? [Any])?.map { "\($0)" } ?? []
            let rotateStart = s("rotateStart")
            if let rs = rotateStart, !rotate.contains(where: { $0.lowercased() == rs.lowercased() }) {
                throw CLIError("\(ctx): rotateStart \(rs) isn't in rotate")
            }
            var block = Block(
                name: name, slug: slug, calendar: s("calendar"), days: try parseDays(s("days") ?? "daily"),
                start: start, window: window, duration: duration,
                minDuration: try s("min").map(parseDuration) ?? duration,
                alarm: s("alarm"), notes: s("notes"), location: s("location"), availability: s("availability"))
            block.rotate = rotate
            block.rotateStart = rotateStart
            return block
        }
        return Rhythm(buffer: buffer, blocks: blocks)
    }
}

struct Placement {
    var day: Date
    var block: Block
    var status: String // planned | shrunk | exists | conflict | no-room | past
    var start: Date?
    var end: Date?
    var reason: String?
    var calendar: EKCalendar?
    var existing: EKEvent?
    var title: String?
}

/// Index of the rotation variant an event's title names ("Gym · Legs" -> Legs).
func rotationIndex(_ b: Block, _ title: String?) -> Int? {
    guard let t = title?.lowercased() else { return nil }
    return b.rotate.firstIndex { t.hasSuffix(" · \($0.lowercased())") || t == $0.lowercased() }
}

extension Cal {
    func busy(_ events: [EKEvent], buffer: TimeInterval = 0) -> [Interval] {
        merge(events.filter(blocksTime).map { ($0.startDate.addingTimeInterval(-buffer), $0.endDate.addingTimeInterval(buffer)) })
    }

    /// Fit each block of the rhythm into each day, in file order, around existing events.
    func plan(_ r: Rhythm, from: Date, days: Int, only: Set<String>, replace: Bool, extraScope: [EKCalendar]) throws -> (placements: [Placement], toRemove: [EKEvent]) {
        let now = Date()
        let blocks = r.blocks.filter { only.isEmpty || only.contains($0.slug) || only.contains($0.name.lowercased()) }
        guard !blocks.isEmpty else { throw CLIError("no rhythm blocks match --only") }
        let targetCals = try Dictionary(uniqueKeysWithValues: blocks.map { b in
            (b.slug, try b.calendar.map { try resolveCalendar($0, writable: true) } ?? defaultCalendar())
        })
        var scope = extraScope
        for c in targetCals.values where !scope.contains(where: { $0.calendarIdentifier == c.calendarIdentifier }) { scope.append(c) }
        let slugs = Set(blocks.map(\.slug))
        // A full re-plan also clears blocks from earlier rhythm versions (ids no longer in the file).
        let sweepOrphans = replace && only.isEmpty
        let allSlugs = Set(r.blocks.map(\.slug))

        // Where each rotation stands: the last session before `from` (3 weeks back), else rotateStart.
        var lastRotation: [String: Int] = [:]
        for b in blocks where !b.rotate.isEmpty {
            let past = events(from: addDays(startOfDay(from), -21), to: startOfDay(from), in: [targetCals[b.slug]!])
                .filter { blockName($0) == b.slug }
            if let i = past.last.flatMap({ rotationIndex(b, $0.title) }) {
                lastRotation[b.slug] = i
            } else {
                let start = b.rotateStart.flatMap { rs in b.rotate.firstIndex { $0.lowercased() == rs.lowercased() } } ?? 0
                lastRotation[b.slug] = (start - 1 + b.rotate.count) % b.rotate.count
            }
        }

        var placements: [Placement] = []
        var toRemove: [EKEvent] = []
        for i in 0..<days {
            let day = addDays(startOfDay(from), i)
            let dayEvents = events(from: day, to: addDays(day, 1), in: scope)
            var existing: [String: EKEvent] = [:]
            var others: [EKEvent] = []
            for e in dayEvents {
                if let b = blockName(e), slugs.contains(b) || (sweepOrphans && !allSlugs.contains(b)) {
                    // Blocks already underway stay; future ones are replaceable.
                    if replace && e.startDate > now { toRemove.append(e) }
                    else if slugs.contains(b) { existing[b] = e }
                    else { others.append(e) }
                } else {
                    others.append(e)
                }
            }
            var taken = busy(others, buffer: r.buffer)
            taken = merge(taken + existing.values.filter(blocksTime).map { ($0.startDate, $0.endDate) })
            let weekday = cal.component(.weekday, from: day)

            for b in blocks where b.days.contains(weekday) {
                var p = Placement(day: day, block: b, status: "planned", calendar: targetCals[b.slug])
                if let e = existing[b.slug] {
                    p.status = "exists"; p.start = e.startDate; p.end = e.endDate; p.existing = e; p.title = e.title
                    if let i = rotationIndex(b, e.title) { lastRotation[b.slug] = i }
                    placements.append(p)
                    continue
                }
                if !b.rotate.isEmpty {
                    p.title = "\(b.name) · \(b.rotate[(lastRotation[b.slug]! + 1) % b.rotate.count])"
                }
                let earliest = day == startOfDay(now) ? roundUp(now) : day
                if let w = b.window {
                    let win: Interval = (max(at(day, w.0), earliest), at(day, w.1))
                    guard win.start < win.end else { p.status = "past"; p.reason = "window already over"; placements.append(p); continue }
                    let free = gaps(in: win, busy: taken)
                    let preferred = b.start.map { at(day, $0) }
                    if let pref = preferred, pref >= win.start,
                       free.contains(where: { $0.start <= pref && $0.end >= pref.addingTimeInterval(b.duration) }) {
                        p.start = pref
                        p.end = pref.addingTimeInterval(b.duration)
                    } else if let g = free.first(where: { roundUp($0.start).addingTimeInterval(b.duration) <= $0.end }) {
                        p.start = roundUp(g.start)
                        p.end = p.start!.addingTimeInterval(b.duration)
                    } else if let g = free.max(by: { $0.end.timeIntervalSince($0.start) < $1.end.timeIntervalSince($1.start) }),
                              g.end.timeIntervalSince(roundUp(g.start)) >= b.minDuration {
                        p.status = "shrunk"
                        p.start = roundUp(g.start)
                        p.end = g.end
                    } else {
                        p.status = "no-room"
                        p.reason = "no free \(formatDuration(b.minDuration)) between \(hm(win.start)) and \(hm(win.end))"
                    }
                } else if let s = b.start {
                    let st = at(day, s)
                    if st < earliest {
                        p.status = "past"; p.reason = "starts in the past"
                    } else {
                        let en = st.addingTimeInterval(b.duration)
                        let clash = others.filter { blocksTime($0) && $0.startDate < en.addingTimeInterval(r.buffer) && $0.endDate > st.addingTimeInterval(-r.buffer) }
                        if clash.isEmpty && !taken.contains(where: { $0.start < en && $0.end > st }) {
                            p.start = st; p.end = en
                        } else {
                            p.status = "conflict"
                            p.reason = clash.isEmpty ? "overlaps another block" : "overlaps " + clash.map { "\"\($0.title ?? "")\" \(hm($0.startDate))-\(hm($0.endDate))" }.joined(separator: ", ")
                        }
                    }
                }
                if let s = p.start, let e = p.end, p.status == "planned" || p.status == "shrunk" {
                    taken = merge(taken + [(s, e)])
                    if !b.rotate.isEmpty { lastRotation[b.slug] = (lastRotation[b.slug]! + 1) % b.rotate.count }
                }
                placements.append(p)
            }
        }
        return (placements, toRemove)
    }

    func applyPlacement(_ p: Placement) throws -> EKEvent {
        let b = p.block
        let ev = EKEvent(eventStore: store)
        ev.title = p.title ?? b.name
        ev.calendar = p.calendar!
        ev.startDate = p.start!
        ev.endDate = p.end!
        ev.url = blockURL(b.slug)
        if let n = b.notes { ev.notes = n }
        if let l = b.location { ev.location = l }
        ev.availability = try availability(b.availability ?? config["defaultAvailability"] ?? "busy")
        ev.alarms = try b.alarm.map { try parseAlarmOffsets($0).map { EKAlarm(relativeOffset: $0) } } ?? defaultAlarms(allDay: false)
        try store.save(ev, span: .thisEvent, commit: false)
        return ev
    }

    func placementDict(_ p: Placement) -> [String: Any] {
        var d: [String: Any] = ["date": ymd(p.day), "block": p.block.slug, "title": p.title ?? p.block.name, "status": p.status]
        if let s = p.start { d["start"] = iso(s) }
        if let e = p.end { d["end"] = iso(e) }
        if let c = p.calendar { d["calendar"] = c.title }
        if let r = p.reason { d["reason"] = r }
        if let e = p.existing { d["id"] = eventID(e) }
        return d
    }

    // MARK: stats

    /// Time spent per calendar and per rhythm block: the "is my week balanced" view.
    func stats(_ evs: [EKEvent], from: Date, to: Date) -> [String: Any] {
        var byCal: [String: (n: Int, secs: Double)] = [:]
        var byBlock: [String: (n: Int, secs: Double)] = [:]
        var meetings = (n: 0, secs: 0.0)
        var total = 0.0
        for e in evs where blocksTime(e) {
            let secs = min(e.endDate, to).timeIntervalSince(max(e.startDate, from))
            guard secs > 0 else { continue }
            total += secs
            byCal[e.calendar.title, default: (0, 0)].n += 1
            byCal[e.calendar.title, default: (0, 0)].secs += secs
            if let b = blockName(e) {
                byBlock[b, default: (0, 0)].n += 1
                byBlock[b, default: (0, 0)].secs += secs
            }
            if (e.attendees?.count ?? 0) > 1 { meetings.n += 1; meetings.secs += secs }
        }
        func rows(_ m: [String: (n: Int, secs: Double)]) -> [[String: Any]] {
            m.sorted { $0.value.secs > $1.value.secs }.map { ["name": $0.key, "events": $0.value.n, "hours": (($0.value.secs / 3600) * 10).rounded() / 10] }
        }
        return [
            "from": iso(from), "to": iso(to),
            "scheduledHours": ((total / 3600) * 10).rounded() / 10,
            "meetings": ["events": meetings.n, "hours": ((meetings.secs / 3600) * 10).rounded() / 10],
            "byCalendar": rows(byCal), "byBlock": rows(byBlock),
        ]
    }
}

let starterRhythm = """
{
  "buffer": "10m",
  "blocks": [
    { "name": "Morning routine", "calendar": "Personal", "days": "daily", "start": "07:00", "duration": "45m", "alarm": "none" },
    { "name": "Gym", "calendar": "Health", "days": "mon,tue,thu,fri", "window": "07:45-10:00", "start": "08:00", "duration": "1h15m", "min": "45m", "alarm": "15m" },
    { "name": "Deep work", "calendar": "Work", "days": "weekdays", "window": "09:30-13:00", "duration": "2h30m", "min": "1h30m" },
    { "name": "Lunch", "calendar": "Personal", "days": "daily", "window": "12:30-14:30", "start": "13:00", "duration": "45m", "min": "30m" },
    { "name": "Focus block", "calendar": "Work", "days": "weekdays", "window": "14:00-18:00", "duration": "2h", "min": "1h" },
    { "name": "Walk", "calendar": "Health", "days": "daily", "window": "17:30-20:00", "duration": "30m", "alarm": "none" },
    { "name": "Shutdown & plan tomorrow", "calendar": "Work", "days": "weekdays", "window": "18:00-19:30", "duration": "15m", "alarm": "none" },
    { "name": "Wind down", "calendar": "Personal", "days": "daily", "start": "22:30", "duration": "30m", "alarm": "5m", "notes": "Screens off. Read." }
  ]
}
"""
