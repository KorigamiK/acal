import EventKit
import Foundation

let version = "0.1.0"

let usage = """
acal — fast Apple Calendar CLI for people and agents (EventKit, no AppleScript)

Usage: acal <command> [args] [--json]

Read
  view                     What Calendar.app shows: checked calendars, default calendar, time zone
  calendars                All calendars with ids, account, visible/writable
      create NAME [--account A] [--color #hex] | delete NAME [--yes]   (Google: create on the web)
  events [words]           Agenda (default: today + 6 days, calendars checked in Calendar.app)
      --from, --to DATE  --days N  -c, --calendar NAME (repeatable)  --all  -n, --limit N
  today | tomorrow | week  Shortcuts for events
  search <words>           Title/location/notes search (default: 90 days back, 1 year ahead)
  show <id...>             Full details: notes, url, attendees, alarms, repeat rule
  free                     Open slots   --from --to --days --min 30m --hours 09:00-18:00 --weekdays
                           (events marked "free", like Gmail's flights, still count as taken unless --ignore-free)
  stats                    Hours per calendar and rhythm block (default: last 7 days)

Write
  add <title>              -s, --start DATE  (-e, --end DATE | -d, --duration 1h)  -c, --calendar NAME
                           --all-day  -l, --location  --notes  --url  --alarm 10m,1h | --no-alarm
                           --availability busy|free|tentative  --repeat daily|weekdays|weekly|monthly|yearly
                           [--every N] [--on mon,wed] [--until DATE | --count N]  --dry-run
  edit <id>                Same fields; --append-notes TEXT, --timed, --repeat none, --span this|future
  delete <id...>           Shows what would go; deletes only with --yes   --span this|future
  batch                    JSON array of {"op":"add"|"edit"|"delete", ...fields} from stdin or --file,
                           saved in one commit   --dry-run  --yes (allow deletes)

Rhythm (daily schedule template)
  rhythm [init|path]       Show the template (~/.config/acal/rhythm.json), or write a starter one
  plan                     Fit rhythm blocks around existing events (dry run)
      --date DATE (today)  --days N  --only gym,lunch  --apply  --replace  --ignore-free
      --clear              remove acal's future blocks in the range instead (with --apply)

Setup
  config [set KEY VALUE | unset KEY]   Defaults for new events (calendar, duration, alarms, ...)
  auth                     Ask for / check Calendar access

Dates: 2026-12-15, 2026-12-15 14:00, today, tomorrow 3pm, fri 10:00, next mon, dec 24, +2h, -7d
Ids: as printed by events/search; repeating events carry @<timestamp> per occurrence.
Add --json to any command for machine-readable output.
"""

// MARK: output

var jsonMode = false

func emit(_ obj: Any, text: () -> Void) {
    if jsonMode {
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(data: data, encoding: .utf8)!)
    } else {
        text()
    }
}

func timeRange(_ e: EKEvent) -> String {
    if e.isAllDay {
        let days = cal.dateComponents([.day], from: startOfDay(e.startDate), to: startOfDay(e.endDate)).day ?? 0
        return days > 0 ? "all-day → \(fmt("EEE d").string(from: e.endDate))" : "all-day"
    }
    let sameDay = cal.isDate(e.startDate, inSameDayAs: e.endDate)
    return "\(hm(e.startDate))–\(hm(e.endDate))" + (sameDay ? "" : " (\(fmt("EEE d").string(from: e.endDate)))")
}

func printEventLine(_ c: Cal, _ e: EKEvent) {
    var line = "  \(timeRange(e).padding(toLength: 11, withPad: " ", startingAt: 0))  \(e.title ?? "(no title)")  [\(e.calendar.title)]"
    if let l = e.location, !l.isEmpty { line += "  @ \(l.split(separator: "\n").first ?? "")" }
    if e.hasRecurrenceRules { line += "  ↻" }
    if let b = blockName(e) { line += "  ◆\(b)" }
    if isDeclined(e) { line += "  (declined)" }
    print(line)
    print("               \(eventID(e))")
}

