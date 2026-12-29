---
name: kafes
description: Run focused Kafes checks and prepare evidence for local review or PR follow-up.
---

## Verify the changed behavior

- On macOS use `scripts/test-app.sh --filter TestClass` for the app. The package
  defaults to the release core. Building just the debug core leaves Swift
  looking in the wrong directory unless you set `KAFES_CORE_LIB_DIR`.
- For Rust use `cargo test --locked -p kafes-core --lib FILTER`. Run once per
  distinct filter. Check that the intended tests actually ran.
- In zsh, `status` is read-only and assigning to `path` changes PATH. Use
  names like `exit_code` and `checkout_dir`. Quote search patterns and use
  `*(N)` for optional files.
  Only read logs once their step has started and the file exists.
- For PNG dimensions on a stock Mac use `sips -g pixelWidth -g pixelHeight FILE`.
  If Atlas reports a logged-out helper, continue independent checks. Say which
  UI behavior remains unverified and retry after the session changes.

## Review and CI

When using autoreview, pass one `--dataset PATH` per unchanged evidence file.
The evidence flag is `--dataset` even for a single file. Use regular
repo-relative files. Check where a symlink leads before choosing
its in-repo target. Keep the review tool's own isolation and checks enabled.

For authorized T3 operations, check the installed tool schema before calling.

- `pull_request_create` requires the head branch to be checked out locally,
  even if it was already pushed. If `git worktree list` lacks that branch,
  arrange a clean checkout first. If another worktree already has the branch,
  pass its name as `head` directly. Never duplicate that checkout.
- For calls that default to the current PR, omit `number` to select it. For
  a different PR use an integer PR number and its repository.
- Bind revision-sensitive actions to the full reviewed head SHA. If it changes,
  inspect the new commits first.
  A stack merge requires explicit approval for all included layers.
- `pull_request_respond` takes `reviewThreadId`, `body` and `resolved`. Omitting
  the thread ID posts on the PR itself.
- For a named CI log request, supply both `check` (the exact check name)
  and `tailLines` (1–2000) to `ci_logs`. Omitting `check` selects failures.
- `unwatch_pull_request` needs `url` or both `repository` and `number`.
