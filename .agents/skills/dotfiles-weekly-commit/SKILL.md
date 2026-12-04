---
name: dotfiles-weekly-commit
description: Check in the dotfiles after the weekly `just update` and `just backup` — commit the private submodule, review what the update and backup changed, run the repo's guardrails (lint, doctor, links, clean dry-run), fix regressions, validate the generated data (duplicate lines, broken JSON, mass deletions, leaked secrets), then commit in small conventional commits and push to master after explicit approval. Use when the user says "/dotfiles-weekly-commit", "commit the dotfiles after the update", "check in the weekly backup", "commit what just update/just backup changed", or similar, in ~/.dotfiles.
triggers:
  - dotfiles weekly commit
  - commit the dotfiles
  - commit after just update
  - commit the backup
  - check in the weekly backup
---

# Dotfiles weekly commit

`just update` and `just backup` leave two dirty trees behind: the public
`~/.dotfiles` repository and the `private/` submodule inside it. This skill
turns those trees into reviewed, small, conventional commits and pushes them
to master **after the user says yes**.

The repository's own `CLAUDE.md` and `docs/*.md` take precedence over
anything here. Read `docs/guardrails.md` and `docs/troubleshooting.md` if a
check fails in a way this file does not cover.

## Ground rules

- **Push only after an explicit OK at the push step of this run.** The user's
  global rules forbid pushing to master, and this skill is the one approved
  exception, but only on a yes given at the end of the run. Approval from an
  earlier run does not count. Never `--force`, never `--no-verify`, and never
  skip a hook. If a hook or a check fails, fix the cause or stop and report.
- **Commit only what update, backup, lint or your own fixes produced.** The
  tree often also holds unfinished hand edits (for example `config/omniwm/*`).
  Leave those unstaged and name them in the report. If you are not sure where a
  change came from, ask the user. Stage explicit paths. Never run `git add -A`
  or `git commit -a` in `~/.dotfiles`.
- **Never hand-edit generated files.** That covers `homebrew/<host>` (brew
  bundle dump), `generated/**`, `config/fish/conf.d/{00-env,10-path,20-aliases}.fish`
  and `config/nushell/env.nu`. Fix the source or the machine state instead.
- **Do not make the doctor green by adding to `.doctor-baseline`.** A new
  finding goes in the report unless it really is accepted, known and
  permanent, and that decision belongs to the user.
- **Do not fix machine state silently.** `brew reinstall`, `mise install` and
  restarting an agent change the host, not the repo. Propose the command and
  run it only when the user agrees.
- Never `rm -rf`, never `sudo`. Use `just` recipes rather than `bin/` paths
  where a recipe exists.

## 0. Preconditions — stop if any fails

```bash
cd ~/.dotfiles
host=$(hostname -s)
git fetch origin && git -C private fetch origin
git status -sb | head -1            # must be master, not behind origin/master
git -C private status -sb | head -1 # must be master, not behind, not detached
```

- **`private/` on a detached HEAD**: a submodule update leaves it there. If
  `git -C private symbolic-ref -q HEAD` fails, check whether HEAD equals
  `origin/master`. If it does, `git -C private switch master` (fast-forward
  only). Otherwise stop and report. Never commit onto a detached HEAD.
- **Behind origin** in either repo: another machine pushed (the private
  profiles are shared between hosts, see `docs/architecture.md`). Use
  `git pull --ff-only` only when the working tree does not touch the same
  paths. Otherwise stop and report, and do not rebase backups over someone
  else's backups.
- **A rebase or merge in progress**, or an unresolved conflict: stop.
- Check whether the pre-commit hook is active:
  `git config core.hooksPath` should print `.githooks`. If it doesn't, say so
  and suggest `just install-hooks`, but do not install it without asking.

## 1. Inventory — what changed and who changed it

