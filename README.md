# hako

Shell-less `glibc` OCI image builder, Mix release hook (`:hako` on Hex), and Rust PID 1 launcher (`/bin/hako`) for Elixir/BEAM releases packaged with Nix.

## Why hako?

- **No Alpine / `musl` breakage** — Runtime images link against Nix `glibc` (with NSS DNS libraries, CA certificates, and tzdata) so host drivers (such as NVIDIA/CUDA) and native NIF libraries work reliably.
- **No `/bin/sh`, `apk`, `apt`, or `curl`** — `mix release` shell scripts are disabled (`include_executables_for: []`) and replaced by `/bin/hako`, a tiny Rust PID 1 launcher with built-in pre-start task execution, `eval`, and HTTP/1.1 healthchecks.
- **Cacheable layered OCI images without a Docker daemon** — `lib.<system>.mkImage` builds separated `nix2container` layers (`glibc`/certs/tzdata base, `/bin/hako`, `extraLibs`, and the application release) and exposes `copyTo` for direct registry pushes.

## Components

- **`{:hako, "~> 0.1", runtime: false}` (Hex package)** — Hooks into `mix release` via `steps: [:assemble, &Hako.step/1]`, validates `hako:` release options in `mix.exs`, and writes `releases/<vsn>/hako.json` (`schema_version: 1`) with zero runtime OTP footprint.
- **`packages.<system>.launcher` (`/bin/hako`)** — Dynamically linked against Nix `glibc` for `x86_64-linux` and `aarch64-linux`. Boots Elixir Mix releases directly via `erts-*/bin/erlexec` (preserving `config/runtime.exs` and `vm.args`), reaps zombies (`SIGCHLD`), forwards `SIGTERM`/`SIGINT` to BEAM, runs sequential `pre_start` tasks, and executes TCP HTTP/1.1 healthchecks.
- **`lib.<system>.mkImage`** — Reusable `nix2container` OCI builder packaging any Mix release, `/bin/hako`, `glibc`, `cacert`, `tzdata`, `extraLibs`, non-root user (`1001:1001`), and writable `/tmp`.

---

## Consumer Guide

### 1. Configure `:hako` in `mix.exs`

Add `:hako` with `runtime: false` and hook `&Hako.step/1` into your Mix release:

```elixir
defmodule MyApp.MixProject do
  use Mix.Project

  def project do
    [
      app: :my_app,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps(),
      releases: releases()
    ]
  end

  defp deps do
    [
      {:hako, "~> 0.1", runtime: false}
    ]
  end

  defp releases do
    [
      my_app: [
        include_executables_for: [],
        steps: [:assemble, &Hako.step/1],
        hako: [
          pre_start: ["MyApp.Release.migrate()"],
          healthcheck: [
            host: "127.0.0.1",
            port: 4000,
            path: "/health",
            timeout_ms: 3000
          ],
          env: %{
            "PHX_SERVER" => "true"
          },
          strict_shellless: true
        ]
      ]
    ]
  end
end
```

Supported `hako:` options:

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `pre_start` | `[String.t()]` | `[]` | Ordered Elixir expressions run via `start_clean` + `config/runtime.exs` before booting the release. Any non-zero exit aborts boot. |
| `healthcheck` | Keyword / Map | `[host: "127.0.0.1", port: 4000, path: "/", timeout_ms: 3000]` | Default HTTP/1.1 `GET` target for `/bin/hako healthcheck`. |
| `env` | `%{String.t() => String.t()}` | `%{}` | Default environment variables applied when unset in the container environment. |
| `strict_shellless` | `boolean()` | `false` | Fail `mix release` if `include_executables_for` is non-empty. |
| `strip_executables` | `boolean()` | `false` | Remove generated `bin/<app>` scripts when `include_executables_for` is non-empty. |

Running `MIX_ENV=prod mix release` writes `releases/<vsn>/hako.json` alongside Mix's standard `.boot`, `sys.config`, `vm.args`, `runtime.exs`, ERTS, and consolidated protocols, while excluding `:hako` from the runtime release.

### 2. Build a layered OCI image in `flake.nix`

