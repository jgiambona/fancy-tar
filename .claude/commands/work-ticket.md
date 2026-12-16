---
description: Work a GitHub issue end-to-end — clarify, branch, implement, review (codex + gate), squash-merge to main, close the issue
argument-hint: "[issue number, e.g. 61] [--no-comment]  (blank = ask which issue)"
allowed-tools: Bash, Read, Edit, Write, Grep, Glob, Task, Agent, SendMessage, ListAgents, Skill
---

# Work a GitHub issue end-to-end

Takes a single GitHub issue from "open" to "merged into `main` and closed", to a fixed standard.
Adapted from beam-web2's `/work-ticket`. This repo differs from BEAM's in ways every step below
accounts for:

- **Issues live in GitHub** (`gh issue ...`), not Jira. There is no status field: the claim is the
  assignee plus a claim comment.
- **The repo is public.** Every issue, PR, comment and commit message can be read by anyone. That
  shapes the security rule (step 6) and what a claim comment may say (step 1).
- **One long-lived branch, `main`**, linear history. PRs are squash-merged.
- **No PR-triggered CI.** `release.yml` runs on `v*` tags and `homebrew.yml` on published releases.
  The hosted-CI gate is N/A; local test runs on macOS and in a Fedora container replace it (step 4).
- **No `/review-pr` or `/codex-review` command here.** Their passes are written out in step 6.

**Arguments:** `$ARGUMENTS` — the issue number (e.g. `61`), plus an optional `--no-comment` flag. If
no number is given, ask which issue before doing anything else (`gh issue list` helps Jason pick). By
default the review gate posts its result to the PR (step 6); `--no-comment` suppresses that.

**Your first text after the issue loads names the issue. No exceptions.** As soon as
`gh issue view` returns (step 1), and before any code read or progress line, print:

```
**#<n>: <issue title>**
<Two or three plain sentences: what the issue asks for, and why.>
```

Several sessions may run at once, and Jason tells them apart by this header. **The header is not a
stop point:** make the next tool call in the same reply and carry on with step 1. Stop only for step
1's claim conflict, step 2's questions, or step 7's checkpoint. Repeat the bold title line at the top
of every message that stops for Jason, and put `#<n>` in the `header` chip of each
`AskUserQuestion`, because the dialog may be all he sees.

This is a full-lifecycle command with human checkpoints. Do NOT run it straight through to a merge:
it pauses for clarifying answers before building and for explicit authorization before merging.

**If resuming** (invoked again on an issue already in flight): detect where things stand before
acting. Does the branch exist (`git branch --list`)? Is a PR open (`gh pr list --head <branch>`, and
`gh pr list --search "<n> in:body"`)? Have the review passes run (look for the gate comment)? After
`git fetch origin`, does the local branch have commits its remote lacks
(`git rev-list --count origin/<branch>..<branch>`)? Continue from those, never from the remote head.
Pick up from the first incomplete step rather than restarting. Never re-branch or re-open a PR that
exists.

**One issue per session.** Every turn re-reads the whole conversation, so a second issue pays for
the first one's history on each step. If this session has already worked another issue, say so in one
line after the header and recommend `/clear` then `/work-ticket <n>`; carry on if Jason has asked for
several in a row. The issue, the PR, its gate comment and memory hold everything the next session
needs, so put decisions there rather than relying on the conversation. The exception is a security
finding: it never goes in public text (step 6), so tell Jason and get his decision on where to record
it before recommending `/clear`.

## Model policy

The main loop's job is judgement: understanding the issue, settling ambiguity, briefing, reading
diffs, verifying, and owning the PR, merge and issue. Bulk reading and editing are delegated work.

- **Session model above Opus (e.g. Fable): orchestrate only.** Locate with `Explore` and implement
  through a `general-purpose` subagent, both spawned at `model: "opus"` (steps 1 and 4).