func printAgenda(_ c: Cal, _ evs: [EKEvent], from: Date) {
    if evs.isEmpty { print("No events."); return }
    var lastDay: Date?
    for e in evs {
        let day = max(startOfDay(e.startDate), startOfDay(from))
        if day != lastDay {
            if lastDay != nil { print("") }
            print(dayHeader(day))
            lastDay = day
        }
        printEventLine(c, e)
    }
}

func printDetails(_ d: [String: Any]) {
    let order = ["title", "id", "start", "end", "allDay", "calendar", "account", "location", "repeat", "availability",
                 "status", "myStatus", "alarms", "url", "block", "organizer", "attendees", "notes", "writable", "created", "modified"]
    for k in order {
        guard let v = d[k] else { continue }
        switch v {
        case let arr as [[String: Any]]:
            print("\(k):")
            for p in arr { print("  - \([p["name"], p["email"]].compactMap { $0 as? String }.joined(separator: " <") + (p["email"] != nil && p["name"] != nil ? ">" : "")) (\(p["status"] ?? ""))") }
        case let o as [String: Any]:
            print("\(k): \([o["name"], o["email"]].compactMap { $0 as? String }.joined(separator: " "))")
        case let arr as [String]:
            print("\(k): \(arr.joined(separator: ", "))")
        case let s as String where k == "notes":
            print("notes:\n" + s.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n"))
        default:
            print("\(k): \(v)")
        }
    }
}

// MARK: range helpers

func range(_ a: Args, defaultFrom: Date, defaultDays: Int) throws -> (Date, Date) {
    let from = try a.str("from").map { try parseWhen($0).date } ?? defaultFrom
    var to: Date
    if let t = a.str("to") { to = rangeEnd(try parseWhen(t)) }
    else if let d = a.str("days") {
        guard let n = Int(d), n > 0 else { throw CLIError("--days must be a positive number") }
        to = addDays(startOfDay(from), n)
    } else { to = addDays(startOfDay(from), defaultDays) }
    guard to > from else { throw CLIError("--to must be after --from") }
    return (from, to)
}

func matches(_ e: EKEvent, _ words: [String]) -> Bool {
    let hay = [e.title, e.location, e.notes].compactMap { $0 }.joined(separator: "\n").lowercased()
    return words.allSatisfy { hay.contains($0.lowercased()) }
}

// MARK: commands

func cmdEvents(_ c: Cal, _ a: Args, defaultFrom: Date, defaultDays: Int) throws {
    try a.allow(["from", "to", "days", "calendar", "all", "limit"])
    let (from, to) = try range(a, defaultFrom: defaultFrom, defaultDays: defaultDays)
    let scope = try c.scope(a)
    var evs = c.events(from: from, to: to, in: scope).filter { a.positional.isEmpty || matches($0, a.positional) }
    if let n = a.str("limit").flatMap(Int.init) { evs = Array(evs.prefix(n)) }
    emit(["from": iso(from), "to": iso(to), "calendars": scope.map(\.title), "count": evs.count, "events": evs.map { c.eventDict($0) }]) {
        printAgenda(c, evs, from: from)
    }
}

func cmdView(_ c: Cal) throws {
    let visible = c.allCalendars.filter(c.isVisible)
    let hidden = c.allCalendars.filter { !c.isVisible($0) }
    let def = try? c.defaultCalendar()
    let tz = CFPreferencesCopyAppValue("lastViewsTimeZone" as CFString, "com.apple.iCal" as CFString) as? String
    let obj: [String: Any] = [
        "visible": visible.map(c.calendarDict), "hidden": hidden.map(c.calendarDict),
        "defaultCalendar": def.map(c.calendarDict) ?? NSNull(),
        "timeZone": tz ?? TimeZone.current.identifier, "scope": c.config["scope"] ?? "view",
    ]
    emit(obj) {
        print("Checked in Calendar.app (\(visible.count)) — acal's default scope:")
        for x in visible { print("  ✓ \(c.label(x))\(x.allowsContentModifications ? "" : "  (read-only)")") }
        print("Unchecked (\(hidden.count)) — included with --all or -c NAME:")
        for x in hidden { print("    \(c.label(x))") }
        print("New events go to: \(def.map(c.label) ?? "-")\(c.config.user["defaultCalendar"] == nil ? " (Calendar.app default)" : " (acal config)")")
        print("Time zone: \(tz ?? TimeZone.current.identifier)")
    }
}

func cmdCalendars(_ c: Cal, _ a: Args) throws {
    if a.positional.first == "create" {
        try a.allow(["account", "color"])
        guard a.positional.count >= 2 else { throw CLIError("usage: acal calendars create NAME [--account iCloud] [--color #34C759]") }
        let name = a.positional.dropFirst().joined(separator: " ")
        let source: EKSource
        if let acct = a.str("account") {
            guard let s = c.store.sources.first(where: { $0.title.lowercased().contains(acct.lowercased()) }) else {
                throw CLIError("no account matches \"\(acct)\"; accounts: \(Set(c.store.sources.map(\.title)).sorted().joined(separator: ", "))")
            }
            source = s
        } else {
            source = try c.defaultCalendar().source
        }
        let new = EKCalendar(for: .event, eventStore: c.store)
        new.title = name
        new.source = source
        if let hex = a.str("color"), let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) {
            new.cgColor = CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        do {
            try c.store.saveCalendar(new, commit: true)
        } catch let e as NSError where e.domain == EKErrorDomain && e.code == EKError.Code.sourceDoesNotAllowCalendarAddDelete.rawValue {
            throw CLIError("\(source.title) doesn't let apps create calendars (Google accounts never do). Create \"\(name)\" at calendar.google.com → Other calendars → + → Create new calendar; it shows up here within a minute.")
        }
        emit(["created": c.calendarDict(new)]) { print("Created calendar \(c.label(new))  \(new.calendarIdentifier)") }
        return
    }
    if a.positional.first == "delete" {
        try a.allow(["yes"])
        guard a.positional.count >= 2 else { throw CLIError("usage: acal calendars delete NAME [--yes]") }
        let target = try c.resolveCalendar(a.positional.dropFirst().joined(separator: " "), writable: true)
        let now = Date()
        let count = c.events(from: addDays(now, -365), to: addDays(now, 730), in: [target]).count
        guard a.has("yes") else {
            emit(["deleted": false, "calendar": c.calendarDict(target), "events": count, "hint": "re-run with --yes to delete"]) {
                print("Would delete calendar \(c.label(target)) and its \(count) event(s) (past year to 2 years ahead). Re-run with --yes.")
            }
            return
        }
        try c.store.removeCalendar(target, commit: true)
        emit(["deleted": true, "calendar": c.calendarDict(target), "events": count]) {
            print("Deleted calendar \(c.label(target)) (\(count) event(s)).")
        }
        return
    }
    try a.allow([])
    emit(c.allCalendars.map(c.calendarDict)) {
        var lastAcct = ""
        for x in c.allCalendars {
            if x.source.title != lastAcct { print(x.source.title); lastAcct = x.source.title }
            print("  \(c.isVisible(x) ? "✓" : " ") \(x.title)\(x.allowsContentModifications ? "" : "  (read-only)")  \(x.calendarIdentifier)")
        }
    }
}

func cmdShow(_ c: Cal, _ a: Args) throws {
    try a.allow([])
    guard !a.positional.isEmpty else { throw CLIError("show needs event ids") }
    let ds = try splitIDs(a.positional).map { c.eventDict(try c.findEvent($0), full: true) }
    emit(ds.count == 1 ? ds[0] : ds) {
        for (i, d) in ds.enumerated() { if i > 0 { print("") }; printDetails(d) }
    }
}

func cmdFree(_ c: Cal, _ a: Args) throws {
    try a.allow(["from", "to", "days", "min", "hours", "weekdays", "calendar", "all", "ignore-free"])
    let now = Date()
    let (from, to) = try range(a, defaultFrom: now, defaultDays: 7)
    let minLen = try parseDuration(a.str("min") ?? "30m")
    let hours = try parseWindow(a.str("hours") ?? c.config["workHours"] ?? "09:00-18:00")
    let busy = c.busy(c.events(from: from, to: to, in: try c.scope(a)))
    var slots: [Interval] = []
    var day = startOfDay(from)
    while day < to {
        let wd = cal.component(.weekday, from: day)
        if !(a.has("weekdays") && (wd == 1 || wd == 7)) {
            let win: Interval = (max(at(day, hours.0), roundUp(from)), min(at(day, hours.1), to))
            if win.start < win.end {
                slots += gaps(in: win, busy: busy).map { (roundUp($0.start), $0.end) }.filter { $0.end.timeIntervalSince($0.start) >= minLen }
            }
        }
        day = addDays(day, 1)
    }
    emit(["from": iso(from), "to": iso(to), "slots": slots.map { ["start": iso($0.start), "end": iso($0.end), "minutes": Int($0.end.timeIntervalSince($0.start) / 60)] }]) {
        if slots.isEmpty { print("No free slots of \(formatDuration(minLen)) or more."); return }
        var last: Date?
        for s in slots {
            let d = startOfDay(s.start)
            if d != last { print(dayHeader(d)); last = d }
            print("  \(hm(s.start))–\(hm(s.end))  \(formatDuration(s.end.timeIntervalSince(s.start)))")
        }
    }
}

func cmdWrite(_ c: Cal, _ a: Args, _ op: String) throws {
    let r: [String: Any]
    switch op {
    case "add": r = try c.add(a, commit: true)
    case "edit": r = try c.edit(a, commit: true)
    default: r = try c.delete(a, commit: true)
    }
    emit(r) {
        if let d = r["created"] as? [String: Any] { print("Created:"); printDetails(d) }
        else if let d = r["updated"] as? [String: Any] { print("Updated (\((r["changes"] as? [String])?.joined(separator: ", ") ?? "")):"); printDetails(d) }
        else if r["dryRun"] != nil {
            print("Dry run, nothing saved.")
            if let ch = r["changes"] as? [String] { print("Would change: \(ch.joined(separator: ", "))") }
            printDetails((r["after"] ?? r["event"]) as? [String: Any] ?? [:])
        } else if let list = (r["wouldDelete"] ?? r["events"]) as? [[String: Any]] {
            print(r["deleted"] as? Bool == true ? "Deleted:" : "Would delete (re-run with --yes):")
            for d in list { print("  \(d["start"] ?? "")  \(d["title"] ?? "")  [\(d["calendar"] ?? "")]  \(d["id"] ?? "")") }
        }
    }
}

func cmdBatch(_ c: Cal, _ a: Args) throws {
    try a.allow(["file", "dry-run", "yes"])
    let data: Data
    if let f = a.str("file"), f != "-" { data = try Data(contentsOf: URL(fileURLWithPath: f)) }
    else { data = FileHandle.standardInput.readDataToEndOfFile() }
    guard let ops = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        throw CLIError("batch expects a JSON array of objects")
    }
    var results: [[String: Any]] = []
    do {
        for (i, raw) in ops.enumerated() {
            var o = raw
            let op = (o.removeValue(forKey: "op") as? String ?? "").lowercased()
            var args = Args(json: o)
            if a.has("dry-run") { args.flags.insert("dry-run") }
            if a.has("yes") && op == "delete" { args.flags.insert("yes") }
            do {
                switch op {
                case "add": results.append(try c.add(args, commit: false))
                case "edit": results.append(try c.edit(args, commit: false))
                case "delete": results.append(try c.delete(args, commit: false))
                default: throw CLIError("op must be add, edit or delete")
                }
            } catch {
                throw CLIError("op \(i + 1) (\(op)): \(error)")
            }
        }
        if !a.has("dry-run") { try c.store.commit() }
    } catch {
        c.store.reset()
        throw CLIError("\(error) — nothing was saved")
    }
    emit(["ok": true, "dryRun": a.has("dry-run"), "results": results]) {
        print("\(a.has("dry-run") ? "Dry run: " : "")\(results.count) operation(s) \(a.has("dry-run") ? "checked" : "saved").")
        for r in results {
            let d = (r["created"] ?? r["updated"] ?? r["event"] ?? r["after"]) as? [String: Any]
            if let d { print("  \(d["start"] ?? "")  \(d["title"] ?? "")  [\(d["calendar"] ?? "")]  \(d["id"] ?? "")") }
            else if let l = (r["events"] ?? r["wouldDelete"]) as? [[String: Any]] {
                for x in l { print("  \(r["deleted"] as? Bool == true ? "deleted" : "would delete"): \(x["title"] ?? "")  \(x["id"] ?? "")") }
            }
        }
    }
}

