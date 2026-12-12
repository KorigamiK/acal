import Foundation
import Testing
@testable import acal

// Saturday 12 Dec 2026, 12:50 local time.
let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 12, minute: 50))!

func local(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
    cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
}

@Suite struct Dates {
    @Test(arguments: [
        ("tomorrow 3pm", local(2026, 12, 13, 15)),
        ("fri 10:00", local(2026, 12, 18, 10)),
        ("next mon 9am", local(2026, 12, 14, 9)),
        ("sat 9am", local(2026, 12, 12, 9)),
        ("next sat 9am", local(2026, 12, 19, 9)),
        ("2026-12-20 14:30", local(2026, 12, 20, 14, 30)),
        ("2026-12-20T14:30", local(2026, 12, 20, 14, 30)),
        ("3pm", local(2026, 12, 12, 15)),
        ("15:45", local(2026, 12, 12, 15, 45)),
        ("jan 5 11am", local(2027, 1, 5, 11)),
        ("dec 24 at 7 pm", local(2026, 12, 24, 19)),
        ("12am tomorrow", local(2026, 12, 13, 0)),
        ("+2h", local(2026, 12, 12, 14, 50)),
        ("now", now),
    ])
    func timed(_ input: String, _ want: Date) throws {
        let w = try parseWhen(input, now: now)
        #expect(w.hasTime)
        #expect(w.date == want, "\(input) → \(iso(w.date))")
    }

    @Test(arguments: [
        ("today", local(2026, 12, 12)),
        ("tomorrow", local(2026, 12, 13)),
        ("dec 24", local(2026, 12, 24)),
        ("2027-03-01", local(2027, 3, 1)),
        ("+3d", local(2026, 12, 15)),
        ("-1w", local(2026, 12, 5)),
        ("next week", local(2026, 12, 14)),
    ])
    func dayOnly(_ input: String, _ want: Date) throws {
        let w = try parseWhen(input, now: now)
        #expect(!w.hasTime)
        #expect(w.date == want, "\(input) → \(iso(w.date))")
    }

    @Test func rangeEndCoversWholeDay() throws {
        #expect(rangeEnd(try parseWhen("dec 24", now: now)) == local(2026, 12, 25))
        #expect(rangeEnd(try parseWhen("dec 24 3pm", now: now)) == local(2026, 12, 24, 15))
    }

    @Test func rejectsNonsense() {
        #expect(throws: CLIError.self) { try parseWhen("blorp", now: now) }
        #expect(parseTimeOfDay("15") == nil)
        #expect(parseTimeOfDay("13pm") == nil)
        #expect(parseTimeOfDay("12am")! == (0, 0))
        #expect(parseTimeOfDay("12pm")! == (12, 0))
    }
}

@Suite struct Durations {
    @Test(arguments: [("30m", 1800.0), ("1h", 3600), ("1h30m", 5400), ("1.5h", 5400), ("90", 5400), ("2d", 172_800), ("1 h 15 min", 4500)])
    func parses(_ s: String, _ secs: Double) throws { #expect(try parseDuration(s) == secs) }

    @Test func rejects() {
        #expect(throws: CLIError.self) { try parseDuration("1x") }
        #expect(throws: CLIError.self) { try parseDuration("h") }
    }

    @Test func formats() {
        #expect(formatDuration(1800) == "30m")
        #expect(formatDuration(3600) == "1h")
        #expect(formatDuration(4500) == "1h15m")
    }

    @Test func alarms() throws {
        #expect(try parseAlarmOffsets("10m,1h") == [-600, -3600])
        #expect(try parseAlarmOffsets("+9h") == [32400])
        #expect(try parseAlarmOffsets("none") == [])
        #expect(try parseAlarmOffsets("0") == [0])
    }
}

@Suite struct Days {
    @Test func sets() throws {
        #expect(try parseDays("weekdays") == Set(2...6))
        #expect(try parseDays("mon-fri") == Set(2...6))
        #expect(try parseDays("fri-mon") == [6, 7, 1, 2])
        #expect(try parseDays("mon,wed,fri") == [2, 4, 6])
        #expect(try parseDays("daily") == Set(1...7))
        #expect(throws: CLIError.self) { try parseDays("funday") }
    }
}

@Suite struct Slots {
    let d = local(2026, 12, 14)
    func t(_ h: Int, _ m: Int = 0) -> Date { at(d, (h, m)) }

