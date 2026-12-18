# Spec Delta

## ADDED Requirements

### Requirement: Generic binary and non-Elixir OCI image assembly in `mkImage`

`lib.<system>.mkImage` SHALL support packaging non-Elixir applications and compiled binaries when called without `release` by accepting `app` (root directory copied into `appRoot`, default `/app`) and/or `packages` (Nix derivations whose store closures are layered cleanly) together with either a checked-in `config` (`hako.json` file path) or inline Nix attributes (`command`, `preStart`, `healthcheck`, `workdir`, `manifestEnv`, while `env` continues setting OCI container `Config.Env`). `mkImage` SHALL validate the resulting `/app/hako.json` at Nix build time via `/bin/hako validate` and SHALL reuse the exact same lower `glibc`/certs/`tzdata`/`/bin/hako`/`extraLibs` layers as BEAM images.

#### Scenario: Build a shell-less `glibc` image for a non-Elixir binary using inline Nix attributes

- **WHEN** a consuming flake calls `mkImage` with `packages = [ myRustBin ];`, `command = [ "${myRustBin}/bin/server" ];`, `preStart = [ [ "${myRustBin}/bin/migrate" ] ];`, and `healthcheck = { path = "/health"; port = 8080; };`
- **THEN** `mkImage` generates `/app/hako.json`, validates it with `/bin/hako validate` during the Nix build, and produces a non-root shell-less OCI image with zero `/bin/sh`, `apk`, `apt`, `curl`, `musl`, or `nix` files

#### Scenario: Build a shell-less image using a checked-in `hako.json`

- **WHEN** a consuming flake calls `mkImage` with `app = ./dist;` and `config = ./hako.json;`
- **THEN** `mkImage` copies `hako.json` into `/app/hako.json`, validates it at build time, and rejects malformed manifests before image output

#### Scenario: BEAM and generic `exec` images share identical lower runtime layers

- **WHEN** an Elixir `release` image and a generic `exec` image are built with the same `extraLibs` on the same `<system>`
- **THEN** the base runtime layer (`glibc`, certs, `tzdata`, rootfs) and `/bin/hako` launcher layer share identical OCI layer digests

## MODIFIED Requirements

### Requirement: Configurable entrypoint, command overrides, and environment

`mkImage` SHALL configure the OCI `Entrypoint` to `["/bin/hako"]` with default `Cmd` `["start"]` (or caller-provided overrides), exposed ports, `WorkingDir`, non-root `User` (`uid:gid`), and caller-supplied environment variables while setting defaults for `SSL_CERT_FILE` and `TZDIR` (plus `RELEASE_ROOT`, `RELEASE_NAME`, and `RELEASE_TMP` when building a BEAM `release` image).

#### Scenario: Rely on `hako.json` defaults or override via `mkImage`

- **WHEN** a caller builds a production image using `hako.json` defaults and a CI variant overriding `cmd`
- **THEN** both images share the same lower runtime layers while executing their respective boot steps through `/bin/hako`
