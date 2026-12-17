# Working in beam-oci

## Branches

- `main` tracks tagged releases.
- `develop` is the integration branch.
- Create `feature/<description>` from the latest `develop` and target `develop` for features, fixes, documentation, and OpenSpec changes. Avoid agent prefixes such as `codex/` or `pi/`.
- Leave merges and release tags to the repository owner unless explicitly authorized.

## OpenSpec workflow

- Keep feature plans and behavioral specs in `openspec/` using the `spec-driven` schema.
- Validate planning changes with `openspec validate --all --strict --no-interactive` and `git diff --check`.
- Keep numbered `- [ ] X.Y` tasks with explicit verification criteria in `tasks.md`; mark tasks complete only after implementation and verification pass.

## Implementation boundaries

- Keep runtime OCI images `glibc`-based, non-root, and shell-less (no `/bin/sh`, `apk`, `apt`, `curl`, or `musl`).
- Keep `beam-oci` generic to any Elixir Mix release; application-specific libraries, migrations, and environment defaults belong in consuming repositories.
