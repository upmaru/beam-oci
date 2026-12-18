# Proposal

## Why

Hako's PID 1 supervisor, bounded-timeout HTTP healthcheck, and layered `nix2container` `glibc` OCI builder are already ~90% language-agnostic, yet `/bin/hako` currently only boots Elixir Mix releases (`releases/start_erl.data` + `releases/<vsn>/hako.json`) and `mkImage` assumes a Mix release directory. Extending Hako with a generic `exec` runtime mode and a clean JSON-only `hako.json` manifest (reusing `serde_json` with zero extra parser bloat) lets teams package any Linux binary or runtime (Rust, Go, Zig, C/C++, Python, Node/Bun, JVM) onto the exact same shell-less, non-root `glibc` OCI foundation without passing verbose CLI flags.

## What Changes

- **Unified JSON-only configuration (`hako.json`, zero extra parser dependencies):**
  - Extend `/bin/hako` to load `hako.json` from `--config <PATH>` / `HAKO_CONFIG`, Elixir's existing `releases/<vsn>/hako.json` (unchanged for backwards compatibility), or `<app_root>/hako.json` (e.g. `/app/hako.json`).
  - Support `runtime: "exec"` (explicit argv `command`, sequential argv `pre_start` tasks, optional `workdir`, `healthcheck`, and `env` defaults) alongside existing `runtime: "beam"` Mix release boot under `schema_version: 1`, using the existing `serde_json` parser with no YAML/TOML dependency bloat.
  - Add `/bin/hako validate [--config <PATH>]` so Nix image builds and CI fail fast on malformed or invalid `hako.json` files before producing a broken container image.
- **Generic PID 1 execution in `/bin/hako`:**
  - In `hako start` with `runtime: "exec"`, execute configured `pre_start` argv commands sequentially via direct `execve` (no `/bin/sh`), aborting startup on non-zero exit or `SIGTERM`/`SIGINT`, then spawn and supervise `command` as PID 1 with zombie reaping, signal forwarding, and exit-code propagation.
  - Add `hako run [--config <PATH>] [--workdir <DIR>] -- <BIN> [ARGS...]` for ad-hoc PID 1 supervision of any binary without a config file.
  - Reuse the existing `/bin/hako healthcheck` probe (CLI > container env > config `env` > config `healthcheck` > defaults) for both `beam` and `exec` runtimes.
- **Language-agnostic OCI image assembly in `lib.<system>.mkImage`:**
  - Keep `mkImage { release = ...; }` 100% backwards-compatible for Elixir Mix releases.
  - Allow callers to package arbitrary binaries/apps by passing `app` and/or `packages` with either a checked-in `config = ./hako.json;` file or inline Nix attributes (`command`, `preStart`, `healthcheck`, `workdir`, `manifestEnv`, serialized to `/app/hako.json` via `builtins.toJSON`, while `env` keeps setting OCI container `Config.Env`), validating the manifest at Nix build time via `/bin/hako validate`.
  - Share the exact same cached lower runtime layers (`glibc` + NSS DNS, `libstdc++`, `cacert`, `tzdata`, `/bin/hako`, `extraLibs`) between BEAM and generic `exec` images.
- **End-to-end verification and multi-language consumer documentation:**
  - Add a non-Elixir fixture binary (HTTP server + pre-start command packaged with `mkImage` and `hako.json`) tested in `nix flake check` and live Docker container integration tests on `x86_64-linux` and `aarch64-linux`.
  - Document concrete usage instructions in `README.md` for other languages and binaries (Rust, Go, Python, Node/Bun, and generic Linux binaries) alongside Elixir/BEAM.

**Current state vs. proposed work:**
- Current state (`v0.1.0`): `:hako` Hex package, `/bin/hako` BEAM-only launcher (`releases/start_erl.data` + `releases/<vsn>/hako.json`), `lib.<system>.mkImage` for Mix releases, Elixir fixture app, and green multi-arch CI on `x86_64-linux` and `aarch64-linux`.
- Proposed work (`v0.2.0` candidate): Generic `exec` `hako.json` schema + discovery + `validate` + `run` subcommands in `launcher/` (zero new Cargo crates), generic `mkImage` support in `lib/mk-image.nix`, non-Elixir fixture + container integration tests, and multi-language usage guides in `README.md`.

**Non-goals:**
- Changing or breaking Elixir's `:hako` Hex package (`Hako.step/1`), `releases/<vsn>/hako.json` (`schema_version: 1`), or `mkImage { release = ...; }` behavior.
- Adding YAML/TOML parsers or other configuration format dependencies to `/bin/hako` (JSON via `serde_json` stays the single runtime format; Nix users can declare config as native Nix attributes).
- Adding shell interpolation, `/bin/sh` execution, or shell-string parsing for `exec` commands (`command` and `pre_start` entries are explicit argv arrays).
- Turning `hako` into a polyglot build system (compilers/package managers for Rust, Go, Python, Node, etc. remain in the consuming repository's Nix flake or build pipeline).
- Multi-process orchestration / process-compose supervision (Hako remains a single primary process PID 1 supervisor with sequential `pre_start` tasks).

## Capabilities

### New Capabilities

- `declarative-config`: JSON-only `hako.json` configuration discovery (`--config` / `HAKO_CONFIG`, `releases/<vsn>/hako.json`, `<app_root>/hako.json`), strict schema validation (`hako validate`), and unified `beam` / `exec` manifest contract with zero extra parser dependencies.

### Modified Capabilities

- `hako-launcher`: Add `runtime: "exec"` support to `hako start`, ad-hoc `hako run -- <bin> [args...]`, config validation (`hako validate`), and `hako.json` discovery for `start` and `healthcheck` without requiring an Elixir Mix release layout.
- `nix-oci-builder`: Extend `lib.<system>.mkImage` to package non-Elixir binaries/applications via `app`/`packages` + `config` (`hako.json`) or inline `command`/`preStart`/`healthcheck` attributes with build-time validation while preserving full BEAM `release` backwards compatibility and base-layer sharing.

## Impact

- **Rust launcher (`launcher/`):** Zero new Cargo dependencies (keeps existing `libc`, `serde`, `serde_json`); extend `src/manifest.rs` for `runtime: "beam" | "exec"` and config discovery, add `src/exec.rs`, extend CLI in `src/main.rs` (`--config`, `run`, `validate`, `exec` mode in `start` and `healthcheck`), and add unit + integration tests.
- **Nix OCI builder (`lib/mk-image.nix`, `flake.nix`):** Support non-BEAM `app`/`packages`/`config`/`command`/`preStart`/`healthcheck`/`workdir` inputs in `mkImage` with build-time `/bin/hako validate`, and add a non-Elixir fixture package/image + audit checks in `flake.nix`.
- **CI & Docs (`test/`, `.github/workflows/ci.yml`, `README.md`):** Run live container integration tests for the generic `exec` OCI image on both `x86_64-linux` and `aarch64-linux`; add clear `README.md` guides for Rust, Go, Python, Node/Bun, and generic binaries.
- **Elixir Hex package (`lib/hako*.ex`, `mix.exs`):** No breaking changes; `:hako` remains zero-runtime-footprint and fully compatible.
