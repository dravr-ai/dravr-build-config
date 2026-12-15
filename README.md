# dravr-build-config

Shared build configuration, lint rules, and architectural validation for all dravr-* Rust projects.

## Quick Start

```bash
# Add to your repo
git submodule add https://github.com/dravr-ai/dravr-build-config .build
bash .build/ci/bootstrap-repo.sh   # hooks, submodule auto-sync, shared skills

# Symlink configs
ln -sf .build/cargo/clippy.toml clippy.toml
ln -sf .build/cargo/rustfmt.toml rustfmt.toml
cp .build/cargo/rust-toolchain.toml rust-toolchain.toml   # a copy, never a symlink (see Rust toolchain pin)

# Run validation
.build/validation/validate.sh

# Import the shared AI-agent discipline rules: add this line to your CLAUDE.md
#   @.build/docs/AGENTS_DISCIPLINE.md
```

## Structure

- `cargo/` — Canonical Cargo lint config, clippy.toml, rustfmt.toml, deny.toml, and `rust-toolchain.toml`, the fleet's one Rust pin
- `validation/` — Architectural validation script (`validate.sh`, which holds the rules themselves), `test-module-lines.sh`
  (the unit-test filter its scans share, see Extending), and
  `satellite-pre-push-validate.sh`, the pre-push gate every satellite runs (see below)
- `hooks/` — Git hooks (pre-commit, commit-msg, pre-push); `ai-attribution.sh` holds the rules the last two share
- `ci/` — Reusable CI helpers, plus `bootstrap-repo.sh` and `savoir.sh` (see below)
- `.github/workflows/` — reusable workflows every satellite calls: `release-crate.yml`,
  `notify-release.yml` and `deny.yml` (see below)
- `docs/AGENTS_DISCIPLINE.md` — Shared architectural discipline rules for AI agents, imported
  (`@.build/docs/AGENTS_DISCIPLINE.md`) by each repo's `CLAUDE.md`, never copied
- `skills/` — Claude Code skills shared across repos, linked into your `.claude/skills/` by
  `bootstrap-repo.sh`; `skills/lib/` is the shell library the worktree skills source (see below)
