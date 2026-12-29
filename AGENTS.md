# AGENTS.md

This repository manages a personal shell/editor environment with GNU Stow.
Treat it as an operational repo, not just a collection of config files.

## Purpose

- Keep the setup reproducible across machines with `bootstrap.sh` and Stow.
- Prefer small, portable shell utilities over machine-specific one-offs.
- Preserve remote clipboard behavior across local, SSH, tmux, Wayland, and X11 sessions.

## Repo Shape

- `bootstrap.sh`: entrypoint for install, stow, unstow, backup, and optional package installation.
- `zsh/.local/bin/`: compatibility wrappers and helper commands.
- `systemd/.config/systemd/user/`: optional `clip-listen.service` (not in
  `DEFAULT_STOW_PKGS`; stow it with `-p systemd`).
- `zsh/.zshrc`: interactive shell behavior and plugin loading.
- `zsh/.zshenv`: PATH entries every zsh needs, including non-interactive ones.
- `nvim/.config/nvim/`: Neovim configuration (Lazy.nvim based).
- `tmux/.config/tmux/`: `tmux.conf` (behavior, clipboard integration and the
  status bar) plus the two helpers it calls, `os-label.sh` and `git-branch.sh`.
- `tests/`: Bats coverage for bootstrap, stow, clipboard, tmux and config
  portability, plus `run.sh` (suite + skip report), `lint.sh` (shellcheck),
  `coverage.sh` (kcov) and `commit-msg.sh` (commit message format).

## Change Rules

- Keep OS- or environment-specific logic inside `bootstrap.sh` or wrapper scripts.
- Do not bypass the clipboard wrappers when changing clipboard behavior.
  The backend decision belongs in `zsh/.local/bin/clipboard-backend`.
- Prefer relative or `$HOME`-based paths over hardcoded absolute paths when practical.
- Keep shell scripts POSIX/Bash-friendly and compatible with `shellcheck`.
- Update tests when behavior changes. Do not change behavior silently.

## Agent Specifics

- **Research First**: Before modifying `bootstrap.sh` or core clipboard scripts, read the existing logic carefully. The bootstrap script handles multiple package managers (`dnf`, `apt-get`, `pacman`, `brew`).
- **Surgical Edits**: Make narrow changes that preserve user-managed files and existing stow behavior.
- **Atomic Operations**: When adding a feature that spans multiple files (for example, a new stow package), keep `bootstrap.sh`, docs, and tests in sync in the same turn.
- **Tooling**: Prefer shell commands for validation (`bats`, `shellcheck`, `tests/nvim-headless.sh`) over manual inspection alone.

## Common Procedures

### Adding a New Stow Package
1. Create the directory structure: `mkdir -p <pkgname>/.config/<pkgname>`
2. Add the files to the new directory.
3. Update `DEFAULT_STOW_PKGS` in `bootstrap.sh` if it should be installed by default.
4. Add a test case in `tests/bootstrap.bats` to ensure it stows correctly.

### Modifying Neovim Config
- Plugins are managed via `lazy.nvim` in `nvim/.config/nvim/init.lua`.
- Large plugin configurations should be moved to `nvim/.config/nvim/lua/plugins/`.
- Ensure `lua_ls` diagnostics are clean before finishing.
- LSP servers are enabled from the `servers` table in
  `lua/plugins/mason.lua` through nvim-lspconfig and `vim.lsp.enable`. mason is
  install-only: it loads on `:Mason*` or when a listed server's binary is
  missing, never at startup. Keep it that way (`tests/nvim-config.bats`).

## Stow Folding

- `NO_FOLD_DIRS` in `bootstrap.sh` lists directories other tools install into
  (currently `.local/bin`). `ensure_real_dirs` creates them as real directories
  before stowing, and unfolds one an earlier stow left as a symlink into the
  repo, so installers never write into the working tree.
- Do not switch to a global `stow --no-folding`: `~/.config/nvim` folding is
  relied on, so new plugin files created through it land in the repo.
- A symlink there that points outside the repo is the user's; never remove it.

## Agent Shell Invariants

- Stay tool-neutral. Agent shells are recognised only through the
  `_zsh_agent_markers` list in `zsh/.zshrc`; supporting another agent is one
  line there, not a branch of its own. List only variables the tool documents
  or verifiably sets.
