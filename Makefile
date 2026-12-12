PREFIX ?= $(HOME)/.local
BIN := .build/release/acal

.PHONY: build test install uninstall skill clean

build:
	swift build -c release

test:
	swift test

# Copies the binary (a symlink into .build would break on `swift package clean`).
install: build
	install -d $(PREFIX)/bin
	install -m 755 $(BIN) $(PREFIX)/bin/acal
	@echo "installed $(PREFIX)/bin/acal"

# Links the agent skill for Claude Code (~/.claude/skills) and Codex/opencode (~/.agents/skills).
skill:
	mkdir -p $(HOME)/.claude/skills $(HOME)/.agents/skills
	ln -sfn $(CURDIR)/skills/acal $(HOME)/.claude/skills/acal
	ln -sfn $(CURDIR)/skills/acal $(HOME)/.agents/skills/acal
	@echo "linked skills/acal into ~/.claude/skills and ~/.agents/skills"

uninstall:
	rm -f $(PREFIX)/bin/acal $(HOME)/.claude/skills/acal $(HOME)/.agents/skills/acal

clean:
	swift package clean
