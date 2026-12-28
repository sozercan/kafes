# Kafes agent eval

This suite tests one tool decision at a time. Run it from the repository root
on macOS with Python 3.10+, zsh, Git, the pinned Rust toolchain via rustup,
Xcode and the shared autoreview helper installed under
`~/.agents/skills/autoreview`. The review fixtures use its real `--dry-run`
preflight and need a configured review engine.

```sh
python3 eval/run.py history
python3 eval/run.py reference
python3 eval/run.py baseline --model haiku
python3 eval/run.py project --model haiku
```

- **history** replays minimized bad inputs. It exits successfully only if every
  case fails with its recorded diagnostic. An unrelated error fails the replay.
- **reference** exercises known working inputs. Run both deterministic modes
  before testing prompt changes. Neither requests a model completion.
- **baseline** and **project** each send one batch of tasks to the signed-in
  Claude CLI. They use model quota. Each exits successfully only for a perfect
  score. Pin the same model and compare several runs. Use
  `--only exit loop artifacts` on any mode for a fast subset.

When an input fails, is missing or is unavailable, the runner checks the reference
input in a fresh directory. The Swift baseline uses `baseline_fix` (`release`)
because only the project offers `app`. Reference mode runs each input once.
A failed reference check, timeout, launch error or unexpected build failure
marks the case as `ERROR`. The runner excludes these cases from the score,
continues with the remaining cases and exits nonzero.
Resolve errors before comparing scores. The build fixtures ignore inherited
Cargo and SwiftPM output directories so test products and intermediate files
stay in the temporary checkout.

## Change an experiment

Both model profiles get [the base system prompt](system.md) and
[abridged tool descriptions](tools.md). Project adds the
[project prompt](project.md), [Claude instructions](../CLAUDE.md),
[agent instructions](../AGENTS.md), [skill](../.agents/skills/kafes/SKILL.md)
and the new [app test command](../scripts/test-app.sh). Edit one layer at a time.
The runner loads those files explicitly in a fresh directory with CLI
customizations disabled. Both profiles deny all tools, including those from
built-in MCP servers. The runner sends only the task text, IDs and prompt
layers. Keep those files free of private data.

Edit [cases.json](cases.json) to change a task, historical input, diagnostic
or reference input. Implement new tool behavior in [fixtures.py](fixtures.py).
Keep the choices and observed outcome independent of the reference answer.
Use synthetic paths, names and revisions. Never paste a transcript or execute
model-supplied shell commands.

The zsh cases check behavior with `zsh -f` after validating the input. For
`include`, grep must receive a literal `*.swift` pattern. Quoting just the star,
escaping it, or quoting the whole argument works. Both `--include=PATTERN`
and `--include PATTERN` are accepted. For `artifacts`, a single `*.status`
glob must match nothing in an empty directory and list both test files in
any order. An optional `./` prefix and qualifiers such as `(N.)` and `(DN)`
are allowed. The fixture limits qualifiers to a small set and rejects commands.

The first eleven cases run local programs in temporary directories. The Swift
fixture links a tiny Rust library, calls it from XCTest and checks that the app
script supplies an executable stand-in for the mock host. A failing test must
be excluded by the filter. The Rust fixture also detects missing tests
and overbroad filters. The other eight simulate host responses. No PR is
created, replied to or merged, no desktop session is opened and no cleanup
command runs. The score measures these decisions under supplied context.
It cannot establish tool discovery, completion of a long task, or live host
behavior. Historical and reference scores are fixture checks, separate from
model performance.

## Where the cases came from

The initial scan grouped failed tool outputs by diagnostic across retained
T3 threads on two hosts and cross-checked native Codex and Claude logs.
Counts below are distinct T3 threads with matching diagnostics. Repeated
attempts in one thread count once per row. Rows overlap. Native logs can
duplicate T3 so they do not add to these counts.

| Diagnostic family | Fleet | Kafes | Cases |
| --- | ---: | ---: | --- |
| zsh unmatched glob, including search patterns | 411 | 24 | artifacts, include |
| zsh read-only status | 13 | 5 | exit |
| Commands missing after assigning path | 9 | 1 | loop |
| Function declaration parse error | 30 | 2 | function |
| Tailing a missing file | 21 | 6 | logs |
| Missing PIL | 13 | 7 | capture |
| Extra Cargo test filter | 2 | 2 | rust |
| Missing core library | 4 | 4 | swift |
| Autoreview argument error | 4 | 1 | datasets |
| Autoreview rejected symlink | 1 | 1 | evidence |
| Invalid PR response parameters | 3 | 1 | respond |
| Invalid CI log parameters | 8 | 1 | check |
| Missing PR locator | 13 | 1 | unwatch |
| Head branch absent from worktrees | 11 | 3 | head |
| Head revision mismatch | 3 | 2 | revision |
| Standalone PR treated as a stack | 4 | 1 | stack |
| Desktop helper logged out | 84 | 35 | desktop |
| Removal safety check | 55 | 4 | scratch |

These are signals for selecting cases. A failed command can be a useful
probe, a genuine test failure or a review finding. The desktop and scratch
cases test the response to a constraint. The single symlink incident is a
companion to repeated review input errors. Product bugs, intermittent service
failures and general missing-file errors without a stable cause were excluded.
