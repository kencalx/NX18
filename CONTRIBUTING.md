# Contributing

Issues and pull requests are welcome. Read [AGENTS.md](AGENTS.md) and [docs/development.md](docs/development.md) before opening a PR.

## Reporting a problem

Attach logs with every issue:
- **iPhone / iPad:** in-game menu › **Share log** (`log.txt` and `log.prev.txt`), or Beam **Settings › Stats & Diagnostics**.
- **Mac:** `python3 scripts/bug_report.py <title ID | .app | game folder>` (writes a zip with home paths redacted to `~`).

## Never commit or attach game files, keys, or firmware

Never commit or attach RomFS data, code modules, shaders, dumps, `prod.keys`, `MiiModel` `.dat` files, certificates, provisioning profiles, or raw `.build/` artifacts. Logs, screenshots, title IDs, build IDs, and offsets are fine.

## Conventions

- **Commits:** plain `git commit` using your configured identity. Explain symptom, cause, fix, and verification in plain English.
- **General fixes first:** prefer fixes that apply to all games over title- or build-specific workarounds ([AGENTS.md](AGENTS.md)).
- **Where findings go:** per-game facts go in `dm/games/<id>/README.md`; general mechanisms go in `docs/reference/<subsystem>.md` (Symptom, Cause, Fix, Found on), then run `python3 dm/tools/docs_symptoms.py`.
- **Virtual Carts (`.nx`):** all tools must emit sealed `N18C` carts; plain `NXAR` files are accepted read-only for conversion only.
- **Front-end changes:** add a `Front-ends:` line in the commit message when front ends must react ([Following main](docs/frontends.md#following-main)).
- **Shader chain:** after modifying any chain tool, run `python3 dm/gfx/tools/dmsh_chain.py --header` and commit `dm/gfx/nvn/dmsh_chain.h`.
- **Line endings:** pure LF (`\n`).

## Verification

- Run relevant host C tests (`make -C dm/host/tests GAME=<id>`), GPU tests on Apple silicon (`make -C dm/gfx/tests GAME=<id> run`), Rust tests (`cargo test --manifest-path dm/tools/nx18_fast/Cargo.toml`), and Python checks (`test_docs.py`, `test_env_switches.py`, `test_launcher_settings.py`).
- For Beam changes, run `BeamTests.xctest` and confirm `bash beam/ios/build_beam_ios.sh` succeeds when touching shared `beam/ios/` code.
- Keep `README.md` text-only for the Switch 2 games list and ensure `NX18_DEV` never appears in player docs (`README.md`, `docs/building.md`).
