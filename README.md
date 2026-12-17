# beam-oci

Shell-less `glibc` OCI image builder and Rust PID 1 launcher for Elixir/BEAM releases packaged with Nix.

## What this repository provides

- **`packages.<system>.launcher`** — A tiny Rust PID 1 launcher (`beam-launcher`, linked against Nix `glibc`) that runs Elixir Mix releases directly via `erts-*/bin/erlexec` with no `/bin/sh`, handles zombie reaping and `SIGTERM` forwarding, runs ordered pre-start release tasks (such as Ecto migrations), and provides a built-in HTTP healthcheck subcommand.
- **`lib.<system>.mkBeamImage`** — A reusable `nix2container`-based Nix flake function that assembles layered, shell-less `glibc` OCI images for `x86_64-linux` and `aarch64-linux` containing only the Mix release, `beam-launcher`, exact runtime shared-library closures, CA certificates, tzdata, and a non-root user.

## Planning status

See [`openspec/changes/add-beam-oci-runtime/`](openspec/changes/add-beam-oci-runtime/proposal.md) for the initial proposal, behavioral specifications, design, and implementation checklist.