func cmdRhythm(_ c: Cal?, _ a: Args) throws {
    try a.allow(["file", "force"])
    let path = a.str("file").map { URL(fileURLWithPath: $0) } ?? Paths.rhythm
    switch a.positional.first {
    case "path":
        print(path.path)
    case "init":
        if FileManager.default.fileExists(atPath: path.path) && !a.has("force") {
            throw CLIError("\(path.path) exists; edit it, or pass --force to overwrite")
        }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try starterRhythm.write(to: path, atomically: true, encoding: .utf8)
        print("Wrote \(path.path). Edit calendars/times, then: acal plan")
    case nil, "show", "check":
        let r = try Rhythm.load(path)
        var problems: [String] = []
        if let c {
            for b in r.blocks { if let n = b.calendar { do { _ = try c.resolveCalendar(n, writable: true) } catch { problems.append("\(b.name): \(error)") } } }
        }
        emit(["path": path.path, "buffer": formatDuration(r.buffer), "problems": problems, "blocks": r.blocks.map { b -> [String: Any] in
            var d: [String: Any] = ["id": b.slug, "name": b.name, "days": b.daysLabel, "duration": formatDuration(b.duration)]
            if let s = b.start { d["start"] = String(format: "%02d:%02d", s.0, s.1) }
            if let w = b.window { d["window"] = String(format: "%02d:%02d-%02d:%02d", w.0.0, w.0.1, w.1.0, w.1.1) }
            if b.minDuration != b.duration { d["min"] = formatDuration(b.minDuration) }
            if !b.rotate.isEmpty { d["rotate"] = b.rotate }
            if let x = b.calendar { d["calendar"] = x }
            return d
        }]) {
            print("Rhythm: \(path.path)  (buffer \(formatDuration(r.buffer)) around existing events)")
            for b in r.blocks {
                let when = b.window.map { String(format: "%02d:%02d-%02d:%02d", $0.0.0, $0.0.1, $0.1.0, $0.1.1) }
                    ?? b.start.map { String(format: "at %02d:%02d", $0.0, $0.1) } ?? ""
                let shown = b.rotate.isEmpty ? b.name : "\(b.name) (\(b.rotate.joined(separator: "→")))"
                print("  \(shown.padding(toLength: 26, withPad: " ", startingAt: 0)) \(formatDuration(b.duration).padding(toLength: 6, withPad: " ", startingAt: 0)) \(when.padding(toLength: 12, withPad: " ", startingAt: 0)) \(b.daysLabel.padding(toLength: 16, withPad: " ", startingAt: 0)) \(b.calendar ?? "(default)")")
            }
            for p in problems { print("  ! \(p)") }
        }
    default:
        throw CLIError("usage: acal rhythm [show|init|path] [--file PATH]")
    }
}

