# How to contribute

Thanks for your interest in the `otel` module.

## Conventions

[AGENTS.md](AGENTS.md) holds the project conventions: what the module is, the contract boundaries
(export surface, sampling model, wire format), the q gotchas found in this codebase, and what to check
before a change lands. Read it before making changes, whether you are a person or a coding agent.

[docs/otel-q-tracing-spec.md](docs/otel-q-tracing-spec.md) is the design specification and is canonical.

## Reporting problems

Open an issue with the q version (`.z.K`, `.z.k`), the module's `getStats[]` output, the OTLP backend in
use, and the smallest script that reproduces the behaviour.

## Making changes

1. Branch from `main`; open a merge request back to `main`.
2. Run the suites before pushing.
3. Add or update a test for the behaviour you changed, and a runtime guard for any spec §9 invariant
   the change touches.
4. Changed a contract boundary? Update the spec in the same commit and say so in the commit message.
5. User-visible change? Add a bullet under `[Unreleased]` in [CHANGELOG.md](CHANGELOG.md).

Commit messages: one concern per commit, body written with real newlines (`git commit -F <file>` or one
`-m` per paragraph).