- An agent shell must not load zinit, initialize zoxide (`chpwd` DB updates or
  interactive `zi`), or run anything that redraws the prompt line, and must not
  block: `PAGER`/`GIT_PAGER` are `cat`, `GIT_EDITOR` is `true`. A human's shell
  must not change because of this.
- `zsh/.zshenv` runs for every zsh, scripts included: assignments only, no
  subprocesses, no output, and never probe paths under `/home` on macOS
  (autofs; ~45 ms per shell). It only adds missing PATH entries, and sets
  `skip_global_compinit=1` so Debian's `/etc/zsh/zshrc` does not run a second,
  possibly prompting, compinit.
- `.zshrc` must skip `zcompile` when `~` is not writable (e.g. a read-only
  `$HOME` sandbox).
- Neovim's reload poll (`init.lua`) checks unmodified, existing file buffers
  only, so it never raises a prompt mid-typing or repeats for a deleted file.

## Clipboard Invariants

- `clip` should remain the stable user-facing copy command.
- `clipboard-copy` should delegate to the selected backend.
- Backend priority belongs in `zsh/.local/bin/clipboard-backend` and should remain `wl-copy` -> local `xclip`/`xsel` -> `pbcopy` on macOS without SSH (a local tmux included) -> `remote` (`RemoteForward` listener when reachable) -> `osc52` for SSH/tmux -> final `osc52` fallback unless intentionally changed.
- Forwarded X11 displays (`DISPLAY` not starting with `:` or `unix:` when `SSH_TTY`/`SSH_CONNECTION` is set) are skipped so SSH sessions fall through to `remote` or `osc52`.
- `remote` is chosen, and a `remote-copy` succeeds, only when `clip-listen`
  answers `ok`. Never go back to a bare connect check: over `RemoteForward`,
  sshd accepts on the forwarded socket or port even when no listener runs on
  the local machine, and drops the data.
- `clip-listen --handle` is the local end: it unsets `TMUX`/`SSH_*` and sets
  `CLIP_REMOTE_DISABLE=1` before copying, so it can never pick `remote` and
  send a copy back into itself. Its stdout is the connection; keep backend
  output off it. It answers nothing, probes included, when the local
  backend would be `osc52`: with no display in the service environment
  that copy would only reach the journal.
- `clip-listen` caps what it reads at `CLIP_REMOTE_MAX_BYTES` + 1 bytes
  (`head -c`), never `cat` to EOF, and refuses to start on a socket that
  already has a listener instead of unlinking it.
- `clipboard-copy TEXT` feeds TEXT to the backend on stdin; never pass
  arguments through, since xclip reads them as file names and xsel/pbcopy
  ignore them.
- `find_real_command` compares physical paths (`pwd -P`), so the wrapper
  dir reachable under a second name is never taken for a real tool.
- A `remote-copy` that gets no answer falls back to `osc52-copy` with the
  same payload, so a listener that dies after the probe still copies.
  `--no-fallback` is for callers whose stdout is not the terminal.
- Neovim (`lua/clipboard.lua`) asks `clipboard-backend` with
  `CLIP_REMOTE_PROBE=0`, so startup never waits on the forward, and turns
  `remote` into its own provider: `remote-copy --no-fallback` per yank, OSC
  52 from Neovim itself when that fails. Leaving `remote` unhandled leaves
  Neovim with no clipboard at all over SSH.
- Tests that pretend to be in SSH or tmux must not reach a real
  `clip-listen` on the host: set `CLIP_REMOTE_DISABLE=1`, or point
  `XDG_RUNTIME_DIR` at a temp dir and unset `CLIP_REMOTE_*`.
- `xclip` and `xsel` wrappers should preserve copy-style compatibility where possible.
  Output mode (`-o`) goes to a real local `xclip`/`xsel` when that is the
  backend and is refused on the copy-only ones. Its arguments are rebuilt
  with the selection explicit (default CLIPBOARD, as for copying; the real
  tools default to PRIMARY), never forwarded as typed. `xclip -f` must
  still echo its input.
- OSC 52 is copy-only here; do not pretend remote clipboard readback is portable.
- tmux clipboard integration should continue to work over SSH sessions.

## tmux Status Bar Invariants

