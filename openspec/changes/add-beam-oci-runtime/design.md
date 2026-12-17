# Design

## Context

See `proposal.md` for motivation and scope. Standard Elixir `mix release` output places POSIX shell scripts at `bin/<app>` and `erts-*/bin/erl` that compute environment variables (`ROOTDIR`, `BINDIR`, `RELEASE_ROOT`, `RELEASE_VSN`, `RELEASE_TMP`) and invoke `erts-*/bin/erlexec`. Removing Alpine (`musl`), `/bin/sh`, `apk`, and `curl` while keeping `glibc` compatibility for host GPU drivers and native libraries requires replacing that shell bootstrap with a minimal native PID 1 launcher and assembling the container from Nix’s `glibc` closure.

## Goals / Non-Goals

**Goals:**
- Provide one tiny, zero-bloat Rust PID 1 launcher (`beam-launcher`) linked dynamically against Nix’s `glibc` (already present in every BEAM closure).
- Replicate Mix release `start` and `eval` boot semantics accurately — including `config/runtime.exs` via `Config.Provider` — directly through `erts-*/bin/erlexec` without `/bin/sh`.
- Export a simple, composable `lib.<system>.mkBeamImage` helper backed by `nix2container` for `x86_64-linux` and `aarch64-linux`.
- Keep `beam-oci` completely generic to any Elixir Mix release and distributable via Git tags (`flake.lock`) plus Nix binary caches.

**Non-Goals:**
- Static `musl` compilation or supporting non-Linux container targets.
- Building application Mix dependencies inside `beam-oci` (consumers can pass either a pure `beamPackages.mixRelease` derivation or a release directory built inside their pinned `nix develop` shell).
- Providing interactive remote shell tooling (`remote_console`) inside the shell-less image (operators use external telemetry or dedicated debug sidecars if needed).

## Decisions

### 1. Rust dynamically linked against Nix `glibc` for `beam-launcher`
- **Choice:** Implement `launcher/` in Rust using `std` plus minimal `libc` FFI (for `sigaction`, `waitpid`, `kill`, and `setpgid`), built with `pkgs.rustPlatform.buildRustPackage` against Nix’s standard `glibc` (`opt-level = "z"`, `lto = true`, `codegen-units = 1`, `panic = "abort"`, `strip = true`).
- **Why:**
  - `glibc` is already required by BEAM/ERTS and native libraries (`libsodium`, `openssl`, NVIDIA/CUDA libs); dynamically linking `beam-launcher` against that exact Nix `glibc` adds zero extra libc bytes (~300–600 KB binary) and avoids `musl` compatibility issues.
  - Rust’s stable 1.x stdlib avoids pre-1.0 compiler/stdlib churn across `nixpkgs` upgrades in a shared infrastructure flake.
  - `std::net::TcpStream` gives a clean, zero-extra-crate HTTP/1.1 `healthcheck` subcommand with bounded read/write timeouts.
- **Alternatives considered:**
  - *Zig:* Produces slightly smaller binaries (~100–200 KB) but introduces pre-1.0 stdlib churn on `nixpkgs` bumps and extra linker care to bind to Nix’s `glibc` dynamic loader rather than Zig’s bundled headers.
  - *C:* Smallest binary, but higher memory-safety risk once parsing HTTP responses, release metadata, and CLI flags.
  - *Go:* Multi-threaded runtime overhead and larger binary (~8 MB) make it a poor fit for a tiny PID 1 wrapper in front of BEAM.

### 2. Replicating `mix release` boot semantics directly via `erlexec`
- **Choice:** Read `<RELEASE_ROOT>/releases/start_erl.data` (which contains `<ERTS_VSN> <REL_VSN>`) to locate:
  - `BINDIR=<RELEASE_ROOT>/erts-<ERTS_VSN>/bin`
  - `ROOTDIR=<RELEASE_ROOT>`
  - `RELEASE_VSN=<REL_VSN>`
  - `REL_DIR=<RELEASE_ROOT>/releases/<REL_VSN>`
  - Writable `RELEASE_TMP` (default `/tmp/<release_name>`) for Elixir’s runtime config provider (`sys.config` materialization).
- Launch `erlexec` directly with:
  - `start` mode: `-boot <REL_DIR>/start`, `-boot_var RELEASE_LIB <RELEASE_ROOT>/lib`, `-args_file <REL_DIR>/vm.args`, `-config <REL_DIR>/sys` (plus Elixir `Config.Provider` / `runtime.exs` boot arguments matching Elixir 1.15+ release scripts: `-elixir_config_provider` / `RELEASE_SYS_CONFIG` verified against a real Elixir 1.19 fixture release), and `PHX_SERVER=true` when configured.
  - `pre-start` & `eval` mode: `-boot <REL_DIR>/start_clean`, `-boot_var RELEASE_LIB <RELEASE_ROOT>/lib`, `-noshell`, `-s elixir start_cli`, `-extra --eval <expr>` (evaluating `Config.Provider.boot/0` / `runtime.exs` before running `<expr>` so `Ecto.Migrator` sees runtime `DATABASE_URL`!).
