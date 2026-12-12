import EventKit
import Foundation

let eventFieldOptions = [
    "title", "start", "end", "duration", "calendar", "location", "notes", "url", "all-day",
    "alarm", "no-alarm", "repeat", "every", "until", "count", "on", "availability", "dry-run",
]

extension Cal {
    /// Next whole hour from now: the start used when none is given.
    func defaultStart() -> Date {
        let now = Date()
        let h = cal.dateInterval(of: .hour, for: now)!.start
        return h.addingTimeInterval(3600)
    }

    func alarms(_ a: Args, allDay: Bool) throws -> [EKAlarm]? {
        if a.has("no-alarm") { return [] }
        let given = a.all("alarm")
        if !given.isEmpty { return try parseAlarmOffsets(given.joined(separator: ",")).map { EKAlarm(relativeOffset: $0) } }
        return nil
    }

    func defaultAlarms(allDay: Bool) throws -> [EKAlarm] {
        try parseAlarmOffsets(config[allDay ? "defaultAllDayAlarms" : "defaultAlarms"] ?? "none")
            .map { EKAlarm(relativeOffset: $0) }
    }

    /// --repeat daily|weekdays|weekly|monthly|yearly|none [--every N] [--on mon,wed] [--until DATE | --count N]
    /// Returns nil when --repeat isn't given, [] for none.
    func recurrence(_ a: Args) throws -> [EKRecurrenceRule]? {
        guard let rep = a.str("repeat")?.lowercased() else {
            if a.str("every") != nil || a.str("until") != nil || a.str("count") != nil || a.str("on") != nil {
                throw CLIError("--every/--on/--until/--count need --repeat")
            }
            return nil
        }
        if rep == "none" || rep == "never" { return [] }
        var freq: EKRecurrenceFrequency
        var days: [EKRecurrenceDayOfWeek]?
        switch rep {
        case "daily": freq = .daily
        case "weekdays": freq = .weekly; days = (2...6).map { EKRecurrenceDayOfWeek(EKWeekday(rawValue: $0)!) }
        case "weekly": freq = .weekly
        case "monthly": freq = .monthly
        case "yearly", "annually": freq = .yearly
        default: throw CLIError("--repeat must be daily, weekdays, weekly, monthly, yearly or none")
        }
        if let on = a.str("on") {
            guard freq == .weekly else { throw CLIError("--on only works with --repeat weekly") }
            days = try parseDays(on).sorted().map { EKRecurrenceDayOfWeek(EKWeekday(rawValue: $0)!) }
        }
        let every = Int(a.str("every") ?? "1") ?? 0
        guard every >= 1 else { throw CLIError("--every must be a positive number") }
        var end: EKRecurrenceEnd?
        if let u = a.str("until") { end = EKRecurrenceEnd(end: rangeEnd(try parseWhen(u)).addingTimeInterval(-1)) }
        if let c = a.str("count") {
            guard let n = Int(c), n > 0 else { throw CLIError("--count must be a positive number") }
            end = EKRecurrenceEnd(occurrenceCount: n)
        }
        return [EKRecurrenceRule(recurrenceWith: freq, interval: every, daysOfTheWeek: days, daysOfTheMonth: nil,
                                 monthsOfTheYear: nil, weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil, end: end)]
    }

    func availability(_ s: String) throws -> EKEventAvailability {
        switch s.lowercased() {
        case "busy": return .busy
        case "free": return .free
        case "tentative": return .tentative
        case "unavailable", "ooo", "away": return .unavailable
        default: throw CLIError("--availability must be busy, free, tentative or unavailable")
        }
    }

    func span(_ a: Args) throws -> EKSpan {
        switch (a.str("span") ?? "this").lowercased() {
        case "this", "one", "occurrence": return .thisEvent
        case "future", "all-future", "following": return .futureEvents
        default: throw CLIError("--span must be this or future")
        }
    }

    func requireWritable(_ e: EKEvent) throws {
        guard e.calendar.allowsContentModifications else {
            throw CLIError("\"\(e.title ?? "")\" is in read-only calendar \(label(e.calendar))")
        }
    }

    // MARK: add

