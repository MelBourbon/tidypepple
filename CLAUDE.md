# TidyPepple – notes for Claude Code

Setup, architecture and checks: `README.md`, `CONTRIBUTING.md`, `docs/`. Only the essentials here.

## Workflow
- Default branch is `master`. Work on a feature branch and open a pull request; the maintainer
  merges it. CI (`.github/workflows/ci.yml`) runs typecheck, unit tests, build and Playwright.
- **No Claude attribution**: no `Co-Authored-By` trailer, no "Generated with Claude Code" line in
  commits, PR bodies or issue comments.
- Commit messages in German, like the existing history.

## Checks before a PR
```bash
npm run typecheck && npm test && npm run build && npm run e2e
```
`supabase/tests/run.sh` needs Docker, which this machine's user cannot reach. Stand-in that works:
`@electric-sql/pglite@0.4.6` in a scratch dir, a fresh DB per test file, strip psql `\` lines and
`create extension … pgcrypto` (older PGlite versions crash on PL/pgSQL exceptions). CI stays the
real check.

## Rules that are easy to miss
- The UI only reads/writes IndexedDB; never put the network into the request path.
- Sync data is end-to-end encrypted: the server only ever sees ciphertext.
- Database changes go into a new migration file; never edit a released one. New tables need
  explicit `grant`s in the same migration.
- `mcp/` is a separately packed MCP server (`npm run build:mcp`).
