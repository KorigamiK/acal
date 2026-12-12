import EventKit
import Foundation

/// Marker acal puts in the URL field of events it creates from the rhythm, so it can find,
/// skip or replace its own blocks without touching anything else.
let blockScheme = "acal"

final class Cal {
    private(set) var store = EKEventStore()
    let config: Config

    init(config: Config) { self.config = config }

    // MARK: access

    static func statusName() -> String {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return "full"
        case .writeOnly: return "write-only"
        case .notDetermined: return "not-determined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        @unknown default: return "unknown"
        }
    }

    func ensureAccess() throws {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            return
        case .notDetermined:
            final class Box: @unchecked Sendable { var ok = false }
            let box = Box()
            let sem = DispatchSemaphore(value: 0)
            store.requestFullAccessToEvents { ok, _ in box.ok = ok; sem.signal() }
            sem.wait()
            guard box.ok else { throw CLIError(Cal.deniedMessage) }
            store = EKEventStore()
        case .writeOnly:
            throw CLIError("acal only has add-only Calendar access. Switch it to Full Access in System Settings → Privacy & Security → Calendars.")
        default:
            throw CLIError(Cal.deniedMessage)
        }
    }

    static let deniedMessage = "Calendar access denied. In System Settings → Privacy & Security → Calendars, give your terminal app Full Access, then retry."

    // MARK: calendars

    /// Calendars unchecked in Calendar.app's sidebar (its main window). Read live through cfprefsd.
    lazy var hiddenIDs: Set<String> = {
        guard let v = CFPreferencesCopyAppValue("DisabledCalendars" as CFString, "com.apple.iCal" as CFString) as? [String: Any],
              let ids = v["MainWindow"] as? [String] else { return [] }
        return Set(ids)
    }()

    lazy var allCalendars: [EKCalendar] = store.calendars(for: .event).sorted {
        ($0.source.title.lowercased(), $0.title.lowercased()) < ($1.source.title.lowercased(), $1.title.lowercased())
    }

    func isVisible(_ c: EKCalendar) -> Bool { !hiddenIDs.contains(c.calendarIdentifier) }

    /// --calendar (repeatable) > --all > config scope ("view" = what's checked in Calendar.app).
    func scope(_ a: Args) throws -> [EKCalendar] {
        let names = a.all("calendar")
        if !names.isEmpty { return try names.map { try resolveCalendar($0) } }
        if a.has("all") || config["scope"] == "all" { return allCalendars }
        let visible = allCalendars.filter(isVisible)
        return visible.isEmpty ? allCalendars : visible
    }

    func label(_ c: EKCalendar) -> String { "\(c.source.title)/\(c.title)" }

    /// Accepts an id, an exact title, "Account/Title", or a unique substring.
    func resolveCalendar(_ q: String, writable: Bool = false) throws -> EKCalendar {
        let all = allCalendars
        if let c = all.first(where: { $0.calendarIdentifier == q }) { return c }
        let lq = q.lowercased()
        var cands = all.filter { $0.title.lowercased() == lq }
        if cands.isEmpty, let slash = lq.lastIndex(of: "/") {
            let acct = String(lq[..<slash]), name = String(lq[lq.index(after: slash)...])
            cands = all.filter { $0.title.lowercased() == name && $0.source.title.lowercased().contains(acct) }
        }
        if cands.isEmpty { cands = all.filter { $0.title.lowercased().contains(lq) } }
        if writable && !cands.isEmpty {
            let w = cands.filter(\.allowsContentModifications)
            guard !w.isEmpty else { throw CLIError("\"\(q)\" only matches read-only calendars (\(cands.map(label).joined(separator: ", ")))") }
            cands = w
        }
        if cands.count > 1 {
            let v = cands.filter(isVisible)
            if v.count == 1 { return v[0] }
        }
        guard !cands.isEmpty else {
            throw CLIError("no calendar matches \"\(q)\"; see `acal calendars`")
        }
        guard cands.count == 1 else {
            let opts = cands.map { "\(label($0)) (\($0.calendarIdentifier))" }.joined(separator: ", ")
            throw CLIError("\"\(q)\" matches several calendars: \(opts). Use Account/Name or the id.")
        }
        if writable && !cands[0].allowsContentModifications {
            throw CLIError("calendar \(label(cands[0])) is read-only")
        }
        return cands[0]
    }

    func defaultCalendar() throws -> EKCalendar {
        if let n = config["defaultCalendar"] { return try resolveCalendar(n, writable: true) }
        if let c = store.defaultCalendarForNewEvents, c.allowsContentModifications { return c }
        if let c = allCalendars.first(where: { $0.allowsContentModifications && isVisible($0) }) { return c }
        throw CLIError("no writable calendar found")
    }

    // MARK: events

    /// EventKit caps a predicate at four years, so long ranges are fetched in yearly chunks.
    func events(from: Date, to: Date, in calendars: [EKCalendar]?) -> [EKEvent] {
        var out: [EKEvent] = []
        var seen = Set<String>()
        var s = from
        while s < to {
            let e = min(to, cal.date(byAdding: .year, value: 1, to: s)!)
            for ev in store.events(matching: store.predicateForEvents(withStart: s, end: e, calendars: calendars)) {
                if seen.insert(eventID(ev)).inserted { out.append(ev) }
            }
            s = e
        }
        return out.sorted {
            $0.startDate != $1.startDate ? $0.startDate < $1.startDate : ($0.title ?? "") < ($1.title ?? "")
        }
    }

    /// Ids are EventKit's eventIdentifier; a repeating event's occurrence adds "@<unix original start>".
    func findEvent(_ id: String) throws -> EKEvent {
        var base = id
        var stamp: Date?
        if let atIdx = id.lastIndex(of: "@"), let n = Int(id[id.index(after: atIdx)...]) {
            base = String(id[..<atIdx])
            stamp = Date(timeIntervalSince1970: Double(n))
        }
        if let t = stamp {
            let window = store.predicateForEvents(withStart: t.addingTimeInterval(-3 * 86400),
                                                  end: t.addingTimeInterval(3 * 86400), calendars: nil)
            let matches = store.events(matching: window).filter {
                $0.eventIdentifier == base || $0.calendarItemIdentifier == base
            }
            if let m = matches.first(where: { abs(($0.occurrenceDate ?? $0.startDate).timeIntervalSince(t)) < 1 }) {
                return m
            }
            // Never fall back to the series: editing "this event" would hit the wrong occurrence.
            throw CLIError("no occurrence of \(base) at \(iso(t)); list events again to get a fresh id")
        }
        if let e = store.event(withIdentifier: base) { return e }
        if let e = store.calendarItem(withIdentifier: base) as? EKEvent { return e }
        throw CLIError("no event with id \(id)")
    }

    // MARK: serialization

    func calendarDict(_ c: EKCalendar) -> [String: Any] {
        var d: [String: Any] = [
            "id": c.calendarIdentifier,
            "title": c.title,
            "account": c.source.title,
            "visible": isVisible(c),
            "writable": c.allowsContentModifications,
            "type": ["local", "caldav", "exchange", "subscription", "birthday"][min(Int(c.type.rawValue), 4)],
        ]
        if let col = c.cgColor, let comps = col.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components, comps.count >= 3 {
            d["color"] = String(format: "#%02X%02X%02X", Int(comps[0] * 255), Int(comps[1] * 255), Int(comps[2] * 255))
        }
        return d
    }

    func eventDict(_ e: EKEvent, full: Bool = false) -> [String: Any] {
        var d: [String: Any] = [
            "id": eventID(e),
            "title": e.title ?? "",
            "start": iso(e.startDate),
            "end": iso(e.endDate),
            "allDay": e.isAllDay,
            "calendar": e.calendar.title,
            "calendarId": e.calendar.calendarIdentifier,
            "account": e.calendar.source.title,
            "recurring": e.hasRecurrenceRules,
            "durationMinutes": Int(e.endDate.timeIntervalSince(e.startDate) / 60),
        ]
        if let l = e.location, !l.isEmpty { d["location"] = l }
        if let b = blockName(e) { d["block"] = b }
        if let me = e.attendees?.first(where: \.isCurrentUser) { d["myStatus"] = participantStatus(me.participantStatus) }
        guard full else { return d }
        d["writable"] = e.calendar.allowsContentModifications
        d["availability"] = availabilityName(e.availability)
        d["status"] = ["none", "confirmed", "tentative", "canceled"][min(Int(e.status.rawValue), 3)]
        if let n = e.notes, !n.isEmpty { d["notes"] = n }
        if let u = e.url { d["url"] = u.absoluteString }
        if let tz = e.timeZone { d["timeZone"] = tz.identifier }
        if let r = e.recurrenceRules?.first { d["repeat"] = describeRule(r) }
        if let alarms = e.alarms, !alarms.isEmpty {
            d["alarms"] = alarms.map { a -> String in
                if let abs = a.absoluteDate { return iso(abs) }
                let o = a.relativeOffset
                return o == 0 ? "at start" : o < 0 ? "\(formatDuration(-o)) before" : "\(formatDuration(o)) after start"
            }
        }
        if let org = e.organizer { d["organizer"] = participantDict(org) }
        if let at = e.attendees, !at.isEmpty { d["attendees"] = at.map(participantDict) }
        if let c = e.creationDate { d["created"] = iso(c) }
        if let m = e.lastModifiedDate { d["modified"] = iso(m) }
        return d
    }

    private func participantDict(_ p: EKParticipant) -> [String: Any] {
        var d: [String: Any] = ["status": participantStatus(p.participantStatus)]
        if let n = p.name { d["name"] = n }
        let s = p.url.absoluteString
        if s.lowercased().hasPrefix("mailto:") { d["email"] = String(s.dropFirst(7)) }
        if p.isCurrentUser { d["me"] = true }
        if p.participantRole == .optional { d["optional"] = true }
        return d
    }
}