func cmdPlan(_ c: Cal, _ a: Args) throws {
    try a.allow(["date", "from", "days", "only", "apply", "replace", "clear", "file", "calendar", "all", "ignore-free"])
    let r = try Rhythm.load(a.str("file").map { URL(fileURLWithPath: $0) } ?? Paths.rhythm)
    let from = try (a.str("date") ?? a.str("from")).map { try parseWhen($0).date } ?? Date()
    let days = Int(a.str("days") ?? "1") ?? 1
    guard (1...62).contains(days) else { throw CLIError("--days must be 1-62") }
    let (allPlacements, toRemove) = try c.plan(r, from: from, days: days, only: Set(a.list("only").map { $0.lowercased() }),
                                            replace: a.has("replace") || a.has("clear"), extraScope: try c.scope(a))
    // --clear removes acal's future blocks in the range and places nothing.
    // Placed in priority (file) order; shown in time order.
    let placements = (a.has("clear") ? allPlacements.filter { $0.status == "exists" } : allPlacements).sorted {
        $0.day != $1.day ? $0.day < $1.day : ($0.start ?? .distantFuture) < ($1.start ?? .distantFuture)
    }
    var created: [EKEvent] = []
    if a.has("apply") {
        do {
            for e in toRemove { try c.store.remove(e, span: .thisEvent, commit: false) }
            for p in placements where p.status == "planned" || p.status == "shrunk" { created.append(try c.applyPlacement(p)) }
            try c.store.commit()
        } catch {
            c.store.reset()
            throw CLIError("\(error) — nothing was saved")
        }
    }
    let ids = Dictionary(created.map { (blockName($0)! + ymd($0.startDate), eventID($0)) }, uniquingKeysWith: { a, _ in a })
    let rows = placements.map { p -> [String: Any] in
        var d = c.placementDict(p)
        if let id = ids[p.block.slug + ymd(p.day)] { d["id"] = id }
        return d
    }
    emit(["applied": a.has("apply"), "removed": toRemove.map { c.eventDict($0) }, "placements": rows]) {
        var last: Date?
        for p in placements {
            if p.day != last { if last != nil { print("") }; print(dayHeader(p.day)); last = p.day }
            let mark = ["planned": "+", "shrunk": "~", "exists": "=", "conflict": "!", "no-room": "!", "past": "·"][p.status] ?? "?"
            let time = p.start.map { "\(hm($0))–\(hm(p.end!))" } ?? "     –     "
            print("  \(mark) \(time)  \(p.title ?? p.block.name)  [\(p.calendar?.title ?? "")]\(p.status == "shrunk" ? "  (shortened)" : "")\(p.reason.map { "  — \($0)" } ?? "")")
        }
        if !toRemove.isEmpty { print("\n\(a.has("apply") ? "Replaced" : "Would replace") \(toRemove.count) earlier acal block(s).") }
        let n = placements.filter { $0.status == "planned" || $0.status == "shrunk" }.count
        print(a.has("apply") ? "\nCreated \(created.count) block(s)." : "\nDry run: \(n) block(s) to add. Re-run with --apply to save.")
        print("+ new  ~ shortened to fit  = already planned  ! can't fit  · past")
    }
}

