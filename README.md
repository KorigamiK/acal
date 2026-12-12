# acal

A fast command-line tool for Apple Calendar, for both people and coding agents. It's the calendar companion to [`amail`](https://github.com/KorigamiK/amail).

`acal` talks to EventKit, the same store Calendar.app uses, from one native Swift binary. A call takes about 40 ms. There's no AppleScript and no UI scripting. It covers every account synced to Calendar.app (iCloud, Google, Exchange, subscriptions), and changes sync like normal edits.

```sh
acal view                                   # which calendars are checked in Calendar.app
acal today                                  # agenda for your checked calendars
acal events --from mon --days 5 -c Work
acal free --days 3 --min 1h                 # open slots in your work hours
acal add "Dentist" -s "tue 4pm" -d 45m -l "Smile Clinic"
acal add "Mum's birthday" -s dec 24         # date only → all-day
acal edit <id> -s fri                       # same time, another day
acal delete <id>                            # preview; add --yes to delete
acal plan --date mon --days 5               # lay out your rhythm around real events (dry run)
acal plan --date tomorrow --apply
acal stats --days 7                         # hours per calendar / rhythm block
```

Add `--json` to any command for machine-readable output.

## Design

- **Your view is the default scope.** Read commands look only at calendars checked in Calendar.app's sidebar. acal reads `DisabledCalendars` from Calendar's preferences live, so checking or unchecking a calendar in the app changes what acal sees. Use `-c NAME` or `--all` to widen it.
- **Defaults everywhere.** `acal add "Title"` is a complete command. The calendar, duration, alarms, availability and start time (the next whole hour) come from `acal config`. A date with no time makes an all-day event.
- **Stable ids.** Ids are EventKit's `eventIdentifier`. An occurrence of a repeating event adds `@<original start>`, so editing "this occurrence" never hits the wrong one (`--span future` changes the rest of the series).
- **Safe writes.** `delete` only previews unless you pass `--yes`. `--dry-run` works on every write. `batch` applies many operations from JSON in one commit and saves nothing if any of them fails.
- **Rhythm planning.** `~/.config/acal/rhythm.json` describes the shape of your days. `acal plan` places each block at its fixed time or in the first gap in its window, around your real events. Blocks can shrink to a `min` length to fit. Every block it creates carries `acal://block/<id>` in its URL field. That's how re-running knows what's already planned, and how `--replace` only re-lays acal's own future blocks.
- **Events marked "free" still take time.** Gmail adds flights and hotels as "free" events, so `free` and `plan` count every timed event as occupied unless you pass `--ignore-free`.

## Install

Requires macOS 14 (Sonoma) or later.

```sh
brew install korigamik/tap/acal
acal auth             # macOS asks for Calendar access the first time
```

Homebrew builds acal from source with Swift, so it needs the Xcode Command Line Tools (`xcode-select --install`). Full Xcode isn't required.

Or from source:

```sh
git clone https://github.com/KorigamiK/acal && cd acal
make install          # builds and copies acal to ~/.local/bin (PREFIX=/usr/local to change)
make skill            # links the agent skill into ~/.claude/skills and ~/.agents/skills
```

### Permissions

The first command that touches your calendars asks for **Calendars → Full Access** for the app running acal (your terminal or agent app). If you denied it earlier, turn it on in System Settings → Privacy & Security → Calendars.

## Configuration

`acal config` lists every key with its current value. Settings are stored in `~/.config/acal/config.json` (or `$XDG_CONFIG_HOME/acal`, or `$ACAL_CONFIG_DIR`).

| key | default | meaning |
| --- | --- | --- |
| `defaultCalendar` | Calendar.app's default | name, `Account/Name` or id |
| `defaultDuration` | `30m` | length of new timed events |
| `defaultAlarms` | `10m` | `10m,1h` or `none` |
| `defaultAllDayAlarms` | `none` | `+9h` = 9:00 that day |
| `defaultAvailability` | `busy` | `busy`, `free`, `tentative` |
| `workHours` | `09:00-18:00` | window `free` searches |
| `scope` | `view` | `view` = checked calendars, `all` = everything |

```sh
acal config set defaultCalendar "iCloud/Work"
acal config set defaultAlarms none
```

## Rhythm

```sh
acal rhythm init      # writes a starter template (see examples/rhythm.json)
acal rhythm           # shows the blocks; flags calendars that don't resolve
```

```json
{
  "buffer": "10m",
  "blocks": [
    { "name": "Gym", "calendar": "Health", "days": "mon,tue,thu,fri",
      "window": "07:45-10:00", "start": "08:00", "duration": "1h15m", "min": "45m", "alarm": "15m" },
    { "name": "Deep work", "calendar": "Work", "days": "weekdays", "window": "09:30-13:00", "duration": "2h30m" },
    { "name": "Wind down", "calendar": "Personal", "days": "daily", "start": "22:30", "duration": "30m" }
  ]
}
```

| field | |
| --- | --- |
| `name`, `duration` | required |
| `start` | fixed time; inside a `window` it's the preferred time |
| `window` | `HH:MM-HH:MM`: the block goes in the first gap that fits |
| `min` | shortest length the block may shrink to when the day is full |
| `days` | `daily`, `weekdays`, `weekends`, `mon,wed,fri`, `mon-fri` (default daily) |
| `rotate`, `rotateStart` | variants titled `Name · Variant` in turn (e.g. Push/Pull/Legs), continuing from the last session in the calendar |
| `calendar`, `alarm`, `notes`, `location`, `availability`, `id` | optional |

Blocks are placed in file order, so put the ones that matter most first. For separate Health or Personal calendars, use `acal calendars create Health --account iCloud --color "#34C759"`.

Plan output: `+` new · `~` shortened · `=` already planned · `!` can't fit (with the reason) · `·` past.

## Using it with coding agents

[`skills/acal/SKILL.md`](skills/acal/SKILL.md) is an [agent skill](https://agentskills.io). It covers scope, defaults, safe deletes, recurring-event spans, batch, and the rhythm workflow (dry run first, never move other people's meetings). Link it for Claude Code (`~/.claude/skills`) and for Codex/opencode (`~/.agents/skills`):

```sh
skill="$(brew --prefix)/share/acal/skills/acal"   # or "$PWD/skills/acal" for a source checkout (`make skill` does this)
mkdir -p ~/.agents/skills ~/.claude/skills
ln -sfn "$skill" ~/.agents/skills/acal    # Codex + opencode
ln -sfn "$skill" ~/.claude/skills/acal    # Claude Code
```

Or install it with `bunx skills add KorigamiK/acal --skill acal`. If you used a calendar MCP server or AppleScript-based calendar tool before, remove it so agents have only one way to reach your calendar.

If your agent can require approval for shell commands, require it for `acal delete * --yes` and `acal plan * --replace`.

## Development

```sh
make test             # Swift Testing: date parsing, durations, slot finding, args, rhythm loading
make build
```

Source layout: `Args` (argv), `Dates` (parsing and formatting), `Config`, `Store` (EventKit access, scope, ids, JSON), `Ops` (add/edit/delete), `Plan` (free slots, rhythm, stats), and `main` (commands and text output).
