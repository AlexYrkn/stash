<p align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="stash icon">
</p>

<h1 align="center">stash</h1>

<p align="center">
  <b>Personal finance for your Mac — and for your AI agent.</b><br>
  Encrypted vaults on your disk, a native SwiftUI app, and a CLI your agent uses to do the boring parts.
</p>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/badge/download-.dmg-2F4FE0?style=flat-square" alt="Download"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey?style=flat-square" alt="MIT"></a>
</p>

<p align="center">
  <a href="README.ru.md">Читать на русском</a> · <a href="https://stash.alexyrkn.tech/">Website</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/overview-dark.png">
  <img src="assets/overview.png" alt="stash overview screen with demo data">
</picture>

> [!NOTE]
> The interface is in Russian for now. Amounts are tracked in ₽ and $, with Central Bank of Russia exchange rates.

## Why

A spreadsheet is a good way to track money until it isn't: one sheet per month, manual exchange rates, copy-pasting bank statements. stash keeps the same model — **assets, income, expenses by your own categories** — but every record has a date, so you can look at any period, any day.

The routine work (sorting a bank statement into categories, reading a broker report) is done by **your own AI agent** — Claude Code, Codex, Claude Desktop — through the `stash` CLI or MCP. The app stores, calculates and shows. There is no LLM inside the app and nothing leaves your Mac.

## Features

- **Overview** — net worth by asset class, currency split, spending pace against last month, and a “needs attention” list that builds itself.
- **Expenses & income** — category tables for any period: this month, quarter, year, all time or custom dates.
- **Capital** — balances over time and an explanation of every change: savings + FX effect + unexplained.
- **Events** — tag a trip or a renovation and see its full cost across months, without bloating everyday categories.
- **Forecast** — expected income, regular and typical spending, planned purchases and a buffer for the unexpected.
- **Portfolio** — securities and crypto positions with prices and payouts from T-Invest and CoinGecko.
- **Quick entry** — ⌘K form for cash, debts, transfers and plans.
- **Automation** — CBR exchange rates, daily encrypted backups, monthly summary notifications.

## Privacy and security

- Each vault is a SQLCipher database (AES-256) in `~/Library/Application Support/stash`.
- The password becomes a key via PBKDF2 and is never stored. A recovery key is shown once at creation.
- Touch ID unlock uses a Secure Enclave key.
- The agent talks to the running app over a unix socket readable only by your user. The key never leaves the app process; a locked vault means the agent gets a refusal.
- A **demo vault** with generated data opens without a password — try everything there first.

## Install

1. Download `stash-<version>.dmg` from [Releases](../../releases/latest) and drag **stash** to Applications.
2. The app is not notarized by Apple, so on the first launch macOS will refuse to open it. Either:
   - open **System Settings → Privacy & Security** and click **Open Anyway** next to stash, or
   - run `xattr -dr com.apple.quarantine /Applications/stash.app` in Terminal.
3. Create a vault or open the demo.

Requires macOS 26 on Apple Silicon.

### The `stash` command

The CLI ships inside the app. To put it on your `PATH`:

- **In the app:** Settings → **Команда stash** → **Установить**. This creates a symlink at `~/.local/bin/stash`.
- **Manually:**

  ```sh
  mkdir -p ~/.local/bin
  ln -sf /Applications/stash.app/Contents/Helpers/stash ~/.local/bin/stash
  ```

If your shell can't find `stash`, add `~/.local/bin` to `PATH`:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

## Using it with an agent

The app must be running with a vault open. Every command prints JSON.

```sh
stash status                      # which vault is open
stash accounts                    # accounts, categories, tags, rules…
stash report --from 2026-11-01 --to 2026-11-30 --currency RUB
stash import ops --file ops.json --source statement.pdf --dry-run
stash batch undo 12               # every import is a batch you can roll back
stash --help                      # full command list
```

Exit codes: `0` ok, `1` error or conflicts, `2` the app isn't running.

**MCP.** `stash mcp` serves the same commands as MCP tools over stdio.

```sh
claude mcp add stash -- ~/.local/bin/stash mcp     # Claude Code
```

```json
{ "mcpServers": { "stash": { "command": "/Users/you/.local/bin/stash", "args": ["mcp"] } } }
```

**Skills.** [`skills/`](skills) contains step-by-step instructions for the agent: [bank statements](skills/bank-statement/SKILL.md), [broker reports](skills/broker-report/SKILL.md) and [portfolio snapshots](skills/portfolio/SKILL.md). Point your agent at them or copy them into its skills folder.

## Build from source

Requires Xcode with Swift 6.2 or newer.

```sh
swift build && swift test         # package and tests
scripts/bundle.sh                 # → build/stash.app (ad-hoc signed)
scripts/dev.sh                    # → build/stash-dev.app: own data folder stash-dev and command stash-dev
scripts/dmg.sh                    # → build/stash-<version>.dmg
swift run stash-snapshots build/snapshots   # PNG of every screen on demo data
```

If `xcode-select -p` points to CommandLineTools, prefix commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. `STASH_ROOT=/path` switches the vault folder for both the app and the CLI.

### Layout

| Path | What |
|---|---|
| `Sources/StashCore` | Core without UI: vault (SQLCipher), schema, import, ledger, analytics, forecast, Agent API, backups, market data |
| `Sources/StashUI` | Screens and app state |
| `Sources/StashApp` | App entry point |
| `Sources/stash` | CLI: argv → JSON over the socket. No dependency on the core |
| `Sources/StashMCP` | MCP (JSON-RPC) adapter over the Agent API |
| `Sources/stash-snapshots` | Screen snapshots for layout checks |
| `Tests/` | Swift Testing suites |
| `Vendor/GRDB` | GRDB + SQLCipher, updated only via `scripts/vendor-grdb.sh` |

## License

[MIT](LICENSE). Bundled: [GRDB](https://github.com/groue/GRDB.swift) (MIT), [SQLCipher](https://www.zetetic.net/sqlcipher/) (BSD-style), fonts Onest and Geologica (SIL OFL 1.1).