func cmdStats(_ c: Cal, _ a: Args) throws {
    try a.allow(["from", "to", "days", "calendar", "all"])
    let today = startOfDay(Date())
    let (from, to) = try range(a, defaultFrom: addDays(today, -6), defaultDays: 7)
    let s = c.stats(c.events(from: from, to: to, in: try c.scope(a)), from: from, to: to)
    emit(s) {
        print("\(ymd(from)) → \(ymd(addDays(to, -1)))  scheduled \(s["scheduledHours"]!)h")
        if let m = s["meetings"] as? [String: Any] { print("Meetings (with others): \(m["events"]!) · \(m["hours"]!)h") }
        print("By calendar:")
        for r in s["byCalendar"] as! [[String: Any]] { print("  \("\(r["name"]!)".padding(toLength: 24, withPad: " ", startingAt: 0)) \(r["hours"]!)h  (\(r["events"]!))") }
        let blocks = s["byBlock"] as! [[String: Any]]
        if !blocks.isEmpty {
            print("Rhythm blocks:")
            for r in blocks { print("  \("\(r["name"]!)".padding(toLength: 24, withPad: " ", startingAt: 0)) \(r["hours"]!)h  ×\(r["events"]!)") }
        }
    }
}

func cmdConfig(_ a: Args) throws {
    try a.allow([])
    var cfg = Config.load()
    switch a.positional.first {
    case "set":
        guard a.positional.count >= 3 else { throw CLIError("usage: acal config set KEY VALUE") }
        let key = a.positional[1], value = a.positional[2...].joined(separator: " ")
        try cfg.validate(key, value)
        if key == "defaultCalendar" {
            let c = Cal(config: cfg)
            try c.ensureAccess()
            _ = try c.resolveCalendar(value, writable: true)
        }
        cfg.user[key] = value
        try cfg.save()
        print("\(key) = \(value)")
    case "unset":
        guard a.positional.count == 2 else { throw CLIError("usage: acal config unset KEY") }
        cfg.user.removeValue(forKey: a.positional[1])
        try cfg.save()
        print("\(a.positional[1]) reset to default")
    case "get":
        guard a.positional.count == 2 else { throw CLIError("usage: acal config get KEY") }
        print(cfg[a.positional[1]] ?? "")
    case nil:
        var obj: [String: Any] = ["path": Paths.config.path]
        for k in Config.keys { obj[k.key] = cfg[k.key] ?? NSNull() }
        emit(obj) {
            print("Config: \(Paths.config.path)")
            for k in Config.keys {
                let v = cfg[k.key] ?? "(Calendar.app default)"
                print("  \(k.key.padding(toLength: 20, withPad: " ", startingAt: 0)) \(v)\(cfg.user[k.key] == nil ? "" : "  *")")
                print("  \(String(repeating: " ", count: 20)) \(k.help)")
            }
        }
    default:
        throw CLIError("usage: acal config [get KEY | set KEY VALUE | unset KEY]")
    }
}