- The status bar is rendered by tmux's own format strings. There is no plugin
  and no plugin manager; do not reintroduce TPM or tmux-powerline to add a
  segment.
- `tmux.conf` must contain exactly one `#(...)`, the git chip. Every other
  `#(...)` is a process per client per `status-interval`, which is what made
  the old setup cost ~212 ms every 5 s.
- Anything that cannot change while the server is up (the OS label, say)
  belongs in a user option resolved once by `run-shell` at config load, not in
  a format that re-runs on every redraw.
- Colours live in the `%hidden` palette at the top of the status section.
  `git-branch.sh` emits `@git_pre` / `@git_post` / `@git_none` references
  rather than colours of its own, so keep the two in sync.
- The bar assumes a Nerd Font: the powerline separators (U+E0B0, U+E0B2), the
  branch (U+E0A0) and bell (U+F0F3) glyphs in `tmux.conf`, and the OS glyphs
  in `os-label.sh`.
  Adding or changing a glyph means updating the Nerd Font table in
  `README.md` ("Tmux") in the same turn.
- Focus mode (`prefix+F`) keeps its state in `@focus_mode`, because `status`
  cannot be read back as a boolean the way `mouse` can. Its `resize-pane -Z`
  must stay guarded by `window_zoomed_flag` in both directions: `@focus_mode`
  is global, the zoom flag is per-window, and the user may zoom by hand.
- tmux re-expands the output of `#(...)` as a format, so anything interpolated
  from the outside world (a branch name) must have its `#` escaped as `##`.

## Validation

Run these after any change:

```bash
# Run all tests, with a summary of which tests skipped and why
tests/run.sh

# Individual test files if scope is narrow
bats tests/bootstrap.bats            # bootstrap.sh argv, with stow stubbed
bats tests/bootstrap-packages.bats   # dnf/apt-get/pacman/brew dispatch, stubbed
bats tests/stow-integration.bats     # bootstrap.sh against the real stow
bats tests/clipboard-backend.bats    # which backend gets chosen
bats tests/clipboard-wrappers.bats   # what each wrapper does with it
bats tests/clipboard-integration.bats
bats tests/remote-clipboard.bats     # remote-copy <-> clip-listen over a socket
bats tests/clipboard-macos.bats      # macOS only; skips elsewhere
bats tests/osc52.bats
bats tests/config-portability.bats   # zsh -n / bash -n / lua / hardcoded $HOME
bats tests/tmux-config.bats
bats tests/nvim-config.bats          # LSP startup, reload poll; skips without plugins
bats tests/zsh-agent.bats            # agent-shell mode and .zshenv PATH
bats tests/zsh-editor.bats           # EDITOR / VISUAL
bats tests/commit-msg.bats           # the commit message checker itself

# Lint every shell script, including the extensionless wrappers
tests/lint.sh

# Check the commit messages you are about to push
tests/commit-msg.sh --range origin/main..HEAD

# Coverage (needs kcov newer than 43; CI builds a pinned upstream commit)
tests/coverage.sh

# Verify Neovim config and plugin startup headlessly
tests/nvim-headless.sh

# Optional: include :checkhealth output (may be noisier in restricted environments)
tests/nvim-headless.sh --health
```

Skips are the thing to read. Almost every suite here guards behaviour that only
exists when the tool is installed, so a machine without `zsh`, `nvim`, `tmux`,
`stow` or a clipboard goes green while testing very little. `tests/run.sh`
prints the skip list; `tests/run.sh --strict` turns any skip into a failure.

### CI

`.github/workflows/bats.yml` runs the suite on ubuntu-latest, on fedora-latest
and fedora-rawhide (container jobs — GitHub has no Fedora runner), and twice on
macos-latest: once with the system bash 3.2 and once with Homebrew bash first on
`PATH`. `.github/workflows/shellcheck.yml` runs `tests/lint.sh` on Ubuntu and
Fedora, and `tests/commit-msg.sh` over the commits a push or pull request
adds. A `coverage` job runs the suite under kcov in a Fedora container and
uploads the Cobertura report to Codecov; `codecov.yml` keeps both statuses
informational, since much of `bootstrap.sh` only runs against a real package
manager. That job builds kcov from `KCOV_REF` instead of using Fedora's kcov 43,
whose bash parser misreads the `$'...'` line bats' `run` traces and drops every
trace line after it. Keep the pin until a kcov release carries the fix; if
coverage suddenly falls by a third, check the kcov version first.

