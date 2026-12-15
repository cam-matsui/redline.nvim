# Redline v2 acceptance report

**Decision: ready for review, not certified for release.** The core editor workflow runs against real Git checkouts. Pending-review writes have been exercised with fixtures, **not** against GitHub. This report separates those results from the design goals in [v2-design.md](v2-design.md).

## Evidence by workflow

| Requirement | What has been exercised | Boundary |
| --- | --- | --- |
| Review working changes and a branch | A temporary repository with modified, deleted and untracked files, a modified buffer, refresh, remapping, and Markdown export. Branch mode uses the same local source with a merge base. | Not every index state, conflict, or rename combination has a fixture. |
| Review a commit or contiguous range | Root commit, direct ancestor comparison, detached checkout reuse, linked worktrees and preservation of the original index. | Picker endpoints are inclusive; explicit A..B excludes A. The picker shows up to 200 first-parent entries. |
| Open a PR and navigate the project | A real isolated checkout with fixture PR metadata and an in-process LSP; separately, a read-only GitHub run against this repository's native stack. | Other hosts, forks, submodules, and repositories needing project-specific bootstrapping need separate acceptance. |
| Preserve normal editing | Headless Neovim with real Pyright and Telescope, selected configuration, Gitsigns and NvimTree loaded. Definition, hover, jump-back, search, return, writes, undo, layout toggling and overview worked in a temporary Python project. | Not a full interactive startup with the user's config. Tree operations, diagnostics, other language servers and every formatter hook were not certified. |
| Inline review, optional split, file tree, overviews and activity | Headless layout, filtering, overview, focus and activity tests. Live read-only PR overview, stack member navigation, and return to the initial tab. | Visual quality across window sizes, fonts, themes and long sessions still needs a hands-on review. Deleted files can force the old side open. |
| Discussions and agent handoff | Local replies, resolution, reopen, stale anchors, Markdown output, thread rendering, GitHub query shapes and permission-aware actions. | Local persistence is per workspace and comparison. Remote comment changes and thread resolution have not been exercised on a live PR. |
| Automatic suggestions after writes | Real Neovim writes captured in a PR worktree; separate fixtures for patch eligibility, mapping, rapid saves, ownership, restart, account/head changes and lost responses. | GitHub's files API can omit patches or stop at 3,000 files. Unverified anchors stay local. Automatic suggestions are limited to regular text files up to 1 MiB and 15,000 lines. |
| Reconcile generated suggestions | The planner and synchronization tests cover unchanged, body update, create, move, merge, split, obsolete removal, and manual conflict decisions. | These eight paths have fixture coverage, not live mutation verification. A failed or ambiguous request can pause until inspected. |
| Preserve drafts across revisions | Fixtures translate verified ranges and replies, reject overlap and avoid copying known GitHub drafts. The handoff offers clean code changes as unsaved text. | No automatic retargeting of an older pending review. Keep the old workspace; handle blocked pending feedback on GitHub. The complete live handoff is untested. |
| Export edits | A tracked-file patch was checked and applied with Git to a clean checkout; Markdown remains separate. | Whole tracked diff only. Selecting individual hunks or including untracked files is not implemented. |
| Explicit submission | Fixtures cover pending contents including browser drafts, changed preview inputs, unsaved buffers, formatter drift, author-specific options, and recovery by exact review ID. | No live verdict was submitted. GitHub does not provide a transaction spanning preflight reads and the subsequent write. |
| Durable state | Journal tests cover restart, invalid JSON, revision conflicts, lock contention and a competing edit during queue delay. | A local file lock protects a journal update, not a network round trip or multiple machines. A lock left by a crash may require manual inspection. |

## Repeatable automated checks

- Run `make test` from the repository root. The suite uses temporary state/data directories and fixture GitHub writes.
- With Telescope and Plenary at the default Lazy paths, run `REDLINE_TEST_TELESCOPE=1 make test`. At the stack tip this passed **130 tests** on both Neovim **0.11.0** and **0.12.3**.
- Run `stylua --check lua/ plugin/ tests/` and `git diff --check`. CI also exercises stable, minimum, and nightly Neovim; nightly is advisory.

## Before release

1. On an authorized disposable PR, use a reviewer account distinct from the author. Add a browser draft, save an eligible edit, save an undo, and inspect pending IDs and bodies in the browser. Test a move, merge, split and external edit. Confirm nothing is published on save or close.
2. Advance the head with a pending review. Check that writes pause, old work stays intact, and only explicitly accepted handoff items reach the new revision. Test failure and recovery without discarding unrelated drafts.
3. Exercise cancellation and each allowed verdict with explicit permission to publish. Check the resulting review ID, commit, comments, summary and verdict on GitHub.
4. Run a full interactive review with normal plugins, diagnostics and asynchronous formatters enabled. Check the editor at narrow and wide widths, a second tab, a slow network and a realistically large PR. Confirm file search, tree browsing, keymaps and undo feel native.