- `vendor/llm-registre/` — submodule: the [llm-registre](https://github.com/dravr-ai/llm-registre)
  limitation-register gates, run by `validate.sh`

## Private agent knowledge (`ci/savoir.sh`)

A repo whose `.gitignore` lists `.savoir/` keeps its rules, skills and subagent definitions in
the private `dravr-ai/dravr-savoir`, cloned at `.savoir/`. Its `CLAUDE.md` imports
`.savoir/<repo>/AGENTS.md`, and `.claude/skills`, `.claude/agents` and `.claude/rules` are
symlinks into `.savoir/<repo>/`. It is a real clone, not a sibling: Claude Code silently drops
a `CLAUDE.md` import that leads outside the working directory.

`savoir.sh sync` clones `.savoir/` or fast-forwards it — never over local edits — and says
`AGENT KNOWLEDGE ABSENT` when it cannot; a cloud session's attached `../dravr-savoir` is the
fallback source, read from its `main` only and kept as the remote `sibling`, while `origin`
stays dravr-savoir so a push from `.savoir/` never lands in the sibling; `status` names an
origin that is not dravr-savoir on GitHub. `bootstrap-repo.sh` runs it at session start and `create-worktree.sh` runs it
for a new worktree, which matters because imports are read before any SessionStart hook: a
clone made by the first session's hook only serves the second. A repo that has not opted in
gets no output and no clone.

## Keeping `.build` in sync (`ci/bootstrap-repo.sh`)

Git does **not** update a submodule when you pull the superproject unless
`submodule.recurse` is set. A pull that advances the `.build` gitlink therefore leaves
`.build/` at the old revision, and everything resolving *through* it degrades silently:
`core.hooksPath` finds no hooks (so commits and pushes run unvalidated and look clean),
`validate.sh` loses the register gates, and any `.claude/skills` symlink into
`.build/skills` dangles — a dangling skill symlink raises no error, the skill simply
stops existing.

`bootstrap-repo.sh` is the cure and the vaccine. It sets the git config that makes
future pulls self-heal, then repairs the current checkout:

| Setting | Effect |
|---|---|
| `submodule.recurse=true` | pull/checkout/switch/merge/rebase/reset update `.build` |
| `fetch.recurseSubmodules=on-demand` | a moved gitlink fetches the commit it now points at |
| `push.recurseSubmodules=check` | refuses to push a gitlink whose `.build` commit is not on the remote |
| `core.hooksPath=.build/hooks` | hooks resolve, in worktrees too |

It then checks out a missing or stale submodule (nested `vendor/` included), symlinks
every `skills/` directory holding a `SKILL.md` that this repo does not already define, and
reports dead symlinks and missing hooks. It **never** moves a `.build` that is dirty or on a branch — it warns
instead — and it always exits 0, because a session-start hook that fails tells you
nothing useful.

Wire it into `.claude/settings.json` as a `SessionStart` hook. Every guard in that
one-liner is load-bearing, because a script that lives inside the submodule cannot
be the thing that checks the submodule out:

- `[ -f .build/ci/bootstrap-repo.sh ]` — a `.build` pinned *before* this script
  existed cannot run it, so the fallback must check out the pinned revision first.
- `[ -e .build/.git ]` — **required before the `symbolic-ref` test.** On an
  uninitialized submodule `.build/` is an empty directory, so `git -C .build`
  silently walks up and answers about the *parent* repo, which always has a branch.
  Without this test the branch guard misfires exactly when `.build` is missing
  entirely — a fresh clone or a new worktree, the cases that most need repairing.
- `symbolic-ref` — skips the checkout when `.build` really is on a branch, so
  in-progress work there is never detached.

```json
{
  "hooks": {
    "SessionStart": [
      { "matcher": "", "hooks": [ { "type": "command",
        "command": "[ -f .build/ci/bootstrap-repo.sh ] || { [ -e .build/.git ] && git -C .build symbolic-ref -q HEAD >/dev/null 2>&1; } || git submodule update --init --recursive -q 2>/dev/null; [ -f .build/ci/bootstrap-repo.sh ] && bash .build/ci/bootstrap-repo.sh || true"
      } ] }
    ]
  }
}
```

### The rewind guard

`bootstrap-repo.sh` keeps a *pull* from leaving `.build` behind. It cannot help with the
other direction: a **squash merge from a branch forked before a `.build` bump** carries
that branch's older gitlink and records it over the newer one. Nothing fails — `.build/`
just becomes the old revision, and everything resolving through it degrades in the silence
described above. On 2026-09-02 that removed the `carnet` skill from eight of nine live
Claude Code sessions for three hours; the only symptom was a `DEAD symlink` line in the
session-start banner.

So `hooks/pre-commit` refuses a commit that moves a submodule pointer to an **ancestor** of
the current one:

```
❌ .build would move BACKWARDS 1 commit(s):
     dbbb7eae  →  19315089
   Keep the newer pointer:
     git restore --staged .build && git submodule update --init --recursive .build
```

A deliberate rollback stays possible — stage the submodule by itself and the guard warns
instead of refusing. When the submodule is not checked out the direction cannot be
determined, and the hook says so rather than passing quietly. `hooks/test-pre-commit.sh`
makes every one of those paths fire.

## Satellite pre-push gate

`hooks/pre-push` looks for `scripts/ci/pre-push-validate.sh`. When a repo has one, the hook runs
no gate of its own and admits a push only when `.git/validation-passed` holds
`<unix time> <sha>` naming HEAD and under 15 minutes old. When it has none, the hook falls back
to an inline gate that clippies only the changed crates and never runs a test.

Every satellite therefore carries that script as a thin wrapper around
`validation/satellite-pre-push-validate.sh`, so one gate serves them all:

```bash
#!/bin/bash
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
GATE=.build/validation/satellite-pre-push-validate.sh
if [ ! -f "$GATE" ]; then
    echo "BLOCKED: $GATE is missing. Run: git submodule update --init --recursive .build"
    exit 1
fi
SATELLITE_FEATURES="--features all-channels" exec bash "$GATE" "$@"
```

A push that changes only prose and agent config (`.md`, `.claude/`, `.build`, `.gitignore`,
`LICENSE*`) skips that gate. A repo whose validation reads some of those paths, such as prompts
kept as Markdown, lists them in `scripts/ci/pre-push-gated-paths`: one extended regex per line,
`#` starting a comment line. The file can only narrow the skip, and an unreadable file or an
invalid pattern gates every push. A repo on the inline gate has no use for it: that gate reads no
Markdown.

The `.build` gitlink pins a commit, so a satellite gets the gate, and any later change to it,
only when its `.build` pointer moves to a commit that has it.

| Tier | Runs |
|---|---|
| toolchain | refuses a cargo older than 1.97, which would ignore `build.warnings` |
| 0 | `validation/validate.sh` (the hook's inline tier, which the marker path skips) |
| 1 | `cargo fmt --all -- --check` |
| 2 | `CARGO_BUILD_WARNINGS=deny cargo clippy --workspace --all-targets $SATELLITE_FEATURES` |
| 3 | `cargo test --workspace $SATELLITE_FEATURES` with warnings denied; a run where no test ran fails |

`SATELLITE_FEATURES` defaults to `--all-features`; set it to what the repo's CI passes. Any earlier
marker is deleted first, so only a run that passed every tier leaves one.

Rust compiles never run on the Mac (ChefFamille, 2026-12-11), so Tiers 2 and 3 do not compile by
default. A cloud session (`CLAUDE_CODE_REMOTE=true`, or `CLAUDE_CODE_REMOTE_SESSION_ID` set) is where
they do: the gate compiles and tests there, on any branch or a detached HEAD, before it reads a proof
or defers. Its verdict is the one recorded as `satellite-gate`, and the change under test is applied
uncommitted on top of HEAD, whose tree is all a branch-CI proof judges.

Everywhere else the first of these that holds settles them, and with none the gate refuses and names
the remedies:

1. **A cloud CLEAN of this whole gate on exactly HEAD's tree**, recorded with
   `validation/remote-verdict.sh`, the one verdict script dravr-platform uses too:
   - `remote-verdict.sh patch <merge-base>` is the diff to send, and `sent <sha> <scope>` notes
     what was sent with it. A satellite's `.claude/remote-trigger.json` names both as
     `patch_command`/`sent_command` with `default_label: satellite-gate`, so the platform's
     remote-trigger skill builds the run.
   - The cloud applies the patch and runs `scripts/ci/pre-push-validate.sh`, which needs no
     variable added to compile there.
   - On `VERDICT: CLEAN`, `record <sha> satellite-gate` pins it to the tree that was built, with
     the scope and the cargo features. It refuses a sha that is not this checkout's patch, a
     scope never sent with it, so a narrower `--cmd` run is never recorded as the gate, and a base
     other than the one `sent` noted beside them: a rebase over main keeps the patch bytes.
   - A run that follows main (a policy with `follow_main: true`, carnet#2114) builds the patch again
     on each new main tip until main holds still and reports that tip as `FINAL_BASE`. Rebase onto
     exactly that commit, then `record <sha> <scope> --base <FINAL_BASE>`: it rebuilds FINAL_BASE
     plus the patch `sent --patch` kept and records only when the working state is that tree. It
     takes the full commit id, never a ref; it refuses a patch that moves a submodule, which the
     run's `git apply` leaves at FINAL_BASE's commit, and a FINAL_BASE that does not descend from the
     base `sent` noted.
   The gate trusts it only while HEAD's tree, and the working tree, are that tree.
2. **Green branch CI on a commit with HEAD's tree**, read by `validation/branch-ci-proof.sh check
   gate` against the repo's `scripts/ci/branch-ci-proof.tiers`: one tab-separated
   `gate <workflow file> <job> <step>` row per job and step that runs clippy or the tests. Only a
   completed push or `workflow_dispatch` run (private-ci.sh's) whose every named job and step succeeded
   counts, and any API failure proves
   nothing. A repo without the file has no branch-CI proof. `validation/branch-ci-proof-table.sh` checks the
   table against the repo's workflow files, both ways; a repo that keeps a table runs it in its CI.
3. **`REMOTE_TRIGGER_LOCAL=1`** compiles both tiers here, only when ChefFamille asked for it.
4. **HEAD on a `feature/*` or `claude/*` branch** defers both tiers to that branch's CI. The marker
   then reads `<time> <sha> deferred`, and `hooks/pre-push` admits it only for a push whose every
   destination is a `feature/*` or `claude/*` branch: landing the tree on main needs proof 1 or 2,
   which the re-run gate finds once that CI is green.

The inline gate (a Rust repo with no wrapper) follows the same rule without the proofs: a push to
`feature/*` or `claude/*` branches leaves clippy to their CI, anything else is refused unless
`REMOTE_TRIGGER_LOCAL=1`, in a cloud session too. A repo gets the proofs by adopting the wrapper.

`validation/test-satellite-pre-push-validate.sh` makes every tier fire on a throwaway crate, every
proof stand in or refuse, and the hook admit each marker only where it may;
`validation/test-branch-ci-proof.sh` drives the proof against a stub GitHub.

## Rust toolchain pin

The fleet builds with one Rust: the `channel` in `cargo/rust-toolchain.toml`. Every Rust repo
keeps its own copies of it, and `validation/validate.sh` fails a repo where any copy differs:

| Copy | Must be |
|---|---|
| `rust-toolchain.toml` (required) | `channel` = the pin |
| `dtolnay/rust-toolchain@<ref>` anywhere under `.github/` (workflows and composite actions) | `@<pin>`; `@stable`, `@master`, `@nightly` float |
| a `toolchain:` input, `rustup default/install <x>`, `cargo +<x>` under `.github/` | the pin |
| `FROM rust:<tag>` in any Dockerfile | `<major.minor>-…` or `<pin>-…` of the pin; `rust:1`, `latest`, `slim` float |
| `rust-version` in a `Cargo.toml` | the pin's `major.minor` (or the full pin); required in every `[package]` not marked `publish = false` |

The repo file is a copy, not a symlink: rustup reads it before `.build` is checked out, and a
symlink into a missing submodule dangles without an error. Because the check lives in
`validate.sh`, it runs in the pre-push hook (a Dockerfile, `.github/actions/` or bare `.build`
change triggers it) and in every consumer's CI.

**Bumping the pin:**
1. Here: change `channel` in `cargo/rust-toolchain.toml` and the `dtolnay/rust-toolchain@` refs
   in `.github/workflows/` (`test-validate.sh` fails until they match). Land it.
2. In each repo, one commit: move `.build`, then update every copy the check names. Run
   `.build/validation/validate.sh` to list them; it passes when none is left. Fix the new
   clippy lints the release brings in the same commit.

The repo that is not bumped stays green on its old `.build` until its next `.build` move, which
names every stale copy.

## No AI attribution

A commit credits only the human who makes it. `hooks/commit-msg` refuses a commit whose author
or committer (`git var GIT_AUTHOR_IDENT` / `GIT_COMMITTER_IDENT`) is named exactly `Claude` or
has an `@anthropic.com` address, and a message line matching `hooks/ai-attribution.sh`: a
Co-Authored-By for Claude or Anthropic, `Generated with`, 🤖, a `Claude-Session:` trailer, a
`claude.ai/code` link, or `noreply@anthropic.com`. It runs for `git commit` (with `--amend` and
after `merge --squash`) and for `git merge` itself, which never runs pre-commit. Cherry-pick,
revert, rebase and `commit --no-verify` run no commit hook, so `hooks/pre-push` judges again every
pushed commit that no remote has yet, lists each offending sha with the reason, and prints the
amend or rebase that fixes it; history already on a remote never blocks a push.
`hooks/test-attribution.sh` makes each path fire.

## Reusable release workflows

Every dravr-* satellite cuts its releases through `release-crate.yml` and announces them
through `notify-release.yml`, called at `@main` like dravr-tronc's `consumer-bump.yml`: a fix
here reaches every repo's next release with no pin to move. A public repo's workflows are
callable from the org's private repos. `test.yml` runs actionlint over both on every push.

`release-crate.yml` bumps the root crate and its lockstep members (their `[package]` version
and every `path` + `version` requirement one places on another), verifies the result, updates
only the workspace entries of `Cargo.lock`, prepends a `CHANGELOG.md` entry when the repo keeps
one, points the README's dependency snippets at the new version, commits, and pushes `main` and
the tag in **one `git push --atomic`**, so an orphaned tag cannot happen. It then publishes to
crates.io and creates the GitHub release.

| Input | Meaning |
|---|---|
| `bump` | `patch`, `minor` or `major` |
| `members` | member directories released in lockstep with the root crate |
| `publish` | crates to publish to crates.io, in dependency order; empty publishes nothing |
| `check` | a command the bumped tree must pass before it is committed |
| `ci_workflow` | refuse to release while main's latest run of this CI is not green (grant `actions: read`) |
| `private_git_deps` | resolve private dravr-ai git dependencies with the `RELEASE_PAT` secret |
| `tag` | republish an existing tag to crates.io: no bump, no commit, no GitHub release |

Secrets: `CARGO_REGISTRY_TOKEN` (with `publish`), `RELEASE_PAT` (with `private_git_deps`).
Outputs: `version` (no `v` prefix) and `prev_tag`. The caller grants `contents: write`, and keeps
its repo-specific jobs (binaries, images, Homebrew) behind `needs:` on the calling job.

```yaml
jobs:
  release:
    uses: dravr-ai/dravr-build-config/.github/workflows/release-crate.yml@main
    with:
      bump: ${{ inputs.bump }}
      members: crates/dravr-foo-mcp crates/dravr-foo-server
```

`notify-release.yml` sends one `repository_dispatch` with `{ version, sha }`: the version without
its `v` prefix and the commit its tag names. Inputs: `event` (the receiving lane's event type),
`version` (empty announces the latest release) and `repository` (default
`dravr-ai/dravr-platform`); secret `DISPATCH_TOKEN`.

## Shared skills

`skills/` ships Claude Code skills every consumer exposes through a symlink in its
`.claude/skills/` (`bootstrap-repo.sh` creates the links; commit them). Each is a `SKILL.md`,
optionally with the script it wraps. A directory without a `SKILL.md` is not a skill and is
never linked: `skills/lib/worktree.sh` is the library the worktree scripts source, found
through each script's own path with every symlink resolved, so it works whether the script
runs as `.claude/skills/<skill>/…` or `.build/skills/<skill>/…`.

A skill only belongs here when more than one repo uses it. A submodule needs a second update
step to move, so a consumer can sit on the newest commit and still resolve the skill through a
stale `.build` — the symlink dangles and the skill silently stops existing. `carnet` was moved
out of here on 2026-09-02 for exactly that reason: it was only ever used by dravr-platform, so
the submodule bought nothing and cost that failure. Since carnet#890 it lives with the rest of
platform's agent knowledge in the private dravr-savoir, reached as `.claude/skills/carnet/`,
and `savoir.sh` takes the second step at every session start and loudly when it cannot.

| Skill | Purpose |
|---|---|
| `register-limitation` | file a limitation issue (through `carnet create`), write the `LIMITATION(registre#n)` marker, ledger a dark launch |
| `create-worktree` | a feature branch in its own worktree, with `.build` checked out (else no hook runs there), `.envrc`/`.mcp.json` copied when present, and the session's ownership stamp |
| `finish-worktree` | rebase onto `origin/main`, the repo's pre-push gate, push, CI; then `merge-and-cleanup.sh` squash-lands on `main` and removes the branch and worktree; `prune-stale-branches.sh` deletes leftover branches whose work is provably on `main` |

### Worktree skills

Every dravr repo lands work the same way — no pull request, a squash onto `main` — so the
scripts live here once instead of drifting per repo. Nothing in them names a repository:

- **Repo identity** — `owner/name` comes from `origin`'s configured URL (`gh repo view` when
  that is not a GitHub URL) and names the `gh run list --repo` command and the Actions link
  they print. A remote that is neither prints no link rather than a guessed one.
- **The gate** — `scripts/ci/pre-push-validate.sh` when the repo has one (the platform's own,
  or the satellite wrapper above). Without one, the scripts say so and the push runs
  `hooks/pre-push`'s inline gate; they refuse to push at all when that hook is not armed
  either (`git rev-parse --git-path hooks` has no executable `pre-push`).
- **Worktree layout** — `<parent of the main worktree>/<prefix>-<branch, / as ->`, where
  `<prefix>` is the main worktree's directory name. A repo whose worktrees carry another name
  commits a `.claude/worktree.conf`, read from the main worktree and never sourced:

  ```
  # Feature worktrees are <parent of the main worktree>/<prefix>-<branch>.
  prefix = pierre_mcp_server
  ```

  A repo that keeps its worktrees inside the checkout sets `dir`, relative to the main
  worktree, and the path becomes `<main worktree>/<dir>/<branch, / as ->` with no prefix.
  dravr-platform sets `dir = .claude/worktrees`, the folder Claude Code puts its own
  worktrees in, so every tree of the repo is in one place whichever account or session made
  it. The main worktree must git-ignore `dir`. A prefix must be one plain directory name and
  `dir` a relative path of such names with no `.` or `..`, or the scripts refuse them.
- **Hand-off** — `finish-worktree.sh` writes `<branch>|<worktree>` to
  `.claude/skills/.last-feature-branch` in the main worktree, where `merge-and-cleanup.sh`
  runs and reads it.

`merge-and-cleanup.sh` refuses when it is off `main` or outside the main worktree, when
uncommitted work in the main worktree overlaps the branch, when anything is staged there
(the squash commit takes the whole index), when local `main` cannot fast-forward to
`origin/main` or carries commits it lacks, and when `origin/main` moves during the gate or
the push is rejected — the squash then stays on local `main`, the recovery is printed, and
nothing is cleaned up. Cleanup runs only once the work is on `origin/main`, and the remote
branch is deleted last; a rerun after a squash landed by hand finds nothing to merge and
only cleans up. A squash that moves `.build` is validated on the new `.build`
(`git submodule update` before the gate), and a worktree carrying the submodule is
`deinit`ed before `git worktree remove --force`. Because that removal destroys whatever the
tree holds, it only removes the tree git has the branch checked out in (`feature/a-b` and
`feature-a/b` share a directory name) and only when the tree holds nothing a commit lacks,
its git-ignored `.savoir/` clone included (edits, or commits no remote has) — checked before
the squash, and again before the removal, where it stops with exit 3.

`skills/test-worktree-skills.sh` builds a throwaway `.build` from this checkout, a consumer
with a bare origin and a stub gate, and drives every path above through real hooks. It also
pins `skills/lib/worktree.sh`'s facts from both kinds of worktree — main versus current root,
the feature path, the hand-off file — and the ownership stamp that dravr-platform's
`bin/worktrees.sh` and the status line read.

Adopting them in a repo that carries its own copies:

1. Move `.build` to a commit that has them (`git -C .build checkout <sha>`, `git add .build`).
2. `git rm -r .claude/skills/finish-worktree .claude/skills/create-worktree` (and
   `.claude/skills/lib` where it exists): a real directory shadows the shared skill forever.
   Anything else that sourced the old `lib/worktree.sh` sources the **main** worktree's
   `.build/skills/lib/worktree.sh` instead — a worktree added by hand has an empty `.build`
   until its submodule is initialized — and a local test of that library goes, since
   `skills/test-worktree-skills.sh` covers it here.
3. `bash .build/ci/bootstrap-repo.sh`, then `git add .claude/skills/finish-worktree
   .claude/skills/create-worktree` to commit the two links.
4. When existing worktrees use another prefix, or the repo wants them inside the checkout,
   commit `.claude/worktree.conf` as above.

## Limitation register

`validate.sh` runs the llm-registre gates: deferral prose ("is the follow-up", "not yet wired")
is banned unless the line carries a `LIMITATION(registre#n):` marker naming the limited item and
pointing at a filed issue, and dark-launched features need a `feature-phases.yaml` entry with a
review date. Point it at your tracker with a `registre.toml` at your repo root:

```toml
tracker        = "dravr-ai/carnet"
require_ledger = true
```

Those gates check a marker's shape. `limitation-gates.sh --verify-tracker` also checks that every
marker names an issue that exists on the tracker, is open, and carries the `limitation` label. It
reads the tracker over GitHub REST, so `validate.sh` never runs it at pre-push; a repo holding a
tracker read token runs it from a scheduled workflow instead.

Because it is a nested submodule, clone and CI checkout must be **recursive**
(`git submodule update --init --recursive`, `submodules: recursive` in actions/checkout).

## Extending

Create `validation-patterns.local.toml` in your repo root to add project-specific rules. Local rules extend (never weaken) the baseline.

### Unit tests in `src/`

`validate.sh`'s unwrap/expect/panic, mock and underscore-name scans skip a file's trailing
`#[cfg(test)] mod tests { ... }` through `validation/test-module-lines.sh`: a unit test's
`unwrap` is test code, exactly as it is under `tests/`. The filter assumes the Rust convention
(an inline test module, attached to a column-0 `#[cfg(test)]`, as the file's last item), and
`validate.sh` reports every file that breaks it as a warning and scans that file whole, test
module included, so a layout the filter would misread can only add matches, never hide one. A
filter or an rg that cannot run fails the validation rather than reading as a clean tree. A
repo that wants a broken layout to fail sets, in `validation-patterns.local.toml`:

```toml
[test_modules]
enforce_layout = true
```

A repo's own scans can reuse the filter: pipe `rg -n --with-filename PATTERN crates/*/src`
through `.build/validation/test-module-lines.sh`. `validation/test-test-module-lines.sh` pins it.

## cargo deny

Every dravr Rust repo calls `.github/workflows/deny.yml` from its CI, on push and on a weekly
schedule, since an advisory published against an unchanged lockfile reaches no push. The job
runs `ci/deny.sh` from dravr-build-config main: advisories, bans, licenses and sources against the
repo's own `deny.toml` when it has one, otherwise `cargo/deny.toml`. Run the same script locally
before pushing a dependency change.

An advisory ignore is a reviewed exception, not a silence. It needs a `deny.toml` of the repo's
own (a copy of `cargo/deny.toml` plus the exception), and a comment block above the entry that
says why it is safe and ends with `# Next Review: YYYY-MM-DD`. `ci/deny-review-dates.sh` fails
the job once that date has passed, so the exception is read again instead of outliving its
reason.
