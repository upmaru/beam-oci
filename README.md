# hako

[![Hex.pm](https://img.shields.io/hexpm/v/hako.svg)](https://hex.pm/packages/hako)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/hako)
[![CI](https://github.com/upmaru/hako/actions/workflows/ci.yml/badge.svg)](https://github.com/upmaru/hako/actions/workflows/ci.yml)
[![License](https://img.shields.io/hexpm/l/hako.svg)](https://github.com/upmaru/hako/blob/main/LICENSE)

Package any Elixir/BEAM Mix release into a **shell-less, non-root, `glibc` OCI container image** — with no Dockerfile, no Alpine/`musl`, no `/bin/sh`, and no `curl`.

```text
mix release (+ Hako.step/1)  ──▶  hako.lib.<system>.mkImage  ──▶  Non-root glibc OCI image
  writes releases/<vsn>/hako.json    layered via nix2container      boots BEAM directly via /bin/hako
```

## Why hako?

- **No Alpine / `musl` surprises** — Images use Nix `glibc` (with NSS DNS modules, CA certificates, and `tzdata`), so native NIFs and host libraries (such as NVIDIA/CUDA drivers) work without `musl` incompatibilities or surprise `apk` breakages.
- **Zero shell or package managers at runtime** — Mix's generated shell wrappers are disabled (`include_executables_for: []`) and replaced by `/bin/hako`, a tiny Rust PID 1 launcher (~650 KB) that boots `erlexec` directly, reaps zombies, forwards `SIGTERM`/`SIGINT` to BEAM, runs pre-start tasks (like Ecto migrations), and performs built-in HTTP/1.1 healthchecks.
- **Zero runtime Elixir overhead** — `:hako` is a `runtime: false` build-time release step. It never enters your production release's OTP application tree.
- **Fast layer caching, no Docker daemon** — `mkImage` separates the stable runtime layers (`glibc`, certs, `tzdata`, `/bin/hako`, `extraLibs`) from your application layer and pushes directly to any OCI registry via `copyTo`.

---

## Quick Start (3 Steps)

### Step 1: Add `:hako` to `mix.exs`

Add `{:hako, "~> 0.1", runtime: false}` to `deps` and hook `&Hako.step/1` into your release:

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
          healthcheck: [path: "/health", port: 4000],
          env: %{"PHX_SERVER" => "true"},
          strict_shellless: true
        ]
      ]
    ]
  end
end
```

When you run `MIX_ENV=prod mix release`, Mix assembles your normal OTP release (`.boot`, `sys.config`, `runtime.exs`, `vm.args`, ERTS, consolidated protocols) without shell scripts, and `Hako.step/1` writes `releases/<vsn>/hako.json`.

### Step 2: Add `flake.nix` to build the OCI image

Pin a tagged release of `hako` and pass your assembled Mix release into `hako.lib.<system>.mkImage`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    # Note: upmaru/hako uses SHA-256 Git commits, so pin the release tarball URL
    # (Nix locks its narHash reproducibly in flake.lock).
    hako.url = "https://github.com/upmaru/hako/archive/refs/tags/v0.1.0.tar.gz";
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
          # Derivation that builds your Linux Mix release (_build/prod/rel/my_app).
          # Replace this with your project's Mix release derivation (e.g. mixRelease).
          myAppRelease = pkgs.callPackage ./nix/release.nix { };
        in
        {
          image = hako.lib.${system}.mkImage {
            name = "ghcr.io/your-org/my-app";
            tag = "0.1.0";
            release = myAppRelease;
            releaseName = "my_app";
            extraLibs = [
              pkgs.openssl
              # Add any native libraries your NIFs need, e.g. pkgs.libsodium, pkgs.vips
            ];
            ports = [ 4000 ];
          };
        });
    };
}
```

> **Why build the release with Nix Erlang/OTP?**
> `mkImage` ships Nix's `glibc` under `/nix/store` (no `/lib64/ld-linux-*.so.*` FHS loader). Building your Mix release with Nix's Erlang/OTP (`pkgs.beamMinimal27Packages.erlang` and `elixir`, e.g. via `beamPackages.mixRelease` or inside `nix develop`) ensures `erlexec`, `beam.smp`, and any compiled NIFs link directly against that exact Nix `glibc` closure.
> If you pass a local prebuilt Nix-compiled release directory (such as `./_build/prod/rel/my_app`, which is typically `.gitignore`d), invoke Nix with `path:.` (e.g. `nix run path:.#image.copyToDockerDaemon`) so Nix reads untracked build artifacts.

### Step 3: Run, Healthcheck, and Push

**Test locally with Docker (works with a read-only root filesystem):**

```bash
# Load the image into your local Docker daemon
nix run .#image.copyToDockerDaemon

# Run your app (pre_start migrations run automatically before BEAM starts)
docker run --rm \
  --read-only \
  --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  -p 4000:4000 \
  -e DATABASE_URL="ecto://..." \
  -e SECRET_KEY_BASE="..." \
  ghcr.io/your-org/my-app:0.1.0
```

**Run a one-off Elixir task (`eval`) without `/bin/sh`:**

```bash
docker run --rm \
  -e DATABASE_URL="ecto://..." \
  ghcr.io/your-org/my-app:0.1.0 \
  eval "MyApp.Release.seed()"
```

**Healthcheck in Docker Compose or Kubernetes (no `curl` needed):**

```yaml
# Docker Compose
healthcheck:
  test: ["CMD", "/bin/hako", "healthcheck"]
  interval: 10s
  timeout: 3s
  retries: 3
```

```yaml
# Kubernetes livenessProbe / readinessProbe
readinessProbe:
  exec:
    command: ["/bin/hako", "healthcheck"]
  periodSeconds: 10
  timeoutSeconds: 3
```

**Push directly to a registry in CI (no Docker daemon required):**

```bash
# On x86_64-linux runner
nix run .#image.copyTo -- \
  --dest-creds "${REGISTRY_USER}:${REGISTRY_TOKEN}" \
  "docker://ghcr.io/your-org/my-app:0.1.0-amd64"

# On aarch64-linux runner
nix run .#image.copyTo -- \
  --dest-creds "${REGISTRY_USER}:${REGISTRY_TOKEN}" \
  "docker://ghcr.io/your-org/my-app:0.1.0-arm64"

# Publish a multi-arch manifest pointing to both images
docker buildx imagetools create \
  -t ghcr.io/your-org/my-app:0.1.0 \
  ghcr.io/your-org/my-app:0.1.0-amd64 \
  ghcr.io/your-org/my-app:0.1.0-arm64
```

---

## Common Patterns

### Phoenix + Ecto Migrations

Keep your standard `MyApp.Release` module (the same one generated by `mix phx.gen.release`):

```elixir
defmodule MyApp.Release do
  @app :my_app

  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end
end
```

Configure `pre_start: ["MyApp.Release.migrate()"]` in `mix.exs`. On container startup, `/bin/hako start` runs `MyApp.Release.migrate()` with `config/runtime.exs` loaded (`DATABASE_URL`, secrets, etc.). If migrations fail, `/bin/hako` exits immediately with the non-zero status code without starting the server.

### Image Variants Sharing Cached Layers

Need a staging or CI image with extra startup tasks? Override `cmd` in `mkImage` — all lower layers (`glibc`, certs, `/bin/hako`, `extraLibs`, and your app) stay 100% cache-identical:

```nix
image-ci = hako.lib.${system}.mkImage {
  name = "ghcr.io/your-org/my-app";
  tag = "ci";
  release = myAppRelease;
  releaseName = "my_app";
  extraLibs = [ pkgs.openssl ];
  cmd = [ "start" "--append-pre-start" "MyApp.Release.seed()" ];
};
```

---

## Configuration Reference

### `mix.exs` (`hako:` release options)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `pre_start` | `[String.t()]` | `[]` | Ordered Elixir expressions run sequentially via `start_clean` + `config/runtime.exs` before booting the server. Non-zero exit or `SIGTERM` aborts startup. |
| `healthcheck` | Keyword / Map | `[host: "127.0.0.1", port: 4000, path: "/", timeout_ms: 3000]` | Default HTTP/1.1 `GET` probe target for `/bin/hako healthcheck`. |
| `env` | `%{String.t() => String.t()}` | `%{}` | Default environment variables applied when unset in the container environment. |
| `strict_shellless` | `boolean()` | `false` | Fail `mix release` if `include_executables_for` is non-empty. |
| `strip_executables` | `boolean()` | `false` | Remove generated `bin/<app>` scripts when `include_executables_for` is non-empty. |

### `hako.lib.<system>.mkImage` Options

| Option | Default | Description |
| --- | --- | --- |
| `name` | *(required)* | OCI image name (e.g. `"ghcr.io/your-org/my-app"`). |
| `tag` | `"latest"` | OCI image tag. |
| `release` | *(required)* | Path or derivation containing the assembled Mix release. |
| `releaseName` | `null` | Sets `RELEASE_NAME` (when omitted, `/bin/hako` reads `hako.json`). |
| `releaseRoot` | `"/app"` | Container path where the Mix release is copied. |
| `releaseTmp` | `"/tmp/<releaseName>"` | Writable temp directory for `RELEASE_TMP`. |
| `extraLibs` | `[]` | Extra Nix library packages (e.g. `[ pkgs.libsodium pkgs.openssl ]`) layered cleanly and added to `LD_LIBRARY_PATH`. |
| `entrypoint` | `[ "/bin/hako" ]` | OCI `Entrypoint`. |
| `cmd` | `[ "start" ]` | OCI `Cmd`. |
| `ports` | `[ 4000 ]` | List of TCP port numbers exposed in OCI `ExposedPorts`. |
| `env` | `[]` | Extra environment variables as an attrset `{ KEY = "VAL"; }` or list `[ "KEY=VAL" ]`. |
| `user` / `group` | `"app"` / `"app"` | Non-root user/group names written to `/etc/passwd` and `/etc/group`. |
| `uid` / `gid` | `1001` / `1001` | Non-root numeric UID/GID (must be non-zero). |
| `workingDir` | `releaseRoot` | OCI `WorkingDir`. |
| `labels` | `{}` | Optional OCI `Labels` attrset. |

### `/bin/hako` CLI Reference

```text
hako [--release-root <PATH>] start [--pre-start <EXPR>]... [--append-pre-start <EXPR>]... [--skip-pre-start]
hako [--release-root <PATH>] eval <EXPR> [-- <ARGS>...]
hako [--release-root <PATH>] healthcheck [--host <HOST>] [--port <PORT>] [--path <PATH>] [--timeout-ms <MS>]
hako --version | --help
```

- **`start`**: Runs `pre_start` expressions sequentially, then boots BEAM via `erts-*/bin/erlexec` (preserving `config/runtime.exs`, `vm.args`, and Erlang distribution without `/bin/sh`). Acts as PID 1 to reap zombies (`SIGCHLD`) and forward `SIGTERM`/`SIGINT` to BEAM.
- **`eval <EXPR>`**: Runs a single Elixir expression via `start_clean` with `config/runtime.exs` loaded and exits with BEAM's exit code.
- **`healthcheck`**: Issues a bounded-timeout HTTP/1.1 `GET` over TCP (including bounded DNS lookup). Exits `0` for HTTP 2xx/3xx and non-zero for 4xx/5xx, timeouts, or connection errors.
  - Precedence: CLI flags → container env (`HAKO_HEALTHCHECK_*`, `PORT`) → `hako.json` `healthcheck` → built-in defaults (`127.0.0.1:4000/`, `3000ms`).

---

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
nix flake check path:. -L

# Live OCI container integration tests (dlopen, DNS, TLS, healthcheck, SIGTERM, --read-only)
nix run path:.#fixture-image.copyToDockerDaemon
./test/container_integration.sh hako-fixture:test
```
