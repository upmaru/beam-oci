# Proposal

## Why

Elixir/BEAM applications packaged in Alpine containers suffer from two recurring problems: upstream `apk` package bumps break pinned Elixir/OTP CI and Docker builds overnight, and Alpine’s `musl` libc breaks compatibility with `glibc`-linked host libraries (such as NVIDIA/CUDA drivers) and native prebuilt extensions while still shipping `/bin/sh`, `apk`, and `curl` in the runtime image. Meanwhile, standard `mix release` scripts (`bin/<app>`, `erts-*/bin/erl`) require `/bin/sh`, preventing teams from dropping a Mix release directly into a shell-less image.

## What Changes

- Create a generic, minimal Rust PID 1 launcher (`beam-launcher`, dynamically linked against Nix `glibc`) that:
  - Boots any Elixir Mix release directly through `erts-*/bin/erlexec` without `/bin/sh`, preserving `config/runtime.exs` (`Config.Provider`), `vm.args`, and release environment variables.
  - Acts as a proper PID 1 init process (reaping zombie processes and forwarding `SIGTERM`/`SIGINT` to BEAM for graceful shutdown).
  - Runs ordered pre-start release tasks (such as database migrations) before starting the main release, failing fast on non-zero exit.
  - Provides built-in `eval` and HTTP `healthcheck` subcommands so runtime images need neither `/bin/sh` nor `curl`.
- Create a reusable Nix Flake OCI builder (`lib.<system>.mkBeamImage` using `nix2container`) for `x86_64-linux` and `aarch64-linux` that:
  - Packages a compiled Elixir Mix release, `beam-launcher`, exact Nix `glibc` + runtime shared-library closures (plus caller-supplied `extraLibs` such as `libsodium` or `openssl`), `cacert`, `tzdata`, non-root user/group entries, and writable temp directories into a shell-less layered OCI image.
  - Separates stable runtime base layers from the application release layer and supports direct daemonless registry push via `copyTo` (`skopeo`).
  - Ships via versioned Git tags pinned in consuming repositories’ `flake.lock`, with CI building and caching `packages.<system>.launcher` natively on `x86_64-linux` and `aarch64-linux`.

**Current state vs. remaining work:**
- Current state: Repository contains only `LICENSE`, `README.md`, `AGENTS.md`, and OpenSpec scaffolding. No flake, Rust launcher, builder library, or CI workflow exists yet.
- Remaining work: Rust PID 1 launcher implementation and tests, Nix flake + `mkBeamImage` builder, fixture Elixir Mix release end-to-end container verification (boot, `runtime.exs`, `pre-start`, `SIGTERM`, `healthcheck`, no `/bin/sh`), and GitHub Actions CI for `x86_64-linux` and `aarch64-linux`.

**Non-goals:**
- Static `musl` builds or Alpine base images.
- Embedding an interactive shell, `curl`, package manager, or Nix daemon inside runtime images.
- Application-specific logic, migrations, or secrets inside `beam-oci` (owned by each consuming Elixir repository).
- Host-level eBPF monitoring or container orchestration (owned by the host runtime).
- Shipping a separate Hex package, crate, or Docker Hub base image (distribution is via Nix Flake tags and Nix binary caches).

## Capabilities

### New Capabilities

- `beam-launcher`: Shell-less Rust PID 1 launcher that boots any Elixir Mix release directly via `erlexec`, runs ordered pre-start tasks, handles signals and zombie reaping, and executes built-in HTTP healthchecks.
- `nix-oci-builder`: Reusable `nix2container`-based Nix Flake library (`mkBeamImage`) producing layered, non-root, shell-less `glibc` OCI images for `x86_64-linux` and `aarch64-linux` BEAM releases.

### Modified Capabilities

None. This is the initial specification for `upmaru/beam-oci`.

## Impact

- **Repository (`upmaru/beam-oci`):** `flake.nix`, `flake.lock`, `launcher/` (Rust crate), `lib/mk-beam-image.nix`, fixture Mix release integration test suite, and `.github/workflows/ci.yml` targeting native `x86_64-linux` and `aarch64-linux` runners.
- **Consuming Elixir applications:** Adopt `beam-oci` as a pinned flake input (`github:upmaru/beam-oci/<tag>`) and pass their compiled Mix release, `releaseName`, `extraLibs`, and optional `preStart` MFAs into `mkBeamImage`.
