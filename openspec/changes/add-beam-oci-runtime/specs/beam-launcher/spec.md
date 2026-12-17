# Spec Delta

## Purpose

Boot any Elixir Mix release directly via `erlexec` inside a shell-less Linux container while providing PID 1 signal handling, zombie reaping, ordered pre-start release tasks, one-off `eval` execution, and built-in HTTP healthchecks without `/bin/sh` or `curl`.

## ADDED Requirements

### Requirement: Direct shell-less Mix release boot via `erlexec`

The launcher SHALL resolve the installed release version, ERTS directory, `sys.config`, `vm.args`, and boot files from `RELEASE_ROOT` (and `RELEASE_NAME`) and invoke `erts-*/bin/erlexec` directly without spawning `/bin/sh`. It SHALL configure `ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`, `RELEASE_ROOT`, `RELEASE_NAME`, `RELEASE_VSN`, `RELEASE_TMP`, and `RELEASE_BOOT_SCRIPT` so `config/runtime.exs` (`Config.Provider`) evaluates identically to `bin/<app> start`.

#### Scenario: Start an Elixir release without `/bin/sh`

- **WHEN** `beam-launcher start` runs in a container containing a Mix release and no `/bin/sh` binary
- **THEN** BEAM boots the release directly through `erlexec`, evaluates `config/runtime.exs` from current environment variables, and serves traffic

#### Scenario: Missing or malformed release layout fails clearly

- **WHEN** `RELEASE_ROOT` lacks `releases/start_erl.data` or the referenced `erts-*/bin/erlexec` binary
- **THEN** the launcher writes a clear diagnostic message to stderr and exits with a non-zero status code

### Requirement: PID 1 zombie reaping and graceful signal forwarding

When supervising the BEAM child process, the launcher SHALL reap terminated orphaned child processes (`SIGCHLD`) so zombies do not accumulate and SHALL forward `SIGTERM` and `SIGINT` to the managed BEAM process, waiting for it to exit and propagating its exit status.

#### Scenario: Graceful shutdown on `SIGTERM`

- **WHEN** the container runtime sends `SIGTERM` to `beam-launcher` as PID 1 while BEAM is running
- **THEN** the launcher forwards `SIGTERM` to the BEAM process, waits for BEAM to drain and exit cleanly, and exits with BEAM’s exit code

#### Scenario: Reap orphaned grandchild processes

- **WHEN** an external port or child process spawned inside the container exits after being reparented to PID 1
- **THEN** `beam-launcher` reaps the exited process promptly without terminating BEAM

### Requirement: Ordered pre-start tasks and one-off `eval` subcommand

The launcher SHALL support executing one or more Elixir release expressions sequentially before starting the main release (via repeated `--pre-start <expr>` flags or configured pre-start list) and a standalone `eval <expr>` subcommand. Each pre-start expression SHALL run via `erlexec` using the release’s `start_clean` boot script and `config/runtime.exs`; if any pre-start task exits non-zero, the launcher SHALL abort immediately without starting the server and exit with that non-zero status.

#### Scenario: Pre-start migration succeeds before server start

- **WHEN** `beam-launcher start --pre-start "MyApp.Release.migrate()"` runs and the migration expression exits with status 0
- **THEN** the launcher proceeds to start the main release server

#### Scenario: Failing pre-start task aborts server boot

- **WHEN** a `--pre-start` expression exits with a non-zero status code
- **THEN** the launcher does not start the main release and exits with the failing task’s non-zero status code

#### Scenario: Standalone `eval` runs one expression and exits

- **WHEN** `beam-launcher eval "MyApp.Release.setup()"` runs
- **THEN** the launcher evaluates the expression with `config/runtime.exs` loaded and exits with BEAM’s status code

### Requirement: Built-in HTTP healthcheck subcommand without `curl`

The launcher SHALL provide a `healthcheck` subcommand that issues an HTTP/1.1 `GET` request over TCP to a configurable local address, port (defaulting to `PORT` or `4000`), path (defaulting to `/`), and finite timeout. It SHALL exit 0 for HTTP 2xx/3xx responses and non-zero for connection errors, timeouts, or 4xx/5xx responses.

#### Scenario: Healthy HTTP endpoint returns exit code 0

- **WHEN** `beam-launcher healthcheck --path /health` connects to the running app and receives HTTP 200 within the timeout
- **THEN** the command exits with status code 0

#### Scenario: Unhealthy or unreachable endpoint returns non-zero exit code

- **WHEN** the target port refuses connections, times out, or returns HTTP 500
- **THEN** `beam-launcher healthcheck` exits with a non-zero status code within the configured timeout