    @Test func mergesOverlaps() {
        let m = merge([(t(10), t(11)), (t(9), t(10, 30)), (t(13), t(14)), (t(14), t(15))])
        #expect(m.count == 2)
        #expect(m[0].start == t(9) && m[0].end == t(11))
        #expect(m[1].start == t(13) && m[1].end == t(15))
    }

    @Test func findsGaps() {
        let g = gaps(in: (t(9), t(18)), busy: merge([(t(8), t(9, 30)), (t(12), t(13)), (t(17), t(19))]))
        #expect(g.map { [$0.start, $0.end] } == [[t(9, 30), t(12)], [t(13), t(17)]])
    }

    @Test func emptyDayIsOneGap() {
        let g = gaps(in: (t(9), t(18)), busy: [])
        #expect(g.count == 1 && g[0].start == t(9) && g[0].end == t(18))
    }

    @Test func roundsUp() {
        #expect(roundUp(t(9, 1)) == t(9, 5))
        #expect(roundUp(t(9, 5)) == t(9, 5))
    }
}

@Suite struct ArgParsing {
    @Test func mixed() throws {
        let a = try Args(["Lunch", "with", "Sam", "-s", "tomorrow 1pm", "--duration=1h", "--alarm", "10m", "--alarm", "1h", "--json", "--from", "-7d"])
        #expect(a.positional == ["Lunch", "with", "Sam"])
        #expect(a.str("start") == "tomorrow 1pm")
        #expect(a.str("duration") == "1h")
        #expect(a.all("alarm") == ["10m", "1h"])
        #expect(a.str("from") == "-7d")
        #expect(a.has("json"))
        #expect(throws: CLIError.self) { try a.allow(["start"]) }
    }

    @Test func fromJSON() {
        let a = Args(json: ["title": "Gym", "no-alarm": true, "all-day": false, "alarm": ["10m", "1h"], "count": 3])
        #expect(a.str("title") == "Gym")
        #expect(a.has("no-alarm") && !a.has("all-day"))
        #expect(a.all("alarm") == ["10m", "1h"])
        #expect(a.str("count") == "3")
    }

    @Test func splitsIDs() {
        #expect(splitIDs(["a b\nc", "d"]) == ["a", "b", "c", "d"])
    }
}

@Suite struct RhythmFile {
    @Test func starterTemplateLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rhythm-\(UUID()).json")
        try starterRhythm.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let r = try Rhythm.load(url)
        #expect(r.buffer == 600)
        #expect(r.blocks.count == 8)
        let gym = try #require(r.blocks.first { $0.slug == "gym" })
        #expect(gym.days == [2, 3, 5, 6])
        #expect(gym.minDuration == 2700)
        #expect(r.blocks.first { $0.name == "Shutdown & plan tomorrow" }?.slug == "shutdown-plan-tomorrow")
    }

    @Test func rejectsBlockWithoutTime() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rhythm-\(UUID()).json")
        try #"{"blocks":[{"name":"x","duration":"1h"}]}"#.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: CLIError.self) { try Rhythm.load(url) }
    }
}

@Suite struct Rotation {
    @Test func loadsAndMatchesTitles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rhythm-\(UUID()).json")
        try #"{"blocks":[{"name":"Gym","days":"mon-sat","window":"08:30-10:30","duration":"1h","rotate":["Push","Pull","Legs"],"rotateStart":"Pull"}]}"#
            .write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let b = try Rhythm.load(url).blocks[0]
        #expect(b.rotate == ["Push", "Pull", "Legs"])
        #expect(b.rotateStart == "Pull")
        #expect(b.daysLabel == "mon-sat")
        #expect(rotationIndex(b, "Gym · Legs") == 2)
        #expect(rotationIndex(b, "gym · push") == 0)
        #expect(rotationIndex(b, "Gym") == nil)
    }

    @Test func rejectsUnknownStart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rhythm-\(UUID()).json")
        try #"{"blocks":[{"name":"Gym","start":"08:30","duration":"1h","rotate":["Push","Pull"],"rotateStart":"Legs"}]}"#
            .write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: CLIError.self) { try Rhythm.load(url) }
    }
}