func eventID(_ e: EKEvent) -> String {
    let base = e.eventIdentifier ?? e.calendarItemIdentifier
    if e.hasRecurrenceRules || e.isDetached {
        return base + "@" + String(Int((e.occurrenceDate ?? e.startDate).timeIntervalSince1970))
    }
    return base
}

func blockName(_ e: EKEvent) -> String? {
    guard let u = e.url, u.scheme == blockScheme, u.host == "block" else { return nil }
    return u.lastPathComponent.removingPercentEncoding
}

func blockURL(_ slug: String) -> URL {
    URL(string: "\(blockScheme)://block/\(slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug)")!
}

func isDeclined(_ e: EKEvent) -> Bool {
    e.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined
}

/// Events marked "free" still block time unless --ignore-free: Gmail's auto-added flights,
/// hotels and reservations are "free" but you can't be at the gym during a flight.
var ignoreFreeEvents = false

/// Does this event take up time? (timed, not canceled, not declined)
func blocksTime(_ e: EKEvent) -> Bool {
    !e.isAllDay && e.status != .canceled && !isDeclined(e) && !(ignoreFreeEvents && e.availability == .free)
}

func participantStatus(_ s: EKParticipantStatus) -> String {
    switch s {
    case .pending: return "pending"
    case .accepted: return "accepted"
    case .declined: return "declined"
    case .tentative: return "tentative"
    case .delegated: return "delegated"
    case .completed: return "completed"
    case .inProcess: return "in-process"
    default: return "unknown"
    }
}

func availabilityName(_ a: EKEventAvailability) -> String {
    switch a {
    case .busy: return "busy"
    case .free: return "free"
    case .tentative: return "tentative"
    case .unavailable: return "unavailable"
    default: return "busy"
    }
}

func describeRule(_ r: EKRecurrenceRule) -> String {
    let unit = ["day", "week", "month", "year"][min(Int(r.frequency.rawValue), 3)]
    var s = r.interval == 1 ? ["daily", "weekly", "monthly", "yearly"][min(Int(r.frequency.rawValue), 3)]
        : "every \(r.interval) \(unit)s"
    if let days = r.daysOfTheWeek, !days.isEmpty {
        s += " on " + days.map { weekdayShort[$0.dayOfTheWeek.rawValue] }.joined(separator: ",")
    }
    if let end = r.recurrenceEnd {
        if let d = end.endDate { s += " until \(ymd(d))" } else { s += " ×\(end.occurrenceCount)" }
    }
    return s
}
