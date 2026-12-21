## IronRDP fork

- Kafes builds against the `kafes/main` branch of github.com/sozercan/IronRDP.
  `Cargo.toml` names that branch for every IronRDP crate and `Cargo.lock`
  fixes the commit. Never pin a `rev` or another branch.
- For a fork change, branch from `kafes/main`, verify, merge back and push.
  Never rebase or force-push `kafes/main`. Take upstream by merging `master`.
- To pick the change up in Kafes, run `cargo update ironrdp`, test, and commit
  `Cargo.lock`.
- Leave the older `kafes/*` branches as they are.
- Never open pull requests against Devolutions/IronRDP.
