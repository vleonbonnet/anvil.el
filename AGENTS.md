# AGENTS.md - anvil.el

An MCP server inside Emacs. `FORK.org` describes what this fork adds to upstream and why: read the section of what you change first.

## Commands

- While working, run the test file of what you change: `emacs --batch -L . -L tests -l ert -l tests/anvil-NAME-test.el -f ert-run-tests-batch-and-exit`.
- Set `ANVIL_SLOW_TESTS=1` for a change to `anvil-offload.el` or `anvil-org-tasks.el`: their tests that start a process are skipped without it.
- Run `make test-all` before merging.

## Boundaries

- Run tests with `HOME` set to a new directory. Some modules write databases and `~/.claude.json` there.
- This repository is public. Use invented names, paths and data in code, tests, documents and commit messages.

## Landing a change

- Make each change on a topic branch and merge it into `mainline` with `--no-ff`. Do not commit to `master`, which follows upstream.
- Give a behavior that not every user wants an option or an optional module, off by default.
- Describe each addition in `FORK.org`, with its options and reasons. Leave upstream's README and CHANGELOG alone.
