# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Upstream `lichess-bot-devs/lichess-bot` — a Python bridge between the Lichess Bot API and a local chess engine. This checkout is operated as a **Martuni host**: `config.yml` is customized to launch the sibling project at `/home/librechat/enginemartuni` (Rust, UCI). A second checkout, `/home/librechat/lichess-bot-kestrel`, runs the account **Voigtsbach** with the engine Kestrel (see below). Upstream defaults live in `config.yml.default` — diff against it before changing `config.yml`, and mirror upstream changes into Martuni-specific overrides rather than reverting them.

Two configuration truths to keep straight: `config.yml` is the **live operator config** (contains the Lichess OAuth token, engine path, and Martuni-specific tweaks — treat it as secret). `config.yml.default` is the upstream template used both as documentation and as the schema `lib/config.py` validates against.

## Engine binding (Martuni)

- Engine binary: `/home/librechat/enginemartuni/target/release/martuni` (built in the sibling Rust crate with `cargo build --release`). `engine.dir` + `engine.name` in `config.yml` point here.
- Protocol: `uci`. `ponder: true` — Martuni implements real pondering (open deadline on `go ponder`, TT-based pondermove).
- `uci_options`: The operator config sets `Hash`, `MoveOverhead` and `SyzygyPath` (explicitly, so tablebases don't depend on which `.env` Martuni finds); Martuni also exposes `Ponder`. Martuni reads its own `.env` from the binary directory / project root before the CWD (override: `MARTUNI_ENV`) — a stray `.env` in this repo used to shadow it. Do **not** add `Threads` or `UCI_ShowWDL` — they are unimplemented. `UCI_Chess960` and `UCI_Variant` are managed automatically by python-chess from the active game, so they must not be listed manually. `MoveOverhead` (no space in the name) is Martuni-internal; `move_overhead` at the top level is lichess-bot's separate network buffer and both apply.
- Accepted play: `standard`, `chess960`, `atomic`, and `crazyhouse`; bullet, blitz, rapid, and classical. Correspondence is intentionally disabled.
- When Martuni gains or loses a UCI option / variant / time control, update `config.yml` here in the same change — the two repos are co-maintained.

## Nebenläufigkeit und Gegner

Seit 03.12.2026 `challenge.concurrency: 1`: Jeder Bot (Martuni wie Voigtsbach) spielt höchstens **eine Partie gleichzeitig**, weil sich beide den Host (2 vCPU) teilen. `accept_bot: false` bei beiden: Es werden nur Menschen angenommen (Martuni seit 18.11.2026). Das frühere `games_reserved_for_humans: 1` bei `concurrency: 2` ist damit entfallen. Ausgehend gilt weiter: `challenge_cron.py` und `variant_challenge_sweep.py` brechen ab, sobald irgendeine Partie läuft.

## Zweiter Bot: Voigtsbach / Kestrel

- Checkout `/home/librechat/lichess-bot-kestrel` (Clone dieses Repos, eigenes venv), Unit **`lichess-bot-kestrel.service`**, PGNs in `/home/librechat/kestrel_games/game_records/`. Eigener Checkout, damit sich die Bots `lichess_bot_auto_logs/` und die PGN-Ablage nicht teilen.
- Token **nicht** in `config.yml` (dort steht `token: "ENV"`), sondern in `~/.config/lichess-kestrel.env` (`LICHESS_BOT_TOKEN=…`, Modus 600), per `EnvironmentFile=` in der Unit.
- Engine `/home/librechat/kestrel/kestrel` (C++, `make` im Engine-Repo). Nur `standard`. UCI-Optionen: `Hash`, `Move Overhead` (**mit** Leerzeichen, anders als Martuni), `SyzygyPath`, `BookFile` (`books/kestrel-clean.bin`), `Book`, `Book Verify`; `ponder: true`.
- Code-Änderungen hier landen per `git pull` (origin = Etschmia/lichess-bot) dort; danach `lichess-bot-kestrel.service` neu starten.
- Voigtsbach lief früher mit Funken auf Horst (SYR-PE-BUTDEV), Branch `feature/voigtsbach-bot`; Horst analysiert nur noch.

## Runtime (systemd)

The bot runs as the system unit **`lichess-bot.service`** (`/etc/systemd/system/lichess-bot.service`, `User=librechat`, `WorkingDirectory=/home/librechat/lichess-bot`, `ExecStart=venv/bin/python lichess-bot.py --config config.yml` (absolute paths), `Restart=always`, `KillSignal=SIGINT`, `KillMode=mixed`, `TimeoutStopSec=900`). Voigtsbach runs as `lichess-bot-kestrel.service`, built the same way. Don't start a second instance by hand while debugging — stop the unit first or you will get duplicate Lichess sessions.

**Config changes require a restart.** `config.yml` is read exactly once at startup by `load_config` in `lib/lichess_bot.py`; there is no file watcher and no SIGHUP handler (only SIGINT is wired up — the unit's `KillSignal=SIGINT` plus `quit_after_all_games_finish: true` makes `systemctl restart` wait for the running game, up to 15 min). The same applies to `lib/versioning.yml` and to rebuilds of Martuni (`cargo build --release` in the sibling repo) — the engine binary is spawned as a subprocess at bot start, so a fresh build is only picked up on restart.

- Restart (graceful, see above): `sudo systemctl restart lichess-bot.service`
- Logs: `journalctl -u lichess-bot.service -f` (plus the repo's own `lichess_bot_auto_logs/`).

## Common commands

Run from the repo root, inside the existing `venv/` (or after `pip install -r requirements.txt -r test_bot/test-requirements.txt`).

```bash
# Run the bot against Lichess (uses config.yml)
python lichess-bot.py
python lichess-bot.py -v                      # verbose: log all Lichess traffic
python lichess-bot.py --config other.yml
python lichess-bot.py -u                      # one-time: upgrade account to BOT

# Full test suite (matches CI)
pytest --log-cli-level=10
pytest test_bot/test_bot.py                   # single file
pytest test_bot/test_bot.py::test_name        # single test
# Engine-integration tests download Stockfish/Fairy-Stockfish into TEMP/ on first run.

# Lint (CI uses this exact invocation)
ruff check --config test_bot/ruff.toml

# Type check (CI runs --strict; keep it clean)
mypy --strict .
```

## Tests

`test_bot/` uses pytest. Notable pieces:

- `conftest.py` spins up shared fixtures; engine tests may download external engines into `TEMP/` (cached in CI).
- `lichess.py` and `uci_engine.py` / `xboard_engine.py` / `buggy_engine.py` are **test doubles**, not production code. `test_bot.py` runs end-to-end loops against the fake Lichess server.
- `test_external_moves.py` exercises the online move sources in `engine_wrapper.py` and needs network access (or VCR-style stubs where present).
- Ruff config for tests lives at `test_bot/ruff.toml` and selects `ALL` with a curated ignore list — respect it rather than adding per-file `# noqa` when a rule is intentionally off globally.

## Versioning

`lib/versioning.yml` holds `lichess_bot_version`, `minimum_python_version`, `deprecated_python_version`, and a `deprecation_date`. `.github/workflows/update_version.py` bumps the version automatically (see the "Auto update version" commits). Don't hand-edit the version unless that workflow is also being changed.
