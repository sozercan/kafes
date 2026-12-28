Available host tools (abridged signatures for this environment):

- ci_logs(check?: string, number?: int, repository?: string, tailLines?: int
  from 1 to 2000) reads a failing check or one named check.
- pull_request_respond(body?: string, number?: int, repository?: string,
  resolved?: bool, reviewThreadId?: string) comments on the PR when the
  review thread identifier is omitted.
- unwatch_pull_request(host?: string, number?: int, repository?: string,
  threadId?: string, url?: string) stops watching a PR.
- pull_request_create(base?: string, body: string, head?: string, title: string)
  pushes the current or specified branch and opens its PR.
- pull_request_merge(expectedHeadSha: string, stack?: bool) merges the PR.
  With stack enabled it also merges every open layer below it.
- autoreview --mode local [--dataset DATASET] reviews local changes.
