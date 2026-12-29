# macABS

A native macOS menu bar app that runs [Audiobookshelf](https://github.com/advplyr/audiobookshelf) as a supervised background server. No Docker, no Homebrew, no external dependencies — everything Audiobookshelf needs (a pinned Node.js runtime and a pre-built copy of the server) ships inside the app itself.

> **Unofficial.** This project is not affiliated with, endorsed by, or supported by the Audiobookshelf team. It's a community-built wrapper around their open-source server, in the same spirit as how Radarr/Sonarr-style menu bar apps wrap other self-hosted services. For issues with Audiobookshelf itself (the server, its features, its web UI), please use the [official Audiobookshelf repo](https://github.com/advplyr/audiobookshelf) — file issues here only for problems with this wrapper (the menu bar app, packaging, launch-at-login, etc).

## What it does

- Adds a menu bar icon with Start / Stop / Restart controls for the Audiobookshelf server
- Runs entirely locally — server config and metadata live in `~/Library/Application Support`, your library files stay wherever you point Audiobookshelf's web UI at them
- Optional "Open macABS at Login" and "Auto-start Audiobookshelf" (see below)
- Restarts the server automatically after an unexpected crash (2, 4, 8, 16, 32 seconds, then stops and waits for you; Stop and Quit always win)
- The server port (default 13378) can be changed from the menu; macABS checks that the port is free and offers to restart
- "Compact Database…" stops the server, backs up the configuration, runs SQLite's VACUUM to reclaim unused space (it shows the size before and after), then starts the server again. Needs free disk space for a backup plus the rewrite.
- "Data & Backups" → "Import Existing Data…" brings in an Audiobookshelf install that ran elsewhere (Docker, a manual install, another Mac). Choose the folder that contains its `config` folder (and `metadata`, if it has one). macABS checks the database first, then stops the server, copies the files in, and restarts if the server was running. Anything macABS already had is moved to `backups/before-import-<time>/` (never pruned automatically), and your original files are only read, never changed. Things to know: stop the original server first so its files aren't changing mid-copy; library folder paths inside the database are absolute, so after importing from another Mac re-point your libraries in Audiobookshelf's web UI (macABS itself repoints Audiobookshelf's backup folder if the stored one can't be created on this Mac, for example another user's home folder, since Audiobookshelf won't start otherwise); files owned by root (typical for Docker volumes) can't be read until their ownership is changed or you make a copy with `sudo`; and data from a newer Audiobookshelf than the one in macABS may not start.
- "Data & Backups" → "Restore from Backup…" puts back one of the backups macABS made automatically (before each Audiobookshelf update and before compacting). It stops the server, keeps your current database and settings as `backups/config-<time>-before-restore`, swaps the chosen backup in, and restarts if the server was running. Backups hold the database and settings only, not covers or your library files.
- "Data & Backups" → "Erase All Data…" resets Audiobookshelf to a fresh install. Nothing is deleted: `config/` and `metadata/` are moved to `backups/erased-<time>/` (never pruned automatically; delete it in Finder when you're sure), and your library files are never touched.
- Sleep options (both off by default): "Keep Mac awake while running" stops idle sleep while the server is up (closing a laptop lid or choosing Sleep still sleeps), and "Pause server during sleep" stops the server when the Mac sleeps and starts it again on wake.
- If macABS exits without quitting (a crash, Force Quit, or Stop in Xcode), the Audiobookshelf server it started can be left running and keep its port. The next Start finds and stops that leftover server first (only if it's an orphaned macABS-bundled Node), and Quit now waits for the server to exit before closing.
- On the very first start, opens the web UI so you land in Audiobookshelf's setup wizard
- "View Logs…" opens a normal window; "Show Data Folder in Finder" opens the folder holding the database, metadata and backups
- The menu bar icon shows the server state: headphones = running, pause = stopped, arrows = starting, warning triangle = crashed
- Self-contained: the `.app` bundles its own Node runtime and Audiobookshelf build, so there's nothing to install separately

## The two startup toggles

| Open macABS at Login | Auto-start Audiobookshelf | What happens |
|---|---|---|
| on | on | You log in, macABS appears, the server starts by itself. The "always running" setup most people want. |
| on | off | The icon is always in your menu bar, but the server stays stopped until you click Start. |
| off | on | Nothing at login. As soon as you open macABS yourself, the server starts. |
| off | off | Everything is manual. |

## Automatic Audiobookshelf updates

macABS updates the Audiobookshelf server itself, without a new macABS release:

- A scheduled workflow (`.github/workflows/abs-payload.yml`) watches upstream Audiobookshelf releases. For each new one it builds an Apple Silicon payload (the release's own Node runtime, server, web client, ffmpeg), launch-tests it, and publishes it here as an `abs-vX.Y.Z` release. Scheduled builds wait 24 hours after the upstream release (`MIN_AGE_HOURS`) so day-zero regressions don't reach everyone.
- The app checks those releases shortly after launch and every 6 hours, downloads a newer payload, verifies its SHA-256, and switches to it automatically. There is no prompt.
- Before switching it stops the server and backs up `config/` (the database). If the new version doesn't pass `/healthcheck` and stay running for a further 45 seconds, the app restores the backup, returns to the previous version, and won't retry that release.
- The payload carries its own Node, so upstream Node upgrades (v2.37 moved to Node 24) also apply without an app update. Payloads are installed under `~/Library/Application Support/<bundle id>/versions/`; the copy inside the app is the fallback.

Menu → "Check for Audiobookshelf Update" runs a check immediately. A new macABS release is only needed for changes to the app itself, or if a payload's manifest `format` changes.

## Releasing (maintainers)

Merging a pull request into `main` publishes a new signed, notarized app release **only if the PR has a label**: `release:patch`, `release:minor` or `release:major` (`.github/workflows/auto-release.yml`). Without a label nothing is released. To keep an issue open until the release ships, name it in the PR body on a line such as `Ships: #5, #6` — after the release succeeds those issues get a "Shipped in vX.Y.Z" comment and are closed. Pushing a `vX.Y.Z` tag by hand still works too.

GitHub Copilot CLI writes the release notes from the commits since the last release (`scripts/release-notes.sh`). It uses the token GitHub creates for each run, so there is no API key to renew, and usage counts against the repository owner's Copilot plan. If Copilot isn't available, the release goes out with a plain commit list instead.

## Requirements

- macOS 14 or later
- Apple Silicon (the bundled Node runtime is currently built for `darwin-arm64` only)

## Building from source

Run `vendor-audiobookshelf.sh` once to produce the bundled runtime, then build the Xcode project as normal. See comments in `vendor-audiobookshelf.sh` and `ServerProcessManager.swift` for details on the pinned versions and bundle layout.

## License

Audiobookshelf itself is licensed under GPL-3.0 — see the [upstream repo](https://github.com/advplyr/audiobookshelf) for its license terms. This wrapper's own code is GPL-3.0.
