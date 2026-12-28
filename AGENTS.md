# Working on Kafes

For macOS app tests use `scripts/test-app.sh --filter TestClass`. It builds the
Rust static library and points SwiftPM at that build. A bare Swift test in a
fresh checkout cannot link the core. For a packaged app use `scripts/build.sh`
and verify the app and bundled helpers before launching.

For build, review, and CI work, read the [Kafes skill](.agents/skills/kafes/SKILL.md).