- **Why:** Running `runtime.exs` during both `eval`/`pre-start` and `start` is the exact detail standard `bin/<app>` handles; testing against a real Phoenix/Elixir fixture release in CI guarantees parity with Elixir’s current release format.

### 3. PID 1 process supervision in `beam-launcher`
- **Choice:** In `start` mode, spawn `erlexec` as a child process (rather than `execve`-replacing PID 1) so `beam-launcher` remains PID 1:
  - Register `SIGTERM` and `SIGINT` handlers that forward the signal to the BEAM child PID.
  - Loop on `waitpid(-1, ...)` to reap any orphaned grandchild processes while waiting for the BEAM child PID to terminate, then exit with BEAM’s exact exit code (or `128 + signal`).
  - During `--pre-start` tasks, run each task synchronously in order; if a signal arrives during pre-start, forward it and abort with non-zero status.
- **Why:** BEAM does not reap arbitrary orphaned OS port grandchildren cleanly as PID 1, and keeping `beam-launcher` as PID 1 ensures clean signal propagation and deterministic exit codes.

### 4. `nix2container` layered OCI assembly (`lib/mk-beam-image.nix`)
- **Choice:** Use `nix2container` (pinned in `flake.lock`) in `lib.<system>.mkBeamImage`:
  - **Lower cached layers:** `glibc`, `cacert`, `tzdata`, `beam-launcher`, `extraLibs` (`libsodium`, `openssl`, `libstdc++`, `ncurses`, etc.).
  - **Filesystem root layer:** minimal `/etc/passwd`, `/etc/group`, `/etc/nsswitch.conf` (for `glibc` DNS resolution!), `/etc/ssl/certs/ca-certificates.crt`, `/tmp` (`01777`), `/var/tmp`, and `/app` owned by the configured non-root UID/GID (default `1001:1001`).
  - **Top layer:** The consumer’s Mix release derivation (or path) copied to `/app` with `maxLayers` tuned for fast incremental pushes.
  - Set `LD_LIBRARY_PATH` (or Nix RPATH wrapping) only if caller supplies runtime libraries loaded dynamically via `dlopen` (such as NIFs loading `libsodium` or host-mounted CUDA libraries).
- **Why:** Including `/etc/nsswitch.conf` and `glibc`’s NSS DNS libraries (`libnss_dns.so.2`, `libresolv.so.2`) is a classic `glibc` container gotcha — explicitly including and testing DNS resolution inside the shell-less container prevents runtime `nxdomain` failures.

### 5. Shipping and multi-arch CI
- **Choice:**
  - `flake.nix` exposes `packages.{x86_64-linux,aarch64-linux}.launcher`, `lib.{x86_64-linux,aarch64-linux}.mkBeamImage`, `devShells`, and `checks`.
  - GitHub Actions runs on native `ubuntu-latest` (`x86_64-linux`) and `ubuntu-24.04-arm` (`aarch64-linux`) runners — no cross-compilation emulation needed — validating `cargo test`, `nix flake check`, and running the fixture Mix release OCI image in Docker/Podman to verify boot, `runtime.exs`, `pre-start`, DNS/TLS, `SIGTERM`, `healthcheck`, and absence of `/bin/sh`.
  - Release tags (`v0.1.0`, etc.) push prebuilt `launcher` closures to a Nix binary cache (Cachix or Attic) so consuming repos fetch `beam-launcher` without recompiling Rust.

## Risks / Trade-offs

- **[Elixir release boot-flag drift across Elixir minor versions]** → Read `bin/<app>` / `releases/<vsn>/elixir` conventions for Elixir 1.18–1.19 explicitly during implementation and keep a real Elixir Mix release fixture test in `checks` so any upstream Elixir release-script change is caught immediately in CI.
- **[`glibc` DNS / `dlopen` runtime surprises in minimal OCI images]** → Explicitly bundle `/etc/nsswitch.conf`, `glibc` NSS modules, `cacert`, and `tzdata` in `mkBeamImage`, and assert outbound DNS + HTTPS + NIF `dlopen` in the container integration test.
- **[`RELEASE_TMP` read-only rootfs compatibility]** → Default `RELEASE_TMP` to `/tmp/<release_name>` so containers work cleanly even with `readOnlyRootFilesystem: true` when `/tmp` is mounted as `tmpfs`.
