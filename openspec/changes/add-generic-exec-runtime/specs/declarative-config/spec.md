# Spec Delta

## Purpose

Provide a single JSON-only `hako.json` configuration contract (`schema_version: 1`) supporting both `beam` and generic `exec` runtimes with deterministic discovery and build-time validation without adding extra parser dependencies to `/bin/hako`.

## ADDED Requirements

### Requirement: JSON-only `hako.json` schema supports both `beam` and `exec` runtimes

`/bin/hako` SHALL parse configuration exclusively from JSON (`hako.json`) using `schema_version: 1`. Existing Elixir manifests omitting `"runtime"` SHALL default to `"beam"`. Generic manifests setting `"runtime": "exec"` SHALL accept an optional non-empty argv array `"command"` (required by `hako start`, optional for `hako run` and `hako healthcheck`) and optional `"workdir"`, `"pre_start"` (ordered list of non-empty argv arrays), `"healthcheck"`, and `"env"` defaults.

#### Scenario: Load a valid `exec` runtime `hako.json`

- **WHEN** `/bin/hako` reads a `hako.json` with `"schema_version": 1`, `"runtime": "exec"`, `"command": ["/app/bin/server", "--port", "8080"]`, `"pre_start": [["/app/bin/migrate", "up"]]`, `"healthcheck": {"port": 8080, "path": "/health"}`, and `"env": {"LOG_LEVEL": "info"}`
- **THEN** `/bin/hako` accepts the manifest and uses those settings without requiring CLI flags

#### Scenario: Load an `exec` manifest omitting `command` for `hako run` or `healthcheck`

- **WHEN** `/bin/hako run -- /app/bin/worker`, `/bin/hako healthcheck`, or `/bin/hako validate` reads `{"schema_version": 1, "runtime": "exec", "healthcheck": {"port": 8080, "path": "/health"}, "env": {"LOG_LEVEL": "info"}}`
- **THEN** `/bin/hako` accepts the manifest and applies its `env` and `healthcheck` defaults, while `/bin/hako start` fails with a clear diagnostic stating `"command"` is required

#### Scenario: Preserve backwards compatibility with Elixir `schema_version: 1` manifests

- **WHEN** `/bin/hako` reads an existing `releases/<vsn>/hako.json` emitted by `Hako.step/1` without a `"runtime"` field
- **THEN** `/bin/hako` treats it as `"runtime": "beam"` and boots the Mix release identically to `v0.1.0`

#### Scenario: Reject invalid `exec` manifests cleanly

- **WHEN** a `hako.json` with `"runtime": "exec"` has an empty `"command": []` array, a blank executable path, a string instead of an argv array in `"pre_start"`, or an unsupported `"schema_version"`
- **THEN** `/bin/hako` writes a clear diagnostic message to stderr and exits with a non-zero status code

### Requirement: Deterministic `hako.json` discovery and explicit `--config` / `HAKO_CONFIG` override

`/bin/hako` SHALL resolve `hako.json` using `--config <PATH>` first, then `HAKO_CONFIG`, then `releases/<vsn>/hako.json` when an Elixir Mix release (`releases/start_erl.data`) is present, and finally `<app_root>/hako.json` (current working directory or `/app`). When an explicit `--config` or `HAKO_CONFIG` path does not exist, `/bin/hako` SHALL fail clearly instead of silently falling back.

#### Scenario: Discover `/app/hako.json` automatically in a generic container

- **WHEN** `/bin/hako start` or `/bin/hako healthcheck` runs with no `--config` flag in a container that has `/app/hako.json` and no `releases/start_erl.data`
- **THEN** `/bin/hako` loads `/app/hako.json` automatically

#### Scenario: Missing explicit `--config` path fails closed

- **WHEN** a caller invokes `/bin/hako start --config /missing/hako.json`
- **THEN** `/bin/hako` writes a diagnostic naming `/missing/hako.json` to stderr and exits with a non-zero status code

### Requirement: Build-time configuration validation via `hako validate`

`/bin/hako` SHALL provide a `validate [--config <PATH>]` subcommand that discovers or loads `hako.json`, runs full schema and field validation, exits `0` on valid configuration, and exits non-zero with a clear stderr diagnostic on any error.

#### Scenario: Validate a well-formed `hako.json`

- **WHEN** `/bin/hako validate --config /path/to/hako.json` runs against a valid `beam` or `exec` manifest
- **THEN** the command exits with status code 0

#### Scenario: Reject a malformed `hako.json` during image build

- **WHEN** `/bin/hako validate --config /path/to/broken.json` runs against invalid JSON or invalid schema fields
- **THEN** the command prints an actionable error to stderr and exits with a non-zero status code