Pin a tagged release of `upmaru/hako` in your application's `flake.nix` (`flake.lock`) and call `hako.lib.<system>.mkImage`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    hako.url = "github:upmaru/hako/v0.1.0";
  };

  outputs = { self, nixpkgs, hako }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f {
        inherit system;
        pkgs = import nixpkgs { inherit system; };
      });
    in
    {
      packages = forAllSystems ({ system, pkgs }:
        let
          # Your derivation producing the assembled Mix release directory
          # (e.g., _build/prod/rel/my_app built with `steps: [:assemble, &Hako.step/1]`).
          myAppRelease = pkgs.callPackage ./nix/release.nix { };
        in
        {
          image = hako.lib.${system}.mkImage {
            name = "ghcr.io/your-org/my-app";
            tag = "0.1.0-${system}";
            release = myAppRelease;
            releaseName = "my_app";
            extraLibs = [
              pkgs.libsodium
              pkgs.openssl
            ];
            ports = [ 4000 ];
            env = {
              PHX_SERVER = "true";
            };
          };

          # Variant overriding Cmd (reuses all lower base/launcher/extraLibs layers)
          image-ci = hako.lib.${system}.mkImage {
            name = "ghcr.io/your-org/my-app";
            tag = "ci-${system}";
            release = myAppRelease;
            releaseName = "my_app";
            extraLibs = [
              pkgs.libsodium
              pkgs.openssl
            ];
            ports = [ 4000 ];
            cmd = [
              "start"
              "--append-pre-start"
              "MyApp.Release.seed()"
            ];
          };
        });
    };
}
```

Key `mkImage` arguments:

- `name` (required), `tag` (default `"latest"`), `release` (required Mix release path/derivation)
- `releaseName` (optional; `/bin/hako` reads `hako.json` when omitted), `releaseRoot` (default `"/app"`), `releaseTmp` (default `"/tmp/<releaseName>"`)
- `extraLibs` (default `[]`) — Nix packages whose shared libraries (`lib.getLib`) are layered cleanly and exposed on `LD_LIBRARY_PATH`
- `entrypoint` (default `[ "/bin/hako" ]`), `cmd` (default `[ "start" ]`)
- `ports` (default `[ 4000 ]`), `env` (list of `"K=V"` strings or attrset `{ K = "V"; }`)
- `user` / `group` (default `"app"`), `uid` / `gid` (default `1001`, non-root required), `workingDir` (default `releaseRoot`), `labels` (default `{}`)

### 3. Push without a Docker daemon & merge multi-arch manifests

Images returned by `mkImage` expose `nix2container`'s `copyTo` and `copyToDockerDaemon` runners. On each native runner (`x86_64-linux` and `aarch64-linux`), push the architecture-specific image directly to your OCI registry with zero Docker daemon:

```bash
# On x86_64-linux runner:
nix run .#image.copyTo -- \
  --dest-creds "${REGISTRY_USER}:${REGISTRY_TOKEN}" \
  "docker://ghcr.io/your-org/my-app:0.1.0-amd64"

# On aarch64-linux runner:
nix run .#image.copyTo -- \
  --dest-creds "${REGISTRY_USER}:${REGISTRY_TOKEN}" \
  "docker://ghcr.io/your-org/my-app:0.1.0-arm64"
```

Then publish a multi-arch OCI manifest index pointing at both digests:

```bash
docker buildx imagetools create \
  -t ghcr.io/your-org/my-app:0.1.0 \
  ghcr.io/your-org/my-app:0.1.0-amd64 \
  ghcr.io/your-org/my-app:0.1.0-arm64
```

For local testing against Docker Desktop or OrbStack:

```bash
nix run .#image.copyToDockerDaemon
docker run --rm --read-only --tmpfs /tmp:rw,nosuid,nodev,mode=1777 -p 4000:4000 ghcr.io/your-org/my-app:0.1.0-arm64
```

---

## `/bin/hako` CLI Reference

```text
hako [--release-root <PATH>] start [--pre-start <EXPR>]... [--append-pre-start <EXPR>]... [--skip-pre-start]
hako [--release-root <PATH>] eval <EXPR> [-- <ARGS>...]
hako [--release-root <PATH>] healthcheck [--host <HOST>] [--port <PORT>] [--path <PATH>] [--timeout-ms <MS>]
hako --version | --help
```

- **`start`**: Runs `pre_start` tasks sequentially (from CLI `--pre-start` override or `hako.json`, plus any `--append-pre-start`), aborting with the failing task's exit code on error. Then boots the Mix release directly via `erts-*/bin/erlexec`, acting as PID 1 to reap orphaned child processes and forward `SIGTERM`/`SIGINT` to BEAM.
- **`eval <EXPR>`**: Runs a one-off Elixir expression via `start_clean` with `config/runtime.exs` loaded and exits with BEAM's exit code.
- **`healthcheck`**: Sends an HTTP/1.1 `GET` over TCP with bounded timeout; exits `0` on HTTP 2xx/3xx and non-zero on 4xx/5xx, timeout, or connection error. Precedence: CLI flags > environment (`HAKO_HEALTHCHECK_HOST`, `HAKO_HEALTHCHECK_PORT`, `PORT`, `HAKO_HEALTHCHECK_PATH`, `HAKO_HEALTHCHECK_TIMEOUT_MS`) > `hako.json` > defaults (`127.0.0.1:4000/`, `3000ms`).

## Development & Verification

```bash
# Elixir package tests, formatting, docs, and Hex build
mix format --check-formatted
mix test
mix hex.build
mix docs --warnings-as-errors

# Rust PID 1 launcher unit + real Elixir Mix release integration tests
HAKO_REQUIRE_MIX_TESTS=1 cargo test --manifest-path launcher/Cargo.toml

# Nix flake checks (glibc-only ldd check + shell-less OCI layer/config audit)
nix flake check -L

# Live OCI container integration tests
nix run .#fixture-image.copyToDockerDaemon
./test/container_integration.sh hako-fixture:test
```