- **Session model Opus or below: no delegation.** Implement in the main loop.
- **Opus is the floor.** Never spawn `sonnet` or `haiku` from this command.
- **Never delegate with `subagent_type: "fork"`.** A fork ignores the `model` override and runs on the
  session model.
- Review passes (step 6) stay on the session model: review is where the expensive model earns its
  keep.

## 1. Load and understand the issue

- **Check the tree first.** `git status` must be clean and `main` up to date with `origin/main`.
  Run `gh pr list` too: almost every change here edits `scripts/fancy_tar_progress.sh` and
  `tests/test.sh`, so an open PR on those files means this branch will conflict with it. Say so
  before starting; Jason decides whether to wait.
- Pull the issue: `gh issue view <n> --comments` (title, body, labels, state, assignees, every
  comment). Follow any issue or PR it references (`#N`) and read those too; issues here often build
  on an earlier fix. Then print the issue header (top of this command) before anything else.
- **Claim the issue**, so another session (or Jason's other machine) can see it is in flight:
  - **Closed:** do not claim it. Say so in one line and stop.
  - **Assigned to someone other than Jason**, or carrying a `Claimed by a /work-ticket session`
    comment newer than any release comment that is not from this session: do not work it. Stop and
    ask Jason (a claim conflict), quoting the newest claim comment so he can tell a live claim from a
    dead one. It is this session's own claim only if this conversation made it, or the branch the
    comment names is checked out in this worktree with commits past `main`.
  - **Otherwise:** `gh issue edit <n> --add-assignee @me`, then
    `gh issue comment <n> --body "Claimed by a /work-ticket session on branch <branch>, <date>."`
    The comment is public: name the branch and date only, never a local path or hostname. If either
    call fails, say so in one line and retry once.
- **Release the claim if you drop the issue** (only a claim this conversation made). If work stops
  for good before any change is pushed, remove the assignee you added and comment one line saying
  why, with no exploit or vulnerability detail. If it is dropped after a push, leave it assigned and
  say in the comment where the work stands. Waiting for Jason's answer at step 2 is not dropping it.
- Read the code the issue touches before proposing anything. To *locate* files and functions, prefer
  the read-only `Explore` agent (per the model policy); then read the parts you need yourself.
- **Reproduce first** when the issue claims broken behaviour: run the script and get the wrong
  output, exit code or file in front of you, on macOS and, if the issue is Linux-specific, in the
  Fedora container (step 4). If you cannot reproduce it, say so and ask rather than fix by
  inspection.
- Restate the issue in one or two sentences and name the files in play, so Jason can catch a misread.
- **Branch name:** `jgiambona/<short-kebab-description>` (match `git branch -a`).
- **Stay in scope.** Do exactly what this issue asks. Related work goes in the PR body's
  **Follow-ups** section (step 5) and is handled under step 9. A security finding never goes there:
  it follows step 6's security rule.

## 2. Clarify — one question at a time

Resolve every genuine ambiguity BEFORE writing code:

- **One question at a time.** Ask, wait for the answer, then ask the next. Never batch.
- **Multiple choice** via `AskUserQuestion` whenever the choice is enumerable.
- **State your recommendation first** (option 1, labelled "(Recommended)") with the trade-off, not
  just the pick.
- Only ask what changes what you build. For anything with a sensible default, pick it, say so in one
  line, and move on.

Behaviour choices users will notice (refuse vs. warn, a new exit code, a changed default, output
format) are Jason's, not yours. Ask.

## 3. Branch

- `git fetch origin && git switch main && git pull --ff-only`, then
  `git switch -c jgiambona/<name>`.
- Never `git add -A`; stage explicitly. No `.DS_Store`, no test output.

## 4. Implement

These standards hold whoever makes the edits; when delegated, they go in the brief.

- Small, focused changes; match surrounding style; one concern.
- **Portability is the main footgun.** The script runs on macOS (bash 3.2, BSD tar/sed/stat/date) and
  Linux (bash 5, GNU tools). No bash 4 features (associative arrays, `${x,,}`, `mapfile`), no
  GNU-only flags without a fallback, and check the GNU and BSD behaviour of any tool you call.
- **Names are hostile.** File names with spaces, quotes, leading dashes, newlines and trailing spaces
  have each caused bugs here (#50, #53, #55). Quote everything; use `--` before name arguments.
- **No silent fallbacks.** A step that fails must fail the run with a clear message and a non-zero
  exit, not produce a plausible archive.
- If the change adds or changes an option or user-visible behaviour, update all that apply:
  `--help` text in the script, `docs/fancy-tar.1`, `README.md`, `completions/`.
- If it changes what fancy-tar needs installed, update both `fancy-tar.spec` (Requires/Recommends)
  and `debian/control`, and replay the package build (below).
- **Tests** go in `tests/test.sh`. Every behaviour change gets a test, and a test for a fix must fail
  against `main`'s script: check that by running it against
  `git show origin/main:scripts/fancy_tar_progress.sh`. A test that passes either way is not
  coverage.
- **While working, run only the sections the change touches**: `bash tests/test.sh split names
  </dev/null` (`--list` prints the names). A partial run is for feedback and never counts as a suite
  result.
- **Run the whole suite on both platforms once the change is ready and committed**, on the head you
  send to review (step 6), not after each edit. Always give it stdin from `/dev/null` (`--self-test` otherwise
  blocks on a `read` prompt, because the Bash tool's stdin is an open non-TTY), and send the output
  to a scratchpad file, reading back only the result, failures and skips:

  ```bash
  bash tests/test.sh </dev/null
  ```

  and in Fedora, as root and as a normal user (some permission tests only bite as non-root):

  ```bash
  docker run --rm -v "$PWD":/src:ro fedora:latest bash -c '
    dnf -y -q install bash pv tar gzip bc gawk findutils coreutils gnupg2 openssl zip 7zip \
      perl procps-ng util-linux-script glibc-langpack-de >/dev/null &&
    cp -r /src /w && cd /w && bash tests/test.sh </dev/null &&
    useradd -m t && chown -R t /w && su t -c "cd /w && bash tests/test.sh </dev/null"'
  ```

  Add a package when a test is skipped for a missing tool. Report real results; a skipped test is
  not a pass, so name skips.
- **Packaging changes** (`debian/`, `fancy-tar.spec`, `scripts/build_deb.sh`, the workflows): replay
  the release job's package steps in the runner's own image (check "Runner Image" in a recent
  `release.yml` run log; `debian:stable` was not enough once), including its `dch` and its spec
  `Source0` sed.
- **Dependencies:** there are no package manifests, so npm/pip/composer audits do not apply. The
  dependency surface is `debian/control`, `fancy-tar.spec` and the GitHub Actions in
  `.github/workflows/`; check `gh pr list --label dependencies` and Dependabot alerts if the change
  touches them.

**Delegating the edits (session model above Opus).** Write the brief first: the restated issue and
its acceptance criteria, the files `Explore` found, every step 2 decision with its reasoning, the
footguns above, the test and both-platform requirements, and the scope boundary. Spawn one
`general-purpose` agent at `model: "opus"`. Do not run the suite in the main loop while it runs (it
writes `test-tmp/` and `test.*` in the repo root). On return, read the actual `git diff` and re-run
the affected sections yourself, then both whole suites once the change is committed and ready; report
those results, not the agent's. A one- or two-line change is not worth a
brief: make it in the main loop and say so.

## 5. Open the PR

- Push the branch and open the PR against `main` (`gh pr create --base main --draft`). The draft
  flag signals "not ready" while the reviews run; there is no CI cost either way.
- **Link the issue:** start the body with `Fixes #<n>.` when the PR resolves it, or `Part of #<n>.`
  when it does only some of it (GitHub closes the issue on merge for `Fixes`).
- Write the body for a reader who has not read the diff, matching recent PRs (#56, #58, #59):
  - **What**: what was wrong, what the change does, and any behaviour a user will notice.
  - **Tests**: what was added, and which new tests fail against `main`.
  - **Follow-ups**: related work noted so far, or "none". Keep it current through step 6.
- Commit messages: imperative summary line, body if needed, no emoji.

## 6. Review passes

Each pass is a sub-step of this command, not a separate task: when a pass finishes, go straight on
to the next in the same turn. The only stop points are step 2's questions and step 7's checkpoint.
If Jason has explicitly authorized merging this PR ("merge when clean"), step 7 becomes a report and
you continue to step 8 once the gate is clean, unless something below says it still stops.

**Pin the reviewed head** before any pass: `REVIEWED_SHA=$(git rev-parse HEAD)`, pushed, and equal to
`gh pr view <n> --json headRefOid`. Every finding and the merge are scoped to it. If the head moves,
rerun the passes whose files changed and say which SHA the verdict covers.

1. **Codex (cross-model second opinion).** Optional by availability: if `command -v codex` fails,
   or the run fails to authenticate, skip it, say so in one line, and do not substitute another
   model. Otherwise run it in the background (it takes minutes):

   ```bash
   codex exec --sandbox read-only -c model_reasoning_effort="high" \
     -o <SCRATCHPAD>/codex-<n>.md \
     "Review the change on this branch: git diff origin/main...HEAD. It is a bash archiving tool
      that must run on macOS bash 3.2 with BSD tools and on Linux with GNU tools. Report real
      defects only: wrong behaviour, portability breaks, quoting or hostile-file-name bugs, silent
      failures, security issues, tests that pass without the fix. For each: file:line, what goes
      wrong, and the input that triggers it." </dev/null
   ```

   A run that exits zero with an empty output file is a failed run, not a clean one. Verify every
   finding against the real code before acting on it.

2. **The gate.** Its size follows the risk of the diff. Choose it before the first pass and name it,
   with the reason, in the gate comment and at step 7.

   - **Full gate:** Codex and every pass below. Use it when the diff touches any of these:
     - encryption or passwords, splitting, hashing or `--verify`;
     - which files go into an archive, or anything that writes, replaces or deletes a file;
     - anything that builds or runs a command from a name or an option (`eval`, `osascript`, the
       commands printed for pasting), signals a process, or runs in the user's shell (`completions/`);
     - the installers, packaging or release workflows;
     - how `tests/test.sh` chooses, runs or reports its tests (adding or editing a test is not this);
     - the rules in this command.

     Use it too when the diff changes more than about 100 lines outside tests and docs, when Jason
     asks, and whenever you are unsure.
   - **Light gate, everything else:** Codex (pass 1), **Bugs**, **Issue coverage** and **Suites**,
     plus your own check that the new tests fail against `main`'s script. Leave out the separate
     security, silent-failure, test-coverage and simplification passes, and say so in the comment. If
     Codex was skipped, run **Security** as well.

   **Choose again after every fix**, from the whole `origin/main...HEAD` diff, and move from light to
   full when the diff now meets the list above, or when a pass finds a security problem or a real
   defect in one of those areas. Never move from full to light. The passes this adds review the whole
   `origin/main...HEAD`, not the fix delta, and do not count as a re-review round. The reason given in
   public is only the area touched ("changes splitting"), never a security finding.

   Run the read-only passes in parallel; run the suites only when no agent is running.

   - **Bugs:** the `code-review` skill on the branch diff. Always pass the level: `medium` for
     ordinary changes and fix deltas, `high` for changes to encryption, splitting, hashing, or
     anything that writes or replaces the output file, `low` for docs-only. Never `max` unless
     Jason asks.
   - **Security:** the `security-review` skill. Scope its findings to what this diff introduces or
     makes reachable.
   - **Silent failures:** `pr-review-toolkit:silent-failure-hunter` on the changed files (a
     `general-purpose` agent with the same brief if the plugin is missing; say so). Tell it to
     report only, not edit.
   - **Test coverage:** `pr-review-toolkit:pr-test-analyzer`, report only, plus your own check that
     the new tests fail against `main`'s script (step 4).
   - **Simplification (report only):** a `general-purpose` agent asked for simpler or more
     idiomatic ways to do what the diff does, without changing behaviour. Its suggestions are
     optional.
   - **Issue coverage:** list each thing the issue (and its comments) asks for, and mark it done
     (where), missing, deferred, or unclear. An unclear or deferred item goes to Jason at step 7.
   - **Suites:** both runs from step 4 on `REVIEWED_SHA` (runs already made on that exact commit
     count), on a tree you checked is clean with `git status --porcelain` before and after.
   - **Hosted CI:** N/A (no PR-triggered workflow). Say so in the gate comment; never call it green.

   Address findings, then re-run only the passes whose input changed. While fixing, run the
   affected test sections; run the whole suites again once, on the final head. **Bound the
   re-reviews:** scope each to the fix delta (`<last-reviewed-sha>..HEAD`) and name the findings it
   fixes. **At most two re-review rounds**; if the second still finds real defects, stop at step
   7 rather than starting a third, even under "merge when clean". A head that moved only by a conflict-free rebase onto
   `main` gets a `low` re-review of `origin/main...HEAD` and does not count as a round.

**Triage in the main loop**, against `git show <REVIEWED_SHA>:<file>`: decide what is real. A real
defect a pass dropped as out of scope goes in Follow-ups. Fixes are made per the model policy (back to
the same implementer via `SendMessage` while its context applies, or in the main loop at Opus).

An errored or partial pass is not a pass: rerun it.

**Security findings.** This repo is public. A security finding is never written in the PR body, a
PR or issue comment, a commit message, or a new issue. One this diff introduces or makes reachable
blocks the merge: fix it on this branch, and describe the fix neutrally. One that exists on `main`
regardless is told to Jason only, in this session, with no exploit detail anywhere public; he decides
where it is recorded and what happens to it. Never route it to anyone else.

**Post the gate result to the PR** unless `--no-comment` was passed or a security finding is unfixed.
One comment, starting with `<!-- beam-review-gate -->`, edited in place on re-runs (find it with
`gh api repos/{owner}/{repo}/issues/<n>/comments` and PATCH it, rather than adding a second). Format,
as on #59:

```
<!-- beam-review-gate -->
## Review gate (full | light: <why>): passed at <short REVIEWED_SHA>

| Gate | Result |
|---|---|
| Hosted CI | N/A: this repo has no PR-triggered CI (release.yml runs on tags) |
| Test suite | macOS and Fedora (root and user) at <sha>: ... |
| New tests against main's script | ... |
| Codex (<effort>), re-reviews (<sha ranges>) | Fixed: ... Dismissed: ... (why) |
| code-review (<level>) | ... |
| Security, silent failures, test coverage, simplification | ... (light gate: not run, except Security if Codex was skipped) |
| Issue coverage (#<n>) | <each item>: done (<where>) |
```

The comment must describe the final head you are about to merge, never an earlier dirty run.

## 7. Checkpoint — authorize the merge

A clean gate is not merge authorization. Stop and report:

- the gate used (full or light, and why), the verdict per pass, and the Codex outcome (or that it
  was skipped, and why);
- the issue-coverage list, with each unclear item and each deferral put to Jason as a question;
- what was fixed vs. consciously dismissed;
- any security finding (never in public text), and whether the gate comment was withheld for it;
- the PR's Follow-ups list, so none is lost if the merge is declined;
- the suite results on the current head;
- if the diff changes what a user sees (messages, `--help`, the man page, exit codes, file names,
  manifest formats): the actual terminal output of a real run, not the source, and the wording you
  would change.

Then wait for an explicit go-ahead to merge **this** PR. A general "proceed" on earlier work does not
count. An unclear or deferred issue-coverage item stops here even under "merge when clean": only
Jason can drop part of an issue.

## 8. Merge to main

Only after explicit authorization:

1. **Revalidate the head:** `gh pr view <n> --json headRefOid,mergeable,mergeStateStatus`. If the
   head is not `REVIEWED_SHA`, do not merge; re-review the new head and ask again. Re-read the issue
   too: a new comment since the coverage check means re-checking coverage.
   Then `git fetch origin` and check that `main` has not moved past the reviewed base:
   `git merge-base --is-ancestor origin/main <REVIEWED_SHA>`. If it has, the squash would land a tree
   no suite has run on: rebase, push (`--force-with-lease`), then run both suites and the `low`
   re-review (step 6) on the new head. If the rebase had conflicts, treat the resolution as a fix
   instead: choose the gate again and rerun the affected passes at their normal level, scoped to how
   the PR's own changes differ from before (`git range-diff`), not to what `main` brought in. Update
   `REVIEWED_SHA`, and the gate comment under step 6's posting rule. Then ask Jason again, unless he
   said "merge when clean" and the rebase had no conflicts.
2. `gh pr ready <n>` if it is still a draft.
3. **Squash-merge with an SHA guard:**
   `gh pr merge <n> --squash --match-head-commit <REVIEWED_SHA>`.
4. **Confirm it merged before any cleanup:** `gh pr view <n> --json state,mergeCommit` must say
   `MERGED`. Only then delete the remote branch (`git push origin --delete <branch>`), and never
   while another PR is stacked on it. (A GitHub 500 followed by an unconditional branch delete once
   closed a PR unmerged.)
5. `git switch main && git pull --ff-only`, then compare the merged tree with the reviewed one:
   `git diff --quiet <REVIEWED_SHA> <merge SHA>`. If they are the same, the suites on `REVIEWED_SHA`
   already cover it. If they differ (`main` moved between the check and the merge), run both suites on
   the merge commit itself, not on whatever `main` is by then: there is no post-merge CI to catch a
   bad squash.

This is not a release. Do not bump the version, tag, or open a release PR unless Jason asks.

## 9. Close out

- Verify the issue closed (`gh issue view <n> --json state`); for `Fixes`, GitHub closes it on
  merge. If it did not, or the PR was `Part of`, close it or leave it open on purpose.
- Comment on the issue: the merged PR (`#<pr>`, merge SHA) and one line on what shipped, and that it
  ships in the next release.
- Update any linked issues the work resolved or affected; for a partial fix, leave a note rather
  than closing.
- Update docs a convention change touches. Record anything non-obvious and durable in memory.
- **Follow-ups last.** For each item in the PR's Follow-ups list, first search
  (`gh issue list --state all --search "<words>"`) and memory for an existing issue, then:
  1. **Ready to do next** if it needs no decision from Jason and isn't waiting on a release or a person:
     file or reuse an issue, reference this one, and list it in the Done report as ready for
     `/work-ticket <n>` in a fresh session. Do not start it in this one unless Jason asks. Its merge
     needs its own go-ahead; "merge when clean" on this issue does not cover it.
  2. **Add it to an open issue** that already covers it, in the body, not only a comment.
  3. **Otherwise file an issue** (`gh issue create`, with a `bug`/`enhancement`/`documentation`
     label), referencing this one.

  Security follow-ups never become public issues: tell Jason (step 6).

## Done means

PR squash-merged into `main`, the suite green on the merged tree (step 8), the issue closed with a PR-link
comment, related issues and docs updated. The Done report says plainly what landed, which follow-ups
are ready to do next, and for each of the others, where it was recorded and why it is not being done now.