    func add(_ a: Args, commit: Bool) throws -> [String: Any] {
        try a.allow(eventFieldOptions)
        let title = a.str("title") ?? a.positional.joined(separator: " ")
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { throw CLIError("add needs a title") }

        let ev = EKEvent(eventStore: store)
        ev.title = title
        ev.calendar = try a.str("calendar").map { try resolveCalendar($0, writable: true) } ?? defaultCalendar()

        let startW = try a.str("start").map { try parseWhen($0) }
        // A start with no time ("tomorrow", "dec 24") makes an all-day event.
        let allDay = a.has("all-day") || (startW.map { !$0.hasTime } ?? false)
        let start = startW?.date ?? (allDay ? startOfDay(Date()) : defaultStart())

        if allDay {
            ev.isAllDay = true
            ev.startDate = startOfDay(start)
            if let e = a.str("end") {
                ev.endDate = startOfDay(try parseWhen(e).date)
            } else if let d = a.str("duration") {
                let days = max(1, Int((try parseDuration(d) / 86400).rounded()))
                ev.endDate = addDays(ev.startDate, days - 1)
            } else {
                ev.endDate = ev.startDate
            }
            guard ev.endDate >= ev.startDate else { throw CLIError("end is before start") }
        } else {
            ev.startDate = start
            if let e = a.str("end") {
                let w = try parseWhen(e)
                // "--end 15:30" style: a time-only end lands on the start's day.
                ev.endDate = w.hasTime && parseTimeOfDay(e) != nil ? at(startOfDay(start), cal.dateComponents([.hour, .minute], from: w.date).hourMinute) : w.date
            } else {
                ev.endDate = start.addingTimeInterval(try parseDuration(a.str("duration") ?? config["defaultDuration"] ?? "30m"))
            }
            guard ev.endDate > ev.startDate else { throw CLIError("end must be after start") }
        }

        if let l = a.str("location") { ev.location = l }
        if let n = a.str("notes") { ev.notes = n }
        if let u = a.str("url") { ev.url = URL(string: u) }
        ev.availability = try availability(a.str("availability") ?? config["defaultAvailability"] ?? "busy")
        ev.alarms = try alarms(a, allDay: allDay) ?? defaultAlarms(allDay: allDay)
        if let rules = try recurrence(a) {
            ev.recurrenceRules = rules
            // A weekly series "on mon,wed" starts on the first of those days, not on an off day.
            if let days = rules.first?.daysOfTheWeek?.map({ $0.dayOfTheWeek.rawValue }), !days.isEmpty {
                let len = ev.endDate.timeIntervalSince(ev.startDate)
                var s = ev.startDate!
                while !days.contains(cal.component(.weekday, from: s)) { s = addDays(s, 1) }
                ev.startDate = s
                ev.endDate = s.addingTimeInterval(len)
            }
        }

        if a.has("dry-run") {
            return ["dryRun": true, "event": eventDict(ev, full: true)]
        }
        try store.save(ev, span: .thisEvent, commit: commit)
        return ["created": eventDict(ev, full: true)]
    }

    // MARK: edit