Both workflows run on pull requests and on pushes to `main` only, so a
branch is tested once you open its pull request (or by hand through
`workflow_dispatch`). Do not add back `push` for every branch: each push
then ran every job twice, and hosted macOS runners are scarce enough that
the duplicates were left unassigned and failed without running a step.

For the same reason the macOS jobs (both `macos-latest` suites and
`nvim plugins (macos-latest)`) skip pushes to `main`: a merge repeats
what its pull request already ran, and those repeats were cancelled
unassigned. A commit pushed straight to `main` therefore gets no macOS
run; dispatch the workflow by hand if it needs one.

Two consequences worth remembering when writing tests:

- Container jobs run as **root**, so anything asserting that a permission bit is
  enforced must skip when `id -u` is 0.
- A test that types into an interactive zsh pane needs a HOME with a `.zshrc`
  (else Debian's zsh-newuser-install) and `skip_global_compinit=1` in
  `.zshenv` (else GitHub's Ubuntu runners stop at compinit's insecure-directory
  prompt). `stowed_home` in `tests/tmux-config.bats` sets up both.
- macOS has no `sha256sum`, no GNU `readlink -f` guarantee, and `/bin/bash` is
  3.2 — no `mapfile`, no `printf '\uHHHH'`, no associative arrays.
- Isolate a subprocess's environment with `env -u NAME ...`, never `env -i`.
  A cleared environment also drops what kcov uses to trace bash, so the run
  still passes but contributes nothing to coverage.
- `tmux` and `nvim` tests must isolate `TMUX_TMPDIR` (for `tmux`) and
  `TMPDIR`/`XDG_STATE_HOME` (for `nvim`) inside their own temp dir: sandboxed
  agent environments (such as `agy`) mount `/tmp/tmux-$UID` and `/tmp/nvim.$USER`
  with mode `0777`, which `tmux` and `nvim` reject (with `nvim` otherwise
  falling back to writing `./nvim.log` in the working tree).

### Tests must not touch the working tree

`tests/stow-integration.bats` runs the real `stow`, so it copies `bootstrap.sh`
and the package under test into a temp dir and runs from there. Any new test
that stows, backs up, or writes files must do the same: a regression in
`bootstrap.sh` should fail a test, never rename a tracked file.

## Coding Standards

- **Shell**: Use `#!/usr/bin/env bash` for scripts requiring bashisms, or `#!/bin/sh` for pure POSIX. Always use `set -euo pipefail`.
- **Lua**: Follow standard Neovim Lua conventions. Use 2-space indentation.
- **Git**: Use descriptive commit messages in the format below. Propose a
  draft before committing.

### Commit Messages

CI runs `tests/commit-msg.sh` over every commit a push or pull request
adds. Older history predates the rule and is left as it is; do not rewrite
published commits to fix it.

Checked by `tests/commit-msg.sh`:

- The subject is at most 72 characters. `Revert "..."`, `fixup!`,
  `squash!` and `amend!` subjects are exempt, since git builds them.
- One blank line, then a body wrapped at 72 characters. Write `git commit -m`
  bodies pre-wrapped; nothing reflows them later.
- Paragraphs are separated by exactly one blank line.
- Bullets start with `- `, continue with a two-space hanging indent, and
  have no blank lines between items of one list.
- Exempt from the width limit: lines indented four or more spaces (quoted
  output, tables of numbers), lines holding a URL, and trailers such as
  `Co-Authored-By:` in the final paragraph.

Left to review, not checked:

- The subject follows Conventional Commits (`type(scope): summary`) and has
  no trailing period.

```text
fix(scope): say what changed in at most 72 characters

Explain why, wrapped at 72 characters. A second paragraph follows one
blank line.

- a bullet that runs long enough to wrap continues with a two-space
  hanging indent
- the next bullet follows directly

Co-Authored-By: ...
```

## Documentation

- Put user-facing setup and usage in `README.md`.
- Put maintainer-facing constraints and editing guidance here.
- Keep `README.md` and `AGENTS.md` aligned when install flow, validation steps, or clipboard behavior changes.
- If adding a new managed package, update `bootstrap.sh`, docs, and tests as needed.
