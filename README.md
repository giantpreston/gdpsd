# GDPSD

[![Watch the trailer](https://img.shields.io/badge/Watch_the_trailer-YouTube-red?logo=youtube&logoColor=white)](https://www.youtube.com/watch?v=2F5ZYpTTSGM)
[![D](https://img.shields.io/badge/D-DMD%2FDBB-CC342D?logo=d&logoColor=white)](https://dlang.org/)

GDPSD is a complete Geometry Dash private server backend written in D. It includes account handling, level and score APIs, social features, custom songs, rewards, dashboard moderation tools, and a plugin system so the server can be extended without editing the core codebase.

> [!NOTE]
> GDPSD only supports the latest Geometry Dash version (2.209 as of right now). Any older version will have support immediately dropped if a newer one comes out, so don't expect **ANY** backwards compatibility with older versions! 2.209 is mostly done, only missing Mod Queue, online Death Markers and Custom Platformer Controls.

> [!NOTE]
> If you want your plugin featured in the README, please shoot me a message on Discord (@giantpreston)! Helpful add-ons will get the attention they deserve.

![GDPSD Dashboard](docs/demopic.png)

> [!TIP]
> Most things are on the Dashboard! If you need to manage something as a moderator, go there first!

## Documentation

- The GDPSD Documentation is now also available at the [GitHub Wiki](https://github.com/giantpreston/GDPSD/wiki) page!

## Useful Plugins (add-ons)
- [[ndrnmnk/GDPSD-compat](https://github.com/ndrnmnk/gdpsnode-compat)]: "A plugin for gdpsnode to let it work with old versions of Geometry Dash"

## Quick start

Requirements:

- DMD and Dub
- A Linux, macOS, or Windows machine capable of running a local Vibe.D service
- Node.js is optional and is used only for compatibility with existing JavaScript plugins.

Run the server:

```sh
cp .env.example .env
dub build --compiler=dmd
dub run --compiler=dmd
```

Then open the dashboard in a browser:

```text
http://localhost:10000/dashboard/
```

The default port is 10000. You can override it in the environment via `.env` or in the config object.

## Build scripts

The scripts build x86_64 releases into `build/<target>/`, leaving any executable in the repository root untouched. DUB downloads missing project dependencies automatically.

Windows PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -Target native
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -Target linux-x86_64
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -Target windows-x86_64
```

Linux:

```sh
bash scripts/build.sh --target native
bash scripts/build.sh --target linux-x86_64
bash scripts/build.sh --target windows-x86_64
```

`native` selects the host OS. Native builds use DMD when available, otherwise LDC2. Cross-compilation requires LDC2, a target C compiler, and a target sysroot containing compatible SQLite, OpenSSL, and zlib libraries. Set `LDC_CC` and `LDC_SYSROOT`; optionally set `LDC2` and `LDC_TARGET_TRIPLE` to select the compiler executable or target triple. Windows-to-Linux builds require a manually configured Linux sysroot; the script does not provide one.

Cross profiles use Vibe's portable `select` event loop so DUB can resolve them on either host OS; native builds use the host's default event loop.

Toolchain installation is opt-in: use `-InstallToolchain` on Windows or `--install-toolchain` on Linux. The scripts ask before installing. Windows installation can install LDC2; Linux installation uses apt, dnf, or pacman for DUB, LDC2, and (for Windows cross-builds) MinGW. The target sysroot and its development libraries must still be configured separately.

## How GDPSD is structured

- `source/runtime/app.d` starts the server and boots the backend.
- `source/endpoints/` contains D Geometry Dash-compatible request handlers.
- `dashboard/` contains the admin dashboard front-end and logic.
- `source/runtime/database.d` manages the SQLite schema and database operations.
- `source/runtime/hooks.d` provides the plugin and hook system.
- `plugins/` is where JavaScript extension modules are auto-loaded.
- `songs/` stores custom music files.
- `levels/` stores metadata and local content data.

## Core features

- Geometry Dash account creation, login, and profile management
- Level upload/download endpoints and metadata handling
- Social endpoints for friends and messages
- Scores and leaderboards
- Rewards, quests, and chest logic
- Admin dashboard for moderation and management
- Plugin system for custom game logic and APIs
- SQLite database with automatic initialization

## Upload diagnostics

Level and list upload failures are logged to stderr with the `[level-upload]` or `[list-upload]` prefix and a stage/reason, while the game-facing response remains unchanged. Logs avoid credentials, seed values, and submitted content.

## Default dashboard login

The dashboard supports normal in-game moderator credentials by validating username + password against the stored account `gjp2` data. This means you can log in with a regular server account instead of keeping a separate dashboard-only password.

Legacy environment values are still supported, but the account-based login is the recommended path.

## Environment configuration

The main environment template is `.env.example`. It contains the server and dashboard settings used during startup.

Common examples:

```env
DASHBOARD_PATH=/dashboard
DASHBOARD_SECURE_COOKIES=0
TRUST_PROXY_HOPS=0
PORT=10000
ENABLE_PLUGINS=1
PLUGINS_DIR=plugins
```

## Running in development

```sh
dub build --compiler=dmd --build-mode=singleFile
dub run --compiler=dmd
```

## Note
GDPSD has its own versioning system so you can know if you're behind on the latest builds, features or bug patches.

Its versioning system is close to RobTop's, versions are incremented usually +0.1 for each patch or major version.
For example, if you see a jump from 1.9R to 2.0R, this doesn't mean it's a major version, it could simply be a minor patch, or even just a version bump.

Be mindful of that, and only update if the update is truly important or a feature addition you value, not every X.0 jump is important.

## Plugin ecosystem

The project includes a hook and plugin framework that allows you to:

- register lifecycle hooks
- add middleware
- mount custom endpoints
- add dashboard routes
- integrate with server startup and request flow

See [docs/PLUGIN_DEVELOPMENT.md](docs/PLUGIN_DEVELOPMENT.md) for full examples and API details.

## Contributing

Pull requests are welcome. Please read the contribution guide before opening a PR or starting a larger change.

See [docs/CONTRIBUTING.md](docs/CONTRIBUTING.md).

## License

Open-source as all things should be, [MIT Licensed](LICENSE).

Not affiliated with, endorsed, or approved by RobTop Games AB. Purchase Geometry Dash through the official stores.
