# hako

Shell-less `glibc` OCI image builder, Mix release hook (`:hako` on Hex), and Rust PID 1 launcher (`/bin/hako`) for Elixir/BEAM releases packaged with Nix.

## What this repository provides

- **`{:hako, "~> 0.1", runtime: false}` (Hex package)** — Hooks into Elixir’s `mix release` (`include_executables_for: []`, `steps: [:assemble, &Hako.step/1]`), validates `hako:` release options in `mix.exs`, and writes a declarative `releases/<vsn>/hako.json` manifest into the assembled release.
- **`packages.<system>.launcher` (`/bin/hako`)** — A tiny Rust PID 1 launcher linked dynamically against Nix `glibc` that boots Elixir Mix releases directly via `erts-*/bin/erlexec` with no `/bin/sh`, reads `hako.json`, handles zombie reaping and `SIGTERM` forwarding, runs ordered pre-start release tasks (such as Ecto migrations), and provides a built-in HTTP healthcheck subcommand.
- **`lib.<system>.mkImage`** — A reusable `nix2container`-based Nix flake function that assembles layered, shell-less `glibc` OCI images for `x86_64-linux` and `aarch64-linux` containing only the Mix release, `/bin/hako`, exact runtime shared-library closures, CA certificates, tzdata, and a non-root user.

## Planning status

See [`openspec/changes/add-hako-runtime/`](openspec/changes/add-hako-runtime/proposal.md) for the initial proposal, behavioral specifications, design, and implementation checklist.
