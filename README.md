# redline.nvim

Code review as a thin layer on your Neovim buffers. Open the codebase at the revision you're reviewing, rather than opening a copy of a patch in a separate editor.

- Independent inline diffs in ordinary Neovim splits, a changed-files tree, and an optional native side-by-side comparison.
- Real file buffers: use your own LSP mappings, `gf`, search, jumplist, editors, formatters, and undo.
- Review uncommitted changes, one commit, a contiguous range, or a GitHub PR.
- In PR reviews, an ordinary save syncs eligible edits as **pending GitHub suggestions**. Only explicit submission publishes a pending review. Editing or deleting an existing GitHub comment and resolving a thread are direct GitHub actions.

See the [acceptance report](doc/v2-acceptance.md) for tested workflows, limitations, and remaining live checks.

## Install

Requires Neovim 0.11+, Git, and an authenticated [`gh`](https://cli.github.com/) for PRs. No mandatory Neovim plugin dependencies.

```lua
return {
  'cam-matsui/redline.nvim',
  opts = {
    threads = { expanded = 'unresolved' }, -- default; also 'all' or 'none'
  },
}
```

With lazy.nvim, `opts = {}` uses the defaults. Without Lazy, pass the same options to `require('redline').setup()`. If you have a development checkout, you can instead point Lazy at it:

```lua
return {
  'cam-matsui/redline.nvim',
  dir = vim.fn.expand('~/dev/redline.nvim'),
  opts = {
    auto_refresh = true,
    export = { destination = '.redline/review.md', preamble = true },
  },
}
```

## Start a review

| Command | Comparison |
|---|---|
| `:Review` | HEAD → current checkout, with staged, unstaged, and untracked changes |
| `:Review branch main` | Merge base with `main` → current checkout |
| `:Review commit abc123` | First parent → commit (or empty tree for a root commit) |
| `:Review range A..B` | A → B, where A is an ancestor of B |
| `:Review commit` / `:Review range` | Pick a commit or inclusive endpoints |
| `:Review pr 42` / `:Review <url>` | Open the PR in a dedicated worktree (`:Review pr <url>` also works) |
| `:Review pr data 23` | Review PR #23 using the `data` checkout under `projects_root` |
| `:Review pr` / `:Review requests` | Pick a PR in this repository / your requested reviews |

Redline reuses your buffers in a working-tree review. Historical reviews reuse a clean checkout at the requested tip or create a persistent detached worktree. PRs always use an isolated worktree at the exact PR head. The review tab has its own working directory for search and navigation. If opening a PR without a matching clone, Redline asks before creating a managed clone.

### Review PRs across local projects

```lua
require('redline').setup({
  projects_root = '~/dev',
  repo_aliases = { ['example-org/main-service'] = 'backend' },
})
```

From `~/dev` or any subdirectory:

- `:Review pr data 23` uses the checkout at `~/dev/data`.
- `:Review https://github.com/example-org/main-service/pull/42` uses `~/dev/backend`.
- `:Review https://github.com/example-org/data/pull/117` uses `~/dev/data` without an alias.

For URLs, Redline checks the case-insensitive `owner/repo` alias first, then the directory matching the GitHub repository name, then your current checkout. It uses a local checkout only if a fetch remote matches the URL, and falls back to the managed-clone flow if none match. It never scans sibling projects. Each review opens in a new tab whose working directory is the isolated PR worktree, not the original checkout.

A worktree won't contain ignored dependencies from your main checkout. Use your normal toolchain to set up environments only for projects you trust; Redline doesn't install or copy dependencies or run project setup scripts. It doesn't switch, stage, reset, stash, or push your work.

## Review keys

The defaults leave ordinary editing keys such as `cc`, `P`, and `q` alone in source buffers. Bracket shortcuts don't replace existing mappings in review buffers. Set `keymaps = { brackets = false }` to opt out of Redline's bracket shortcuts, or `enabled = false` to provide your own `<Plug>(Review…)` mappings. With your leader mapped to Space, the two main keys are **Space r d** and **Space r o**.

| Key | Action |
|---|---|
| `<leader>rd` | Toggle side-by-side for the focused file; use Original to select deleted lines |
| `<leader>ro` | PR, commit, range, or checkout overview |
| `<leader>rf` | Focus / hide / reopen changed files |
| `<leader>rb` | Return to the selected review file after exploring |
| `]c` / `[c` | Next / previous changed section in this file; wraps in inline and split views (e.g. `3]c`) |
| `]f` / `[f` | Next / previous matching file in a review pane |
| `<leader>rn` / `<leader>rp` | Alternate file navigation |
| `<leader>rw` | Open the current PR in your browser (`:Review browse`) |
| `<leader>r?` | Show active review shortcuts (`:Review help`) |
| `<leader>r]` / `<leader>r[` | Next / previous comment |
| `<leader>rt` | Expand / collapse the thread under the cursor |
| `<leader>rT` | Expand / collapse all inline threads in this review |
| `<leader>rc` | Comment on a line or visual selection |
| `<leader>rg` | Compose an explicit suggestion for the visual range |
| `<leader>rr` | Reply to a thread |
| `<leader>re` / `<leader>rD` | Edit / delete a comment or draft |
| `<leader>rx` | Resolve / reopen the thread |
| `<leader>rs` | Preview and submit the pending review |
| `<leader>ry` / `<leader>rR` | Retry pending sync / refresh |
| `<leader>rX` / `<leader>rq` | Export local comments / close review |

In the file panel: `<Enter>` opens a file or toggles a directory, `h`/`l` collapse/expand, `/` filters, `m` filters by CODEOWNERS, `u` shows unresolved threads, `d` shows drafts, `v` marks a file viewed, `a` clears filters, `?` shows help, and `q` hides the panel. `:Review list` includes outdated and file-level discussions. `:Review comment-file` creates a file-level comment.

Use `:split`, `:vsplit`, `Ctrl-w s`, or `Ctrl-w v` from a review pane for another inline view. Each pane can show a different file and keep its own cursor and scroll position. Two views of the same file share its real buffer, undo history, and discussions. Change and file motions act in the focused pane; choosing a file in the sidebar targets the last focused review pane.

Side-by-side mode uses one native Original/Updated pair per tab. Toggling it in another pane moves the pair to that file and returns the previous file to inline without changing the other panes' files. In inline view, deleted rows start at the same code column as the editable lines and scroll horizontally with them. In split view, the original pane uses red, the updated pane uses green, and unchanged code keeps your theme. Set `diff = { style = 'native' }` to use your theme's native diff highlighting, or `diff = { word_highlight = false }` to omit the stronger changed-text backgrounds. If another native diff is active in the review tab, Redline shows its inline view rather than joining that comparison.

The changed-files sidebar shows just the active shortcut for opening the full shortcuts pane (by default, `<leader>r?`).

The comment composer opens below the selected code when there is room, or moves above or shrinks to keep the code and expanded discussion visible where space permits. This applies to new comments, suggestions, replies, and edits. Confirm with `Ctrl-s` or normal-mode `Enter`. One `Esc` leaves insert mode; `q`, two `Esc` presses in normal mode, or closing the composer cancels.

## Thread display

Set `threads.expanded` in your plugin options to choose how GitHub discussions, pending suggestions, and local comments first appear:

| Value | Unresolved threads | Resolved threads |
|---|---|---|
| `'unresolved'` (default) | Expanded | Summary |
| `'all'` | Expanded | Expanded |
| `'none'` | Summary | Summary |

`<leader>rt` (`:Review toggle-threads`) toggles the discussion under the cursor. `<leader>rT` (`:Review toggle-all-threads`) expands all inline discussions across files if any are collapsed, or collapses them all otherwise. Remap these with `keymaps.toggle_threads` and `keymaps.toggle_all_threads`.

Manual choices are shared across panes and survive refreshes and file switches until you close the review. In `'unresolved'` mode, resolving a thread collapses it and reopening it expands it unless you set its display manually. Narrow panes show a summary without changing your choice. File-level and outdated discussions remain available through `:Review list`.

## GitHub drafts and updates

Open **`<leader>rs`** or `:Review submit` to review everything in one window. It shows your account, the pinned commit, pending GitHub comments (including browser drafts), and any local-only files that won’t be sent.

- Use `j`/`k` to scroll or `Tab`/`Shift-Tab` to jump between actions. Press `Enter` on a verdict to select it.
- Press `i` to write the summary. `Esc` returns to the form. To change a pending comment, press `e` on it and `Ctrl-s` to save just that draft.
- **Press `Enter` on `[ Publish review · … ]` to publish.** Selecting a verdict or editing text never publishes. Use `q` to close the form without publishing. After GitHub confirms publication, Redline closes the review tab and reports the verdict. Failed or unconfirmed submissions leave the tab open, as do unsaved edits made while sending.

Redline rechecks the pending review before sending. Repeated submit commands reuse the open form, and an identical verdict and summary on the same commit are blocked when there are no new drafts. A new summary, different verdict, or new pending comments can be submitted as a follow-up. If the response is lost, Redline checks that review’s exact GitHub ID instead of sending it again.

Use `<leader>re` on a commented line. If several comments or replies are editable, Redline asks which one to edit. You can also press `e` on an editable comment in a discussion or pending review preview. Confirm with `Ctrl-s`. Editing a pending comment does not publish it. To change the code in an automatically generated suggestion, edit and save the source file; the comment editor changes its explanation only.

An unchanged suggestion keeps its ID. A new body updates that ID. When ranges move, merge, or split, Redline checks the replacements on GitHub before removing superseded drafts. You may see both versions while the operation is in progress; submission waits for reconciliation.

If an explanation would be lost, an external suggestion overlaps your edit, or a draft changes in the browser, open `:Review status`. Use `r` to reconcile, `gx` to inspect GitHub, or `q` to leave the conflict paused. `g` keeps GitHub’s version; `l` confirms the displayed local proposals when safe. Use `e` on a proposed item to edit its explanation before confirming. `p` previews the tracked file’s complete on-disk diff against the pinned head; use `:write {path}` in that preview to save it. These decisions do not overwrite source files.

Saving first writes the source file normally, then Redline converts eligible saved replacements into suggestions against the pinned PR head. A spinner indicates GitHub activity. Rapid saves converge to the most recent saved contents; saving an undo removes your corresponding generated draft. Unsaved edits and formatter changes made externally after a write aren't automatically sent. If the last captured file changes on disk, status and submission preflight ask you to inspect it and save again. Redline observes writes to the PR worktree while its review tab is open, including writes in other windows. A save of a buffer shared by multiple panes queues sync once. Redline does not upload edits in the original checkout.

Redline resumes an existing pending review for the authenticated account when the revision matches. `:Review status` reports queued, blocked, and unacknowledged operations; `:Review sync` retries recovery. If a request might have succeeded, Redline reads the pending review before deciding whether it is safe to continue. Edits outside supported GitHub patch ranges stay local.

If the PR changes, `:Review latest` opens the new revision without overwriting the old workspace. It can carry forward independent edits as unsaved changes for inspection; overlapping changes stay in the original worktree for manual resolution. The handoff list also checks existing drafts against GitHub and offers eligible translated comments for explicit copying. GitHub cannot move a pending review to a different commit. If an older pending review blocks new drafts, use `gx` to inspect it on GitHub, then `r` to recheck. Redline never discards it for you.

Use `:Review export-patch` to preview saved tracked changes and `:write {path}` in the preview to save a patch. The comparison starts at the pinned PR or historical tip, HEAD for a working-tree review, or the merge base for a branch review. It includes the whole tracked diff, not just unsynced hunks. Unsaved buffers and untracked files are excluded.

Reopening a PR or historical target reuses its managed worktree; re-opening the same pinned PR restores its local draft journal. Paths are under `stdpath('data')/redline` and `stdpath('state')/redline`. Redline doesn't automatically remove worktrees. Inspect changes before using Git's ordinary worktree cleanup commands.

Reopening the PR overview immediately shows the last successful PR details and stack from this review session while GitHub refreshes them. A failed refresh keeps the cached content visible. This in-memory cache is for display only. Use `s` to open a stack member, `R` to refresh details, and `gx` to open a contextual link (or the PR if the row has no link). Some GitHub fields may be unavailable depending on the host and permissions.

## Agent review workflow

Set `export = { destination = '.redline/review.md', preamble = true }` and `auto_refresh = true`. Run `:Review`, leave comments, then `:Review export`. Local replies and resolution state are stored outside the project and restored for the same workspace and comparison. Resolved threads are omitted from agent exports. Use `:Review list` to review, reply, edit, or reopen them. The export keeps the GitHub-style `path:line (SIDE)` headings and suggestion fences. Git-ignore `.redline/` if you use an in-repo export destination.

Run `:checkhealth redline` to verify dependencies. See [the v2 design contracts](doc/v2-design.md) for implementation and release gates. `make test` exercises GitHub writes using fixtures, not real PRs.