```bash
git status --porcelain=v1 -uall
git diff --stat
git -C private status --porcelain=v1 -uall | awk '{print $2}' | cut -d/ -f1-2 | sort | uniq -c
git -C private diff --stat | tail -1
```

Sort every changed path into one bucket:

| Bucket | Typical paths | Producer |
| --- | --- | --- |
| backup | `private/**`, `homebrew/$host` | `just backup` (also the last step of `just update`) |
| update | `config/nvim/lazy-lock.json`, `pi/agent/**` version/state files, `config/mise/mise.toml` only if a "latest" bump wrote it | `just update` |
| lint/generator | `generated/**`, `config/fish/conf.d/0*.fish`, `config/nushell/env.nu` | `just lint drift` / `just generate` |
| hand edits | anything else, untracked config, `config/<tool>/` work in progress | the user, so do not commit |

Only `homebrew/$host` should change. A Brewfile for **another** host changing
on this machine is a red flag. Report it and do not commit it.

## 2. Validate the data before trusting it

Run the bundled checker from the skill directory against both repos:

```bash
bash <skill-dir>/scripts/validate-changes.sh ~/.dotfiles
bash <skill-dir>/scripts/validate-changes.sh ~/.dotfiles/private
```

For every changed file it reports:

- **New duplicate lines**: a non-blank, non-comment line that appears more
  often now than in `HEAD`. This catches a script appending instead of
  rewriting (the `/etc/shells` class of bug).
- **Invalid JSON** in changed `*.json` files (`jq empty`).
- **Large deletions**: more than 30 deleted files under one top-level directory.
- **Large files**: new or changed files over 5 MB.
- **Secret-looking strings** in added lines. In the public repo every hit is
  blocking. In `private/` it is a note, because the submodule exists to hold
  them, but report a hit in a file type that should not hold one.
- **Identity in public files**, but only if the user has exported
  `DOTFILES_IDENTITY_PATTERN` (a fixed string, matched without regard to
  case). Never fill it in yourself from git config or anywhere else. If it is
  unset, do the identity check below by reading the diff.

Exit 1 means blocking findings. Fix them or explain each one before you
commit anything.

Then do the judgment checks the script cannot do:

- **`homebrew/$host` diff.** Version-only churn is normal. Additions and
  removals should match what the user installed or removed. Many removals at
  once usually means a broken `brew` state, not a decision. Spot-check one
  with `brew list <name>` and stop if the dump looks wrong.
- **`private/` deletions.** `rsync --delete` mirrors whole directories, so
  removed `claude/*/plans/*.md` or old session files are normal. A whole profile
  disappearing (`claude/personal/`, `preferences/`) is not, so stop.
- **`private/*/BACKUP_INFO.txt`** must name this host and today's date. A
  stale date means that backup step did not run.
- **`config/nvim/lazy-lock.json`**: commit hashes changed and nothing else.
  A plugin that vanished from the lock should still be in `config/nvim/lua/plugins/`.
- **`config/mise/mise.toml`**: the arch-split pairs (`atuin`, `delta`, `fd`,
  `pnpm`) must keep both halves, which `just lint unit` asserts. Pinned versions
  moving without the user asking is a regression.
- **Public-repo identity.** No name, e-mail address or signing key in a public
  file, apart from the documented `gnupg/gpg.conf` fingerprint. Identity
  lives in `private/git/`, `private/jj/` and `private/doom/`.

## 3. Run the guardrails

Run them in this order and keep each one's output for the report:

```bash
just lint          # every check; note that `drift` rewrites generated files
just check-links   # dotbot dry run
just doctor        # read-only; exits 1 whenever it finds anything
just clean         # dry run by default — report only, never --apply here
git diff --check   # whitespace errors in what is about to be committed
```

- **`just lint`** must pass. A `shfmt` finding can be fixed with `just fmt`.
  A `drift` finding means a spec was edited without regenerating, so run
  `just generate` and commit the spec together with its output. A shellcheck
  count above `.lint-baseline` must be fixed. Never raise the baseline.