    func edit(_ a: Args, commit: Bool) throws -> [String: Any] {
        try a.allow(eventFieldOptions + ["id", "span", "timed", "append-notes"])
        guard let id = a.str("id") ?? a.positional.first else { throw CLIError("edit needs an event id") }
        let ev = try findEvent(id)
        try requireWritable(ev)
        let before = eventDict(ev, full: true)
        let oldLength = ev.endDate.timeIntervalSince(ev.startDate)

        if let t = a.str("title") { ev.title = t }
        if let l = a.str("location") { ev.location = l.isEmpty ? nil : l }
        if let n = a.str("notes") { ev.notes = n.isEmpty ? nil : n }
        if let n = a.str("append-notes") { ev.notes = [ev.notes, n].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n") }
        if let u = a.str("url") { ev.url = u.isEmpty ? nil : URL(string: u) }
        if let c = a.str("calendar") { ev.calendar = try resolveCalendar(c, writable: true) }
        if let av = a.str("availability") { ev.availability = try availability(av) }

        if a.has("all-day") && a.has("timed") { throw CLIError("--all-day and --timed conflict") }
        if a.has("all-day") { ev.isAllDay = true; ev.startDate = startOfDay(ev.startDate); ev.endDate = startOfDay(ev.startDate) }
        if a.has("timed") && ev.isAllDay {
            guard a.str("start") != nil else { throw CLIError("--timed needs --start with a time") }
            ev.isAllDay = false
        }

        if let s = a.str("start") {
            let w = try parseWhen(s)
            let newStart: Date
            if ev.isAllDay {
                newStart = startOfDay(w.date)
            } else if !w.hasTime {
                // Moving to another day keeps the time of day.
                newStart = at(w.date, cal.dateComponents([.hour, .minute], from: ev.startDate).hourMinute)
            } else if parseTimeOfDay(s) != nil {
                // A bare time keeps the day.
                newStart = at(startOfDay(ev.startDate), cal.dateComponents([.hour, .minute], from: w.date).hourMinute)
            } else {
                newStart = w.date
            }
            let length = ev.isAllDay ? ev.endDate.timeIntervalSince(ev.startDate) : (a.has("timed") ? try parseDuration(config["defaultDuration"] ?? "30m") : oldLength)
            ev.startDate = newStart
            ev.endDate = ev.isAllDay ? startOfDay(newStart.addingTimeInterval(max(0, length))) : newStart.addingTimeInterval(length)
        }
        if let e = a.str("end") {
            let w = try parseWhen(e)
            if ev.isAllDay { ev.endDate = startOfDay(w.date) }
            else if parseTimeOfDay(e) != nil { ev.endDate = at(startOfDay(ev.startDate), cal.dateComponents([.hour, .minute], from: w.date).hourMinute) }
            else { ev.endDate = w.date }
        } else if let d = a.str("duration") {
            let secs = try parseDuration(d)
            ev.endDate = ev.isAllDay ? addDays(ev.startDate, max(1, Int((secs / 86400).rounded())) - 1) : ev.startDate.addingTimeInterval(secs)
        }
        guard ev.isAllDay ? ev.endDate >= ev.startDate : ev.endDate > ev.startDate else { throw CLIError("end must be after start") }

        if let al = try alarms(a, allDay: ev.isAllDay) {
            for old in ev.alarms ?? [] { ev.removeAlarm(old) }
            for x in al { ev.addAlarm(x) }
        }
        if let rules = try recurrence(a) { ev.recurrenceRules = rules }

        let after = eventDict(ev, full: true)
        let changed = Set(after.keys).union(before.keys).filter { k in
            k != "modified" && "\(before[k] ?? "")" != "\(after[k] ?? "")"
        }.sorted()
        if changed.isEmpty { throw CLIError("nothing to change; pass --title, --start, --end, --duration, --calendar, ...") }
        if a.has("dry-run") { return ["dryRun": true, "changes": changed, "before": before, "after": after] }
        try store.save(ev, span: ev.hasRecurrenceRules ? try span(a) : .thisEvent, commit: commit)
        return ["updated": eventDict(ev, full: true), "changes": changed]
    }

    // MARK: delete

    func delete(_ a: Args, commit: Bool) throws -> [String: Any] {
        try a.allow(["id", "span", "yes", "dry-run"])
        let ids = splitIDs(a.all("id") + a.positional)
        guard !ids.isEmpty else { throw CLIError("delete needs event ids") }
        let events = try ids.map { try findEvent($0) }
        for e in events { try requireWritable(e) }
        let list = events.map { eventDict($0) }
        guard a.has("yes"), !a.has("dry-run") else {
            return ["deleted": false, "wouldDelete": list, "hint": "re-run with --yes to delete"]
        }
        for e in events { try store.remove(e, span: e.hasRecurrenceRules ? try span(a) : .thisEvent, commit: commit) }
        return ["deleted": true, "events": list]
    }
}

/// Ids never contain whitespace, so "id1 id2" or a newline-separated list (piped from another
/// command, or an unsplit shell variable) is accepted as several ids.
func splitIDs(_ xs: [String]) -> [String] {
    xs.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
}

extension DateComponents {
    var hourMinute: (Int, Int) { (hour ?? 0, minute ?? 0) }
}
