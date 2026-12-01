> [!WARNING]
> **Kora Framework is in alpha and actively being developed.**
>
> This resource is a work in progress. Features may be incomplete or unstable,
> and APIs, configuration, and behavior may change. It is not ready for production use.
>
> **Help shape Kora:** try it out, share feedback, report bugs through this
> repository’s Issues, and contribute improvements through pull requests.

# kora_hud

The player HUD for the Kora framework: gauges, cash and bank, job and gang, voice indicator, status effects, a vehicle panel and minimap management.

## Features

- Radial gauges (health, armour, stamina, hunger, thirst, stress), optional dynamic mode, microphone pill and status effects.
- Vehicle panel with speed, fuel or EV charge (via `kora_fuel`), engine, headlights, seatbelt and race harness.
- Minimap visibility and shape management.
- `/ui` (or `/hudlayout`) layout editor: each player moves, resizes and hides HUD sections, saved client-side.
- No server scripts, database tables or items.

## Requirements

- `kora_theme`
- `kora_lib`
- `kora_core`
- `kora_fuel`

## Installation

1. Install with the [Kora installer](https://github.com/KoraFiveM/kora-installer) or the [txAdmin recipe](https://github.com/KoraFiveM/txAdminRecipe) (the normal path), or copy this folder into your `resources` directory.
2. Start the requirements first, then `kora_hud`.
3. Add `ensure kora_hud` to your `server.cfg` if you are not using the installer.

## Configuration

Settings live in `config.lua` (`Config.hud`, `Config.voice`, ...). See [docs/configuration.md](.workspace/docs/configuration.md).

`/cash` and `/bank` show the balances.

Full documentation: [.workspace/docs/](.workspace/docs/index.md).

## Compatibility

Display-only handlers for the stock `qb-hud` `hud:client:*` events keep legacy scripts working; `kora_hud` `provide`s `qb-hud`. See [docs/api/compat.md](.workspace/docs/api/compat.md).

## Licence

GPL-3.0, see [LICENSE](LICENSE).
