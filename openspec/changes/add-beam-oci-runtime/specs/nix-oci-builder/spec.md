# Spec Delta

## Purpose

Provide a reusable Nix Flake OCI image builder (`mkBeamImage`) that packages any Elixir Mix release and `beam-launcher` into a minimal, non-root, shell-less `glibc` container image for `x86_64-linux` and `aarch64-linux` without Alpine or `musl`.

## ADDED Requirements

### Requirement: Shell-less `glibc` layered OCI image assembly

`lib.<system>.mkBeamImage` SHALL produce a layered OCI image via `nix2container` for `x86_64-linux` and `aarch64-linux` containing the supplied Mix release, `beam-launcher`, Nix `glibc` and runtime libraries required by BEAM and caller-supplied `extraLibs`, CA certificates (`SSL_CERT_FILE`), timezone data (`TZDIR`), `/etc/passwd` and `/etc/group` for a non-root user, and writable `/tmp` and `RELEASE_TMP` directories. The image SHALL NOT include `/bin/sh`, `apk`, `apt`, `curl`, `musl`, or `nix`.

#### Scenario: Build a shell-less `glibc` image with native libraries

- **WHEN** a consuming flake calls `mkBeamImage` with a compiled Mix release and `extraLibs = [ pkgs.libsodium pkgs.openssl ]`
- **THEN** the resulting OCI image runs the app as a non-root user with working TLS CA certificates and NIF shared libraries, and attempting to execute `/bin/sh` inside the container fails

#### Scenario: Layer separation keeps base runtime cacheable

- **WHEN** the application release changes without changing `glibc`, `extraLibs`, or `beam-launcher`
- **THEN** lower runtime layers remain unchanged and only the upper application layer changes

### Requirement: Configurable release entrypoint, pre-start tasks, and environment

`mkBeamImage` SHALL configure the OCI `Entrypoint` to `["/bin/beam-launcher"]` with configurable default `Cmd` (such as `["start"]` plus optional `--pre-start` arguments), exposed ports, `WorkingDir`, non-root `User` (`uid:gid`), and caller-supplied environment variables while setting defaults for `RELEASE_ROOT`, `RELEASE_NAME`, `RELEASE_TMP`, `SSL_CERT_FILE`, and `TZDIR`.

#### Scenario: Configure pre-start migration tasks in the OCI image

- **WHEN** a caller passes `preStart = [ "MyApp.Release.migrate()" ]` to `mkBeamImage`
- **THEN** the image’s default `Cmd` passes `--pre-start "MyApp.Release.migrate()"` to `beam-launcher` before starting the release

#### Scenario: Override image command for one-off or CI variants

- **WHEN** a caller overrides `cmd` (or builds a second image variant with extra `preStart` entries)
- **THEN** `mkBeamImage` emits an image using the requested `beam-launcher` arguments without duplicating runtime base layers

### Requirement: Daemonless registry push and multi-arch flake distribution

Images built by `mkBeamImage` SHALL expose `nix2container`’s `copyTo` / `copyToRegistry` outputs so CI can push images directly to OCI registries without a Docker daemon. The `beam-oci` flake SHALL expose `packages.<system>.launcher` for both `x86_64-linux` and `aarch64-linux` so consumers can pin a Git tag in `flake.lock` and fetch prebuilt launcher binaries from a Nix binary cache.

#### Scenario: Pin and consume `beam-oci` from an external repository

- **WHEN** an application flake pins `github:upmaru/beam-oci/<tag>` and builds its image on `x86_64-linux` or `aarch64-linux`
- **THEN** Nix resolves `beam-launcher` and `mkBeamImage` reproducibly from `flake.lock` and produces an OCI image pushable via `copyTo` without requiring a local Docker daemon
