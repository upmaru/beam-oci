# Tasks

## 1. Flake scaffold and Rust PID 1 launcher (`beam-launcher`)

- [ ] 1.1 Create `flake.nix`, `flake.lock`, and `launcher/` Rust crate (`Cargo.toml`, `Cargo.lock`, `src/main.rs`) built via `rustPlatform.buildRustPackage` against Nix `glibc` for `x86_64-linux` and `aarch64-linux`; verify `nix build .#launcher` succeeds and `ldd` confirms dynamic linkage only against Nix `glibc` (zero `musl`).
- [ ] 1.2 Implement Mix release metadata discovery (`releases/start_erl.data`) and direct `erts-*/bin/erlexec` invocation for `start`, `--pre-start`, and `eval` subcommands without `/bin/sh`, preserving `config/runtime.exs` (`Config.Provider`) and `vm.args`; verify unit and integration tests against a fixture Elixir Mix release confirm runtime env vars load in both `eval`/`pre-start` and `start`, failing pre-start aborts boot with non-zero exit, and missing release files report clear stderr diagnostics.
- [ ] 1.3 Implement PID 1 zombie reaping (`SIGCHLD` / `waitpid`), `SIGTERM`/`SIGINT` forwarding to BEAM with exit-code propagation, and the built-in TCP HTTP/1.1 `healthcheck` subcommand (`--host`, `--port`, `--path`, `--timeout-ms`); verify tests covering graceful `SIGTERM` drain, zombie reaping, HTTP 200 exit 0, and timeout/500/refused non-zero exit.

## 2. Nix `glibc` OCI image builder (`lib/mk-beam-image.nix`)

- [ ] 2.1 Implement `lib.<system>.mkBeamImage` using `nix2container` with separated runtime base layers (`glibc` + NSS DNS libs, `cacert`, `tzdata`, `beam-launcher`, `extraLibs`), minimal `/etc/passwd`, `/etc/group`, `/etc/nsswitch.conf`, non-root `User` (`1001:1001`), writable `/tmp` and `RELEASE_TMP`, and configurable `Entrypoint`/`Cmd`/`preStart`/`Env`/`Ports`; verify `nix build` produces a valid OCI image with `copyTo` output and zero `/bin/sh`, `apk`, `apt`, `curl`, or `musl` files in the image manifest.
- [ ] 2.2 Add a fixture Elixir Mix release in `test/fixture_app/` (with `config/runtime.exs`, a pre-start task, an HTTP endpoint, and a native library/TLS check) packaged through `mkBeamImage`; verify running the built OCI image in a container runtime passes pre-start, `runtime.exs` env injection, `beam-launcher healthcheck`, `SIGTERM` graceful exit, read-only rootfs with `/tmp` tmpfs, and rejects `/bin/sh` execution.

## 3. Multi-arch CI, caching, and consumer documentation

- [ ] 3.1 Add `.github/workflows/ci.yml` running on native `x86_64-linux` and `aarch64-linux` runners to execute `cargo test`, `nix flake check`, container integration tests on the fixture OCI image, and optional Nix binary cache push for `packages.<system>.launcher`; verify CI passes green on both architectures.
- [ ] 3.2 Document consumer usage in `README.md` (pinning a tag in `flake.lock`, calling `mkBeamImage` with `extraLibs` and `preStart`, pushing via `copyTo` + multi-arch manifest merge) and verify the documented snippet matches `lib/mk-beam-image.nix` inputs and defaults.