- **`just doctor`**: a non-zero exit is normal. Compare against the
  `.doctor-baseline` accept-list and against what the run before the update
  would have reported. Only **new** findings matter, and
  `just doctor --verbose <check>` shows the evidence. `docs/troubleshooting.md`
  gives the fix for each finding. Most are machine state: propose the command
  and don't run it on your own.
- **`just check-links`** reporting a missing link: `just link` is idempotent
  and safe, so run it, then re-run `just check-links`.
- **`just clean`** findings are reported only. Removing anything is the
  user's call.

## 4. Fix regressions

A regression is something the update or backup made worse in the
**repository**, for example drift, a formatter diff, a duplicated line written
by a script, a broken JSON file, or a lint failure. Fix the cause with the
smallest change:

- If a script wrote a duplicate line, fix the script in `bin/` (and add a unit
  fixture if `bin/lib/` holds the logic, see `docs/guardrails.md`). Then re-run
  the script or regenerate. Do not just delete the line, because the next run
  would write it again. A fix to a script is its own `fix(<scope>):` commit.
- After any fix, run `just lint` again. Repeat until it is green or the
  problem is clearly out of scope, then stop and report.
- Anything you cannot fix safely, such as a broken Brewfile dump, a wrong
  backup or a machine-state finding, goes in the report and is left
  uncommitted.

## 5. Commit — small, semantic, private first

Conventional commits as in `docs/git-workflow.md`, one concern per commit,
matching the existing history.

**a. Inside `private/`**, one commit per area that changed:

```bash
git -C private add -- claude/   && git -C private commit -m "chore(claude): backup work and personal profiles"
git -C private add -- codex/    && git -C private commit -m "chore(codex): backup"
git -C private add -- grok/     && git -C private commit -m "chore(grok): backup"
git -C private add -- orca/     && git -C private commit -m "chore(orca): backup bots"
git -C private add -- preferences/ && git -C private commit -m "chore(preferences): backup app preferences"
git -C private add -- launch-agents/ && git -C private commit -m "chore(launch-agents): backup"
```

Name only the profiles that actually changed, and skip areas with no
changes. Untracked files you did not expect in `private/` should be shown to
the user before you add them.

**b. In `~/.dotfiles`**, one commit per concern, explicit paths only:

| Change | Message |
| --- | --- |
| `homebrew/$host` | `chore(homebrew): backup $host` |
| `config/nvim/lazy-lock.json` | `chore(nvim): update plugins` |
| `config/mise/mise.toml` | `chore(mise): upgrade packages` |
| `pi/agent/...` state/version files | `chore(pi): <what changed>` |
| your script fixes | `fix(<scope>): <what was wrong>` |
| regenerated shell config + spec | `fix(shell): regenerate …` or the spec's own scope |
| the `private` pointer, **last** | `chore: update private submodule` |

The submodule pointer commit goes last, after every `private/` commit, so
it points at the final private HEAD. Let the pre-commit hook run on every
commit.

## 6. Push — only on an explicit yes

Show the user exactly what would go out:

```bash
git -C private log --oneline origin/master..master
git log --oneline origin/master..master
```

Also list what was **left uncommitted** and why, and every finding that
needs their action. Then ask in so many words: "Push these N private and M
dotfiles commits to master?" On yes:

```bash
git -C private push origin master   # first, so the new pointer resolves
git push origin master
```

If a push is rejected, do not force it and do not rebase on your own. Report
it, because another machine pushed in the meantime.

## 7. Report

Keep it short and give these in order:

1. What was committed (both repos, commit subjects) and whether it was pushed.
2. Regressions found and how each was fixed.
3. What was left uncommitted, and why.
4. Findings that need the user, each with the command that fixes it (for
   example `brew reinstall xz`, `mise` registry errors, a wedged SSH agent).
