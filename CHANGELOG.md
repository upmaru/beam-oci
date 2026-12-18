# Changelog

All notable changes to this project will be documented in this file.

## 0.1.0 — 2026-12-18

- Added `:hako` Mix release step (`Hako.step/1`) and validated `releases/<vsn>/hako.json` (`schema_version: 1`) manifest generator with `strict_shellless` enforcement and zero runtime OTP footprint.
- Added `/bin/hako` Rust PID 1 launcher dynamically linked against Nix `glibc` with direct `erlexec` boot, `config/runtime.exs` and `vm.args` parity, sequential `pre_start` tasks, `eval`, zombie reaping, `SIGTERM`/`SIGINT` forwarding, and built-in HTTP/1.1 `healthcheck`.
- Added Nix Flake (`packages.<system>.launcher`, `lib.<system>.mkImage`) using `nix2container` for layered, non-root, shell-less `glibc` OCI images on `x86_64-linux` and `aarch64-linux`.
- Added fixture Mix release, multi-arch GitHub Actions CI, and Hex workload identity release pipeline.
