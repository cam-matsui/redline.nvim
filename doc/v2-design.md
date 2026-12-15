# Redline v2: native review contracts

## Product specification

- `:Review` reviews HEAD against the current working tree, including staged, unstaged, untracked, and unsaved edits. `:Review branch <ref>` retains merge-base-to-working-tree behavior.
- `:Review commit <ref>` uses the first parent (or empty tree for the root commit). `:Review range A..B` uses A as the baseline and B as the tip; A must be an ancestor of B. Historical edits live unstaged at the correct tip in a review worktree. Never switch, stash, stage, or reset the caller's checkout.
- A PR review opens a pinned, isolated checkout of the real PR head (not GitHub's simulated merge). It displays the GitHub comparison and existing conversations. `:write` is a normal, nonblocking write, then eligible saved edits are synchronized to the viewer's **pending** review. Manual review comments and replies queue on composer confirmation. Only explicit submission publishes pending review feedback. Explicit edits or deletions of existing remote comments and resolution changes act directly on GitHub.
- The code window is a normal Neovim window and source buffers have real filenames. Navigation, filetype, LSP, plugins, search, editing, undo, and write hooks belong to Neovim. Dependencies are not automatically installed in a review checkout. Out-of-workspace navigation is allowed, but such files are never uploaded.
- Inline is the default, `<leader>rd` toggles the optional comparison, and the file navigator is on the right. `<leader>ro` opens target metadata, including CI and native GitHub stacks when available. Keep ordinary editing keys untouched. GitHub activity is shown in the modal, panel, or a non-focusable status chip.
- An unavailable server must never prevent a file save. Workspaces containing changes and pending intents survive closing. The existing agent export format and repo-relative export destination stay supported.

## Shared contracts

- **Target:** `{kind, root, base_oid?, head_oid?, pr?}`. `root` is the caller's repository root (if available); the workspace root is separate. A PR identity includes host, repository, number, GraphQL node ID, head OID, and base OID. A review revision is pinned until explicit advancement.
- **Workspace:** `{root, head_oid?, managed, key}`. A workspace never switches revisions behind a session. Worktree data is persistent. Review paths are validated, repo-relative paths and resolved beneath this root; files outside the root and symlink escapes are not eligible for draft synchronization.
- **File entry:** `{path, old_path?, status, additions, deletions, binary?}`. `path` is the postimage identity; `old_path` identifies a renamed preimage. Missing content is different from an empty file.
- **Snapshots:** `BASE` is comparison preimage, `HEAD` is pinned target, `SAVED` is a captured write, `BUFFER` is live text. Only `HEAD → SAVED` produces automatic PR drafts. A line map returns `nil` for deleted or rewritten lines. Coordinates exposed by review models are 1-based, closed ranges; Neovim buffer indices are converted at the renderer boundary.
- **Thread/comment:** canonical path/side/range and original revision never change because of local buffer edits. Projected display locations are separate. Remote thread, comment, and review node IDs have distinct meanings. Published, pending, and local describe publication state; resolved and outdated are independent. File-level, left and right line/range anchors are supported where GitHub permits them.
- **Sync:** one writer per PR and viewer; per-file desired state comes from successive successfully saved generations. Remote pending state is reconciled by owned IDs, and mutation intent is recorded before sending. Never assume a timeout means a write did not happen. Stop on ambiguous results or a changed comparison and require explicit recovery. Never use browser-created drafts as an automatic deletion target.
- **UI:** transport and diff providers do not render. UI observes session state, dispatches commands and shows activity tokens. Async results are applied only to the initiating session/generation. Source buffers, window options, and keymaps not owned by Redline remain under the user's control.

## Release gates

These are requirements, not a claim that every gate has passed. See the [acceptance report](v2-acceptance.md) for the evidence and open work.

1. Ordinary editing, LSP definition/hover, jumplist, and repository search work in both live and detached workspaces. A second tab may show the same buffer without becoming a review.
2. A native PR checkout can open a changed file, follow a definition to an unchanged file, return, edit, save, toggle split, and undo without touching the original checkout.
3. Mocked GitHub sequences converge after rapid saves, handle ambiguous outcomes without duplicate mutations, and preserve unrelated drafts. Stale PR heads pause writes.
4. Submission explicitly confirms the current pending review, including drafts added in the browser. No live mutations are run by CI.
