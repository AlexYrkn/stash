# stash — guide for coding agents

Native macOS personal-finance app (SwiftUI) with encrypted vaults, plus the `stash` CLI and MCP server that the user's own agent uses for routine work (bank statements, broker reports). Everything is local: no server, no telemetry. Shared by all agents (Claude Code, Codex, others); `CLAUDE.md` imports it.

## Layout

| Path | What |
|---|---|
| `Sources/StashCore` | Core without UI: vault (`Vault`, SQLCipher), schema and migrations (`Schema.swift`), import, calculations (`Ledger`, `Analytics`, `Forecast`, `Events`), `AgentAPI` (every agent command), backup, CBR rates, update check, demo generator, agent socket (`AgentServer`) |
| `Sources/StashUI` | Screens: `XData.load(db, ctx)` + pure rendering; `Workspace` (open vault, period, daily automation), `AppModel`, Settings, ⌘K entry (`Entry/`) |
| `Sources/StashApp` | App entry point (scenes live in `StashUI/StashScenes.swift`) |
| `Sources/stash` | CLI: argv → JSON request to the app socket. **No dependency on StashCore.** `stash mcp` is the stdio MCP server |
| `Sources/StashMCP` | JSON-RPC MCP over the Agent API (plain Foundation) |
| `Sources/stash-snapshots` | PNG renders of screens on demo data |
| `Tests/` | Swift Testing: `StashCoreTests`, `StashMCPTests` |
| `Vendor/GRDB` | Patched GRDB + SQLCipher. Update only via `scripts/vendor-grdb.sh` |
| `skills/` | **Product** skills for the end user's agent (statement, broker report, portfolio). Not instructions for developing this repo |
| `scripts/` | `bundle.sh`, `dev.sh`, `dmg.sh`, `vendor-grdb.sh` |

## Build and verify

Requires Xcode with Swift ≥ 6.2 and macOS 26. If `xcode-select -p` points to CommandLineTools, prefix commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

- `swift build`, `swift test` — the package and all tests. Green tests are required before a commit.
- `swift run stash-snapshots build/snapshots` — light/dark, ₽/$ and form renders. Check layout by looking at the PNGs. `ImageRenderer` does not draw `ScrollView`, `Form`, `TextField`, `DatePicker` or system buttons, so buttons have custom styles and fields have text stand-ins in snapshots. Settings never appear in snapshots.
- `scripts/dev.sh` → `build/stash-dev.app`: its own bundle ID, data folder `~/Library/Application Support/stash-dev` and command `stash-dev`. **Use it for manual checks.** `scripts/bundle.sh` (release flavor) shares data with the installed app — that is the user's real money.
- `stash-dev --help` — CLI commands; the dev app must be running with a vault open.
- Inside an agent sandbox `swift build`, Unix sockets and `.git` writes fail. Run them outside it.

## Rules

- **No real user data** anywhere: tests, demo, fixtures, commits, issues, logs. Use made-up names and amounts. Vaults, `.xlsx` and `.env` stay out of git (`.gitignore`).
- Money is `amount_minor` as an integer in the currency's minor units. Never `Double` for amounts.
- Swift 6 strict concurrency. Tests use Swift Testing (`import Testing`). Logic lives in `StashCore` and is covered by tests; the UI only displays and collects input.
- Schema changes: add a new migration in `Schema.swift`; never edit a shipped one.
- The CLI and the app talk over a socket protocol. Change both sides in the same commit.
- One path: no fallback branches, spare parsers or degraded modes.
- UI text is Russian. Code comments follow the surrounding file (mostly Russian).
- Commits: English, imperative, in the style of `git log`. No AI attribution (`Co-Authored-By`, "Generated with").

## Release

1. Bump `VERSION` in `scripts/bundle.sh`; `swift test`.
2. `scripts/dmg.sh` → `build/stash-X.Y.Z.dmg`.
3. Commit, tag `vX.Y.Z` (numbers only: the in-app update check parses it), push with the tag.
4. `gh release create vX.Y.Z build/stash-X.Y.Z.dmg` with notes in the style of previous releases, including the SHA-256.