// MARK: main

func run() throws {
    var argv = Array(CommandLine.arguments.dropFirst())
    guard let cmd = argv.first else { print(usage); return }
    argv.removeFirst()
    if ["-h", "--help", "help"].contains(cmd) { print(usage); return }
    if ["-v", "--version", "version"].contains(cmd) { print(version); return }
    let a = try Args(argv)
    jsonMode = a.has("json")
    ignoreFreeEvents = a.has("ignore-free")
    if a.has("help") { print(usage); return }

    let config = Config.load()
    if cmd == "config" { try cmdConfig(a); return }
    if cmd == "rhythm" && ["init", "path"].contains(a.positional.first ?? "") { try cmdRhythm(nil, a); return }

    let c = Cal(config: config)
    try c.ensureAccess()
    let today = startOfDay(Date())
    switch cmd {
    case "auth", "doctor":
        emit(["access": Cal.statusName(), "calendars": c.allCalendars.count, "config": Paths.config.path, "rhythm": Paths.rhythm.path]) {
            print("Calendar access: \(Cal.statusName())  ·  \(c.allCalendars.count) calendars")
            print("Config: \(Paths.config.path)\nRhythm: \(Paths.rhythm.path)")
        }
    case "view": try cmdView(c)
    case "calendars", "cals": try cmdCalendars(c, a)
    case "events", "agenda", "ls": try cmdEvents(c, a, defaultFrom: today, defaultDays: 7)
    case "today": try cmdEvents(c, a, defaultFrom: today, defaultDays: 1)
    case "tomorrow": try cmdEvents(c, a, defaultFrom: addDays(today, 1), defaultDays: 1)
    case "week": try cmdEvents(c, a, defaultFrom: today, defaultDays: 7)
    case "search":
        guard !a.positional.isEmpty else { throw CLIError("search needs words") }
        try cmdEvents(c, a, defaultFrom: addDays(today, -90), defaultDays: 456)
    case "show", "get": try cmdShow(c, a)
    case "free": try cmdFree(c, a)
    case "add", "new", "create": try cmdWrite(c, a, "add")
    case "edit", "update", "move": try cmdWrite(c, a, "edit")
    case "delete", "rm", "remove": try cmdWrite(c, a, "delete")
    case "batch": try cmdBatch(c, a)
    case "rhythm": try cmdRhythm(c, a)
    case "plan": try cmdPlan(c, a)
    case "stats": try cmdStats(c, a)
    default: throw CLIError("unknown command \(cmd); see acal --help")
    }
}

do {
    try run()
} catch {
    if jsonMode {
        let data = try! JSONSerialization.data(withJSONObject: ["error": "\(error)"], options: [.prettyPrinted])
        FileHandle.standardError.write(data + Data("\n".utf8))
    } else {
        FileHandle.standardError.write(Data("acal: \(error)\n".utf8))
    }
    exit(1)
}
