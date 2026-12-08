<p align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="иконка stash">
</p>

<h1 align="center">stash</h1>

<p align="center">
  <b>Личные финансы на Mac — для вас и вашего ИИ-агента.</b><br>
  Зашифрованные сейфы на диске, нативное приложение на SwiftUI и CLI, через который агент делает рутину.
</p>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/badge/скачать-.dmg-2F4FE0?style=flat-square" alt="Скачать"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/лицензия-MIT-lightgrey?style=flat-square" alt="MIT"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="https://stash.alexyrkn.tech/">Сайт</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/overview-dark.png">
  <img src="assets/overview.png" alt="Экран «Обзор» на демо-данных">
</picture>

## Зачем

Таблица хороша, пока не надоест: лист на каждый месяц, курс руками, копипаст из выписок. stash сохраняет ту же модель — **активы, доходы, расходы по своим категориям**, — но у каждой записи есть дата, поэтому смотреть можно любой период и любой день.

Рутину — разложить выписку по категориям, разобрать отчёт брокера — делает **ваш собственный агент** (Claude Code, Codex, Claude Desktop) через CLI `stash` или MCP. Приложение хранит, считает и показывает. LLM внутри приложения нет, данные не покидают Mac.

## Что умеет

- **Обзор** — капитал по классам активов, доля валют, темп трат против прошлого месяца и список «Требует внимания», который собирается сам.
- **Расходы и доходы** — таблицы категорий за любой период: месяц, квартал, год, всё время или свои даты.
- **Капитал** — история балансов и разбор каждого изменения: сбережения + курс + необъяснённое.
- **События** — поездка или ремонт тегом: полная стоимость за все месяцы, обычные категории не раздуваются.
- **Прогноз** — ожидаемые доходы, регулярные и обычные траты, запланированные покупки и запас на непредвиденное.
- **Портфель** — бумаги и крипта с ценами и выплатами из T-Invest и CoinGecko.
- **Быстрый ввод** — форма по ⌘K для наличных, долгов, переводов и планов.
- **Автоматика** — курс ЦБ, ежедневные зашифрованные бэкапы, месячная сводка уведомлением.

## Приватность и безопасность

- Каждый сейф — база SQLCipher (AES-256) в `~/Library/Application Support/stash`.
- Пароль превращается в ключ через PBKDF2 и нигде не хранится. Ключ восстановления показывается один раз при создании.
- Touch ID работает через ключ в Secure Enclave.
- Агент общается с запущенным приложением через unix-сокет, доступный только вашему пользователю. Ключ не покидает процесс приложения; сейф заблокирован — агент получает отказ.
- **Демо-сейф** со сгенерированными данными открывается без пароля — начните с него.

## Установка

1. Скачайте `stash-<версия>.dmg` из [Releases](../../releases/latest) и перетащите **stash** в «Программы».
2. Приложение не нотаризовано Apple, поэтому при первом запуске macOS откажется его открыть. Либо:
   - откройте **Системные настройки → Конфиденциальность и безопасность** и нажмите **Всё равно открыть** рядом со stash,
   - либо выполните в Терминале `xattr -dr com.apple.quarantine /Applications/stash.app`.
3. Создайте сейф или откройте демо.

Нужна macOS 26 на Apple Silicon.

### Команда `stash`

CLI лежит внутри приложения. Чтобы он был в `PATH`:

- **В приложении:** Настройки → **Команда stash** → **Установить**. Появится симлинк `~/.local/bin/stash`.
- **Вручную:**

  ```sh
  mkdir -p ~/.local/bin
  ln -sf /Applications/stash.app/Contents/Helpers/stash ~/.local/bin/stash
  ```

Если терминал не находит `stash`, добавьте `~/.local/bin` в `PATH`:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

## Работа с агентом

Приложение должно быть запущено с открытым сейфом. Каждая команда отвечает JSON.

```sh
stash status                      # какой сейф открыт
stash accounts                    # счета, категории, теги, правила…
stash report --from 2026-11-01 --to 2026-11-30 --currency RUB
stash import ops --file ops.json --source statement.pdf --dry-run
stash batch undo 12               # каждый импорт — партия, её можно откатить
stash --help                      # все команды
```

Коды выхода: `0` — ок, `1` — ошибка или конфликты, `2` — приложение не запущено.

**MCP.** `stash mcp` отдаёт те же команды как MCP-инструменты по stdio.

```sh
claude mcp add stash -- ~/.local/bin/stash mcp     # Claude Code
```

```json
{ "mcpServers": { "stash": { "command": "/Users/you/.local/bin/stash", "args": ["mcp"] } } }
```

**Skills.** В [`skills/`](skills) — пошаговые инструкции для агента: [выписка банка](skills/bank-statement/SKILL.md), [отчёт брокера](skills/broker-report/SKILL.md) и [состав портфеля](skills/portfolio/SKILL.md). Укажите их агенту или скопируйте в его папку skills.

## Сборка из исходников

Нужен Xcode со Swift 6.2 или новее.

```sh
swift build && swift test         # пакет и тесты
scripts/bundle.sh                 # → build/stash.app (ad-hoc подпись)
scripts/dev.sh                    # → build/stash-dev.app: своя папка данных stash-dev и команда stash-dev
scripts/dmg.sh                    # → build/stash-<версия>.dmg
swift run stash-snapshots build/snapshots   # PNG всех экранов на демо-данных
```

Если `xcode-select -p` указывает на CommandLineTools, добавьте перед командами `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. `STASH_ROOT=/путь` меняет папку сейфов для приложения и CLI.

### Структура

| Где | Что |
|---|---|
| `Sources/StashCore` | Ядро без UI: сейф (SQLCipher), схема, импорт, подсчёты, прогноз, Agent API, бэкапы, рыночные данные |
| `Sources/StashUI` | Экраны и состояние приложения |
| `Sources/StashApp` | Точка входа приложения |
| `Sources/stash` | CLI: argv → JSON в сокет. Без зависимости от ядра |
| `Sources/StashMCP` | MCP-адаптер (JSON-RPC) поверх Agent API |
| `Sources/stash-snapshots` | Снимки экранов для проверки вёрстки |
| `Tests/` | Тесты на Swift Testing |
| `Vendor/GRDB` | GRDB + SQLCipher, обновлять только через `scripts/vendor-grdb.sh` |

## Лицензия

[MIT](LICENSE). В комплекте: [GRDB](https://github.com/groue/GRDB.swift) (MIT), [SQLCipher](https://www.zetetic.net/sqlcipher/) (BSD-подобная), шрифты Onest и Geologica (SIL OFL 1.1).
