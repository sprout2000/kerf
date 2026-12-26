# CLAUDE.md

## Git workflow

- Commit on the `claude` branch, never directly on `main`. Before starting,
  bring `claude` up to date with `origin/main`.
- Changes reach `main` only through a pull request from `claude` into `main`.
- Before opening each PR, not at each commit, run `/simplify` and then
  `/code-review high` over all changes on the branch. Fix real problems and
  run all tests again.
- Start every PR title with a type prefix, like `fix:` or `test:`, and add
  `feat:`, `docs:`, `refactor:` or `chore:` as fits.
  Example: `test: add precise cut export test`.
- After creating a PR, open it in the browser: `gh pr view <number> --web`.
