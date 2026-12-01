# kora_hud agent guide

`kora_hud` is the Kora player HUD: a client-only resource that renders gauges, money, job/gang, status effects, a vehicle panel and a managed minimap in its own NUI page, with a per-player layout editor (`/ui`). Layout: `fxmanifest.lua`, `config.lua`, `shared/bridge.lua` (adapter contract), `client/` (`hud.lua` orchestrator and only NUI sender, `uiregistry.lua`, `minimap.lua`, `vehicle.lua`, `voice.lua`, `stress.lua`, `seatbelt_sound.lua`, `compat.lua`, `bridge/kora_core.lua`, `bridge/stub.lua`), `client/fft_hooks.lua` (optional test hooks), `web/` (React NUI source; `web/build` is committed), `stream/` (square minimap mask), `.workspace/tools/`, `.workspace/test/smoke/` (offline Lua regression) and `.workspace/qa/` (kora_qa feature files). There is no server script and no database use.

## Documentation

User-facing documentation lives in `.workspace/docs/` (Markdown, published via the Kora Docusaurus site, kora_docs_next). Read `.workspace/docs/index.md` first; it has a documentation map. Layout: `.workspace/docs/index.md` (overview and map), `.workspace/docs/installation.md` (dependencies, start order, manifest), `.workspace/docs/how-to-use.md` (NUI data channels, `Config` tables, integration examples), `.workspace/docs/commands.md` (commands and key bindings), `.workspace/docs/api/` (one page per module: visibility, layout, ui-registry, minimap, compat, voice-integration, stress; `api/index.md` also lists every export), and topic pages (`configuration.md`, `events.md`, `ui.md`, `ui-editor.md`, `bridge.md`, `troubleshooting.md`).

When you add, change, or remove a feature, config option, command, export, event, item, permission, or database table/column, update the matching page in `.workspace/docs/` in the same change. Keep docs accurate to the code; do not document behaviour that does not exist.

Feature and behaviour changes must update the matching docs in the same change.

Docs rules: plain Markdown with `title`/`sidebar_position` front matter (no `id`/`slug`), relative links only between docs pages, assets inside `.workspace/docs/`, fenced code blocks with a language, and no raw `<`, `>`, `{`, `}` outside code (pages are parsed as MDX). The release version comes from `fxmanifest.lua`'s `version` field.

## Shared contribution standards

Read [CONTRIBUTING.md](.github/CONTRIBUTING.md) before editing. Humans and agents follow
the same Kora standards and self-contained local Lua checks. Preserve the domain
constraints above and in module guides; record policy conflicts explicitly.

Copyright © 2026 Kora Framework (new contribution guidance).

Release notes live in `.workspace/patchnotes.md` and `.workspace/CHANGELOG.md`. The version check is `server/kora_versioncheck.lua`; optional FFT hooks are `client/fft_hooks.lua` and `server/fft_hooks_server.lua`.
