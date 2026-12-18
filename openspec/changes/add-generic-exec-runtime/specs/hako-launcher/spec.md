# Spec Delta

## ADDED Requirements

### Requirement: Direct shell-less `exec` runtime boot and ordered `pre_start` argv tasks

When `hako.json` selects `"runtime": "exec"`, `/bin/hako start` SHALL apply `env` defaults (without overwriting existing container env vars), execute each `pre_start` argv array sequentially via direct `execve` (no `/bin/sh`) under PID 1 supervision, aborting immediately on any non-zero exit or `SIGTERM`/`SIGINT`, and then spawn and supervise `command` as PID 1 with zombie reaping, signal forwarding, and exit-code propagation.

#### Scenario: Generic binary boots with pre-start task and zero shell

- **WHEN** `/bin/hako start` runs with an `exec` `hako.json` defining `pre_start: [["/app/bin/setup"]]` and `command: ["/app/bin/server"]` inside a shell-less container
- **THEN** `/bin/hako` runs `/app/bin/setup` first, starts `/app/bin/server` after exit 0, reaps orphaned children, forwards `SIGTERM`/`SIGINT` to `/app/bin/server`, and exits with the server's exit status

#### Scenario: Failing `exec` pre-start task aborts primary process boot

- **WHEN** a `pre_start` command exits with a non-zero status code or `SIGTERM` arrives during `pre_start`
- **THEN** `/bin/hako` does not spawn `command` and exits with a non-zero status code

### Requirement: Ad-hoc PID 1 supervision via `hako run`

`/bin/hako` SHALL provide a `run [--config <PATH>] [--workdir <DIR>] -- <BIN> [ARGS...]` subcommand that executes `<BIN> [ARGS...]` directly via `execve` under `/bin/hako`'s PID 1 supervisor (with optional `env` defaults from `hako.json` if present) without requiring a Mix release or `"command"` entry in `hako.json`.

#### Scenario: Supervise an arbitrary binary directly with `hako run`

- **WHEN** a container invokes `/bin/hako run -- /app/bin/worker --concurrency 4`
- **THEN** `/bin/hako` spawns `/app/bin/worker` with `["--concurrency", "4"]`, reaps zombies, forwards `SIGTERM`/`SIGINT`, and exits with the worker's exit code

## MODIFIED Requirements

### Requirement: Built-in HTTP healthcheck subcommand without `curl`

`/bin/hako` SHALL provide a `healthcheck` subcommand issuing an HTTP/1.1 `GET` over TCP using `hako.json` defaults (from either a `beam` release manifest or a generic `exec` `hako.json` discovered via `--config`, `HAKO_CONFIG`, or `<app_root>/hako.json`) or CLI/env overrides (`--host`, `--port` / `PORT` / `4000`, `--path` / `/`, `--timeout-ms`). It SHALL exit 0 for HTTP 2xx/3xx responses and non-zero for connection errors, timeouts, or 4xx/5xx responses.

#### Scenario: Healthy HTTP endpoint returns exit code 0

- **WHEN** `/bin/hako healthcheck` connects to the running app (BEAM or generic `exec`) using `hako.json` defaults and receives HTTP 200 within the timeout
- **THEN** the command exits with status code 0

#### Scenario: Unhealthy or unreachable endpoint returns non-zero exit code

- **WHEN** the target port refuses connections, times out, or returns HTTP 500
- **THEN** `/bin/hako healthcheck` exits with a non-zero status code within the configured timeout
