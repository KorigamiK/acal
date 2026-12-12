import Foundation

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// Minimal argv parser: `--name value`, `--name=value`, boolean flags, short aliases.
/// Options are repeatable; `list()` also splits comma-separated values.
struct Args {
    var positional: [String] = []
    var opts: [String: [String]] = [:]
    var flags: Set<String> = []

    static let boolFlags: Set<String> = [
        "json", "all", "all-day", "timed", "yes", "no-alarm", "dry-run", "help",
        "apply", "replace", "clear", "weekdays", "version", "force", "ignore-free",
    ]
    static let short: [Character: String] = [
        "c": "calendar", "s": "start", "e": "end", "d": "duration", "n": "limit",
        "l": "location", "y": "yes", "h": "help", "v": "version", "f": "file",
    ]

    init() {}

    init(_ argv: [String]) throws {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a == "--" {
                positional += argv[(i + 1)...]
                break
            }
            if a.hasPrefix("--") {
                var name = String(a.dropFirst(2))
                var inline: String?
                if let eq = name.firstIndex(of: "=") {
                    inline = String(name[name.index(after: eq)...])
                    name = String(name[..<eq])
                }
                try take(name, inline, argv, &i)
            } else if a.count == 2, a.hasPrefix("-"), let full = Args.short[a.last!] {
                try take(full, nil, argv, &i)
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    /// Build Args from a JSON object (used by `acal batch`).
    init(json: [String: Any]) {
        for (k, v) in json {
            switch v {
            case let b as Bool where Args.boolFlags.contains(k):
                if b { flags.insert(k) }
            case let s as String:
                opts[k, default: []].append(s)
            case let n as NSNumber:
                opts[k, default: []].append(n.stringValue)
            case let arr as [Any]:
                for x in arr { opts[k, default: []].append("\(x)") }
            default:
                break
            }
        }
    }

    private mutating func take(_ name: String, _ inline: String?, _ argv: [String], _ i: inout Int) throws {
        if Args.boolFlags.contains(name) {
            if let v = inline, ["false", "0", "no"].contains(v.lowercased()) { return }
            flags.insert(name)
            return
        }
        if let v = inline {
            opts[name, default: []].append(v)
            return
        }
        guard i + 1 < argv.count else { throw CLIError("--\(name) needs a value") }
        i += 1
        opts[name, default: []].append(argv[i])
    }

    func has(_ k: String) -> Bool { flags.contains(k) }
    func str(_ k: String) -> String? { opts[k]?.last }
    func all(_ k: String) -> [String] { opts[k] ?? [] }
    func list(_ k: String) -> [String] {
        all(k).flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty }
    }

    /// Reject typos early: agents learn faster from an error than from a silently ignored flag.
    func allow(_ keys: [String]) throws {
        let ok = Set(keys).union(["json", "help"])
        for k in Array(opts.keys) + Array(flags) where !ok.contains(k) {
            throw CLIError("unknown option --\(k)")
        }
    }
}
