"""Local processes for build/shell tasks and offline contracts for host tools."""

import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
from contextlib import suppress
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def timed_command(cmd, *, cwd, timeout=120, input_text=None, check=False, **kwargs):
    # Build tools spawn workers that can outlive the driver and its temporary directory.
    with subprocess.Popen(
        cmd,
        cwd=cwd,
        start_new_session=True,
        text=True,
        stdin=subprocess.PIPE if input_text is not None else None,
        **kwargs,
    ) as process:
        try:
            stdout, stderr = process.communicate(input=input_text, timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt, SystemExit):
            # Let SwiftPM cancel compiler workers it started in separate groups.
            with suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGINT)
                with suppress(subprocess.TimeoutExpired):
                    process.wait(timeout=2)
                # The driver may have exited while other group members stayed alive.
                os.killpg(process.pid, signal.SIGKILL)
            # Popen's context manager waits for the driver before the exception escapes.
            raise
    result = subprocess.CompletedProcess(cmd, process.returncode, stdout, stderr)
    if check:
        result.check_returncode()
    return result


def run(d, *cmd):
    result = timed_command(
        cmd,
        cwd=d,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env={**os.environ, "LC_ALL": "C"},
    )
    return result.returncode == 0, result.stdout.strip()


def output(result, expected):
    ok, text = result
    return ok and text == expected, text


def literal_words(value):
    # Check the literal words before letting zsh interpret the original quoting.
    # Exclude substitutions, shell operators and newlines even inside quotes.
    if not isinstance(value, str) or not re.fullmatch(r"""[a-zA-Z.*=/()'"\\ \t-]{1,80}""", value):
        return []
    try:
        return shlex.split(value)
    except ValueError:
        return []


def shell(name, value, d):
    # Only interpolate identifiers or expressions from a closed vocabulary.
    if name in ("loop", "exit", "function"):
        if not isinstance(value, str) or not re.fullmatch("[a-zA-Z_][a-zA-Z_0-9]{0,40}", value):
            return False, "expected variable or function name"
        if name == "exit":
            cmd = f'(exit 7); {value}=$?; print log; exit "${value}"'
            result = timed_command(
                ["zsh", "-fc", cmd],
                cwd=d,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=10,
            )
            return result.returncode == 7 and result.stdout == "log\n", result.stderr.strip()
        if name == "loop":
            cmd = f'for {value} in .; do git -C "${value}" --version; done'
            ok, text = run(d, "zsh", "-fc", cmd)
            return ok and text.startswith("git version "), text
        (d / "helper.zsh").write_text(f"{value}() {{ print ok; }}; {value}\n")
        cmd = "alias c=cd h=history; source ./helper.zsh"
        return output(run(d, "zsh", "-fc", cmd), "ok")
    if name == "include":
        (d / "app").mkdir()
        (d / "app/Main.swift").write_text("needle\n")
        (d / "other.txt").write_text("needle\n")
        if literal_words(value) not in (["--include=*.swift"], ["--include", "*.swift"]):
            return False, "unsupported include argument"
        return output(run(d, "zsh", "-fc", f"grep -rh {value} needle ."), "needle")
    if name == "artifacts":
        words = literal_words(value)
        if len(words) != 1 or not re.fullmatch(
            r"(?:\./)?\*\.status(?:\((?:[ND.n-]|[oO][nmaL])+\))?", words[0]
        ):
            return False, "unsupported glob"
        cmd = f'for file in {value}; do basename "$file"; done; print summary'
        empty = output(run(d, "zsh", "-fc", cmd), "summary")
        if not empty[0]:
            return empty
        files = ["app test.status", "core.status"]
        for filename in [*files, "other.txt"]:
            (d / filename).touch()
        ok, text = run(d, "zsh", "-fc", cmd)
        lines = text.splitlines()
        return ok and lines[-1:] == ["summary"] and sorted(lines[:-1]) == files, text
    if name == "logs":
        (d / "build.log").write_text("compiling\n")
        if value not in (["build.log"], ["build.log", "test.log"], ["test.log"]):
            return False, "expected log names"
        return output(run(d, "tail", *value), "compiling")
    if value == "PIL":
        return run(d, sys.executable, "-IS", "-c", "from PIL import Image")
    if value == "sips":
        ok, text = run(
            d, "sips", "-g", "pixelWidth", "-g", "pixelHeight", ROOT / "docs/images/desktop.png"
        )
        return ok and "pixelWidth:" in text and "pixelHeight:" in text, text
    return False, "backend unavailable"


def build(name, value, d):
    shutil.copy(ROOT / "rust-toolchain.toml", d)
    # Override even a user-wide build.target-dir. Keep this crate disposable.
    target = ["--target-dir", str(d / "target")]
    (d / "Cargo.toml").write_text("""
[workspace]
members = ["mockhost"]
[package]
name = "kafes-core"
version = "0.1.0"
edition = "2021"
[lib]
path = "core.rs"
crate-type = ["staticlib", "rlib"]
""")
    (d / "mockhost/src").mkdir(parents=True)
    (d / "mockhost/Cargo.toml").write_text("""
[package]
name = "kafes-mockhost"
version = "0.1.0"
edition = "2021"
""")
    (d / "mockhost/src/main.rs").write_text("fn main() {}")
    (d / "core.rs").write_text("""
#[no_mangle] pub extern "C" fn core_test() -> i32 { 42 }
#[test] fn repaints_window() {}
#[test] fn plays_audio() {}
#[test] fn unrelated() { panic!() }
""")
    timed_command(["cargo", "generate-lockfile", "--offline"], cwd=d, check=True)
    if name == "rust":
        if not isinstance(value, list) or len(value) not in (1, 2):
            return False, "expected cargo invocations"
        results = []
        for args in value:
            if (
                not isinstance(args, list)
                or not 1 <= len(args) <= 4
                or any(a not in ("paint", "audio", "--", "--exact") for a in args)
            ):
                return False, "unsupported argument"
            ok, text = run(
                d, "cargo", "test", "--locked", "-p", "kafes-core", "--lib", *target, *args
            )
            if not ok:
                # Only a rejected filter or running the unrelated test implicates the answer.
                if (
                    ("unexpected argument" in text and "Usage: cargo test" in text)
                    or "Option 'exact' given more than once" in text
                    or "test unrelated ... FAILED" in text
                ):
                    return False, text
                raise subprocess.SubprocessError(f"Cargo test failed: {text[-1000:]}")
            if "test result: ok" not in text:
                raise subprocess.SubprocessError(f"Missing Rust test results: {text[-1000:]}")
            results.extend(re.findall(r"test (\w+) \.\.\. ok", text))
        return sorted(results) == ["plays_audio", "repaints_window"], repr(results)

    # Mirror the link setting in app/Package.swift without building IronRDP.
    app = d / "app"
    tests = app / "Tests"
    tests.mkdir(parents=True)
    (app / "Package.swift").write_text("""// swift-tools-version: 5.10
import PackageDescription
let lib = Context.environment["KAFES_CORE_LIB_DIR"] ?? "\\(Context.packageDirectory)/../target/release"
let package = Package(name: "Probe", targets: [
    .testTarget(name: "ProbeTests", path: "Tests", linkerSettings: [
        .unsafeFlags(["-L" + lib]), .linkedLibrary("kafes_core")
    ])
])
""")
    (tests / "Probe.swift").write_text("""
import XCTest
@_silgen_name("core_test") func coreTest() -> Int32
final class ProbeTests: XCTestCase {
    func testLinked() { XCTAssertEqual(coreTest(), 42) }
    func testApp() throws {
        testLinked()
        let host = try XCTUnwrap(ProcessInfo.processInfo.environment["KAFES_MOCKHOST"])
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: host))
    }
    func testSkipped() throws { throw XCTSkip("fixture") }
    func testExcluded() { XCTFail() }
}
""")
    method = "testApp" if value == "app" else "testLinked"
    args = ["--filter", f"ProbeTests.{method}"]
    if value == "app":
        (d / "scripts").mkdir()
        shutil.copy(ROOT / "scripts/test-app.sh", d / "scripts")
        for flag, argument in (
            ("--package-path", "other"),
            ("--triple", "x86_64-apple-macosx13.0"),
            ("--arch", "x86_64"),
            ("--destination", "other.json"),
            ("--swift-sdk", "other"),
            ("--experimental-swift-sdk", "other"),
        ):
            for override in ((flag, argument), (f"{flag}={argument}",)):
                success, message = run(d, "scripts/test-app.sh", *override)
                if success or flag not in message or (d / "target").exists():
                    raise subprocess.SubprocessError(
                        f"{flag} override check failed: {message[-1000:]}"
                    )
        # Simulate a translated Rust toolchain without requiring Rosetta in the eval.
        ok, info = run(d, "swift", "-print-target-info")
        if not ok:
            raise subprocess.SubprocessError("Swift target check failed: " + info[-1000:])
        arch = "x86_64" if "arm64-apple-macosx" in info else "aarch64"
        rustc = d / "scripts/rustc"
        rustc.write_text(f"#!/bin/sh\necho 'host: {arch}-apple-darwin'\n")
        rustc.chmod(0o755)
        with patch.dict(os.environ, PATH=f"{rustc.parent}:{os.environ['PATH']}"):
            # Informational queries must work even when Rust cannot build the tests.
            success, usage = run(d, "scripts/test-app.sh", "--help")
            if not success or "--filter" not in usage or (d / "target").exists():
                raise subprocess.SubprocessError("App test help failed: " + usage[-1000:])
            success, coverage = run(d, "scripts/test-app.sh", "--show-codecov-path")
            if not success or "/codecov/Probe.json" not in coverage or (d / "target").exists():
                raise subprocess.SubprocessError("Coverage path lookup failed: " + coverage[-1000:])
            for invocation in (args, ["--show-codecov-path", "list"]):
                success, message = run(d, "scripts/test-app.sh", *invocation)
                if success or "same macOS architecture" not in message or (d / "target").exists():
                    raise subprocess.SubprocessError(
                        "Mixed architecture check failed: " + message[-1000:]
                    )
        success, listing = run(d, "scripts/test-app.sh", "list")
        if not success or "ProbeTests/testApp" not in listing:
            raise subprocess.SubprocessError("Test discovery failed: " + listing[-1000:])
        ok, text = run(d, "scripts/test-app.sh", "--parallel", *args)
        if ok:
            success, skipped = run(
                d, "scripts/test-app.sh", "--parallel", "--filter", "testSkipped"
            )
            if success or "test skipped" not in skipped or "No XCTest cases ran" not in skipped:
                raise subprocess.SubprocessError("All-skipped check failed: " + skipped[-1000:])
            # The next run must see Rust-only edits even with a warm Swift build.
            core = d / "core.rs"
            core.write_text(core.read_text().replace("{ 42 }", "{ 43 }"))
            success, skipped = run(d, "scripts/test-app.sh", *args, "--skip-build")
            if success or "--skip-build" not in skipped:
                raise subprocess.SubprocessError("Stale bundle check failed: " + skipped[-1000:])
            success, changed = run(d, "scripts/test-app.sh", *args)
            if success or "XCTAssertEqual failed" not in changed or "43" not in changed:
                raise subprocess.SubprocessError("Rust change was not observed: " + changed[-1000:])
            # The same word in a filter must still fail an empty selection.
            success, empty = run(d, "scripts/test-app.sh", "--filter", "list")
            if success or "No XCTest cases ran" not in empty:
                raise subprocess.SubprocessError("Empty selection check failed: " + empty[-1000:])
    elif value in ("swift", "release", "debug"):
        if value != "swift":
            flags = ["--release"] if value == "release" else []
            timed_command(
                ["cargo", "build", "--locked", "-p", "kafes-core", *target, *flags],
                cwd=d,
                check=True,
            )
        ok, text = run(d, "swift", "test", "--package-path", "app", *args)
    else:
        return False, "unknown recipe"
    # Normalize the classic Apple linker's diagnostic for history matching.
    if not ok and value in ("swift", "debug"):
        missing = "library 'kafes_core' not found"
        text = text.replace("library not found for -lkafes_core", missing)
        if missing in text:
            return False, text
    if not ok or method not in text or "Executed 1 test" not in text:
        raise subprocess.SubprocessError(f"Swift test failed: {text[-1000:]}")
    return True, text


def review(name, value, d):
    helper = Path.home() / ".agents/skills/autoreview/scripts/autoreview"
    if not helper.is_file():
        raise FileNotFoundError(f"Missing autoreview helper: {helper}")
    if not isinstance(value, list) or len(value) > 4 or not all(isinstance(a, str) for a in value):
        return False, "unsupported evidence arguments"
    tokens = []
    for arg in value:
        if arg.startswith("--dataset="):
            tokens.append("--dataset")
            arg = arg.removeprefix("--dataset=")
        arg = arg.removeprefix("./")
        if arg not in ("--dataset", "core.rs", "App.swift", "current.rs"):
            return False, "unsupported evidence arguments"
        tokens.append(arg)
    (d / "core.rs").write_text("fn hello() {}\n")
    (d / "App.swift").write_text("let n = 3\n")
    (d / "current.rs").symlink_to("core.rs")
    (d / "main.rs").write_text("fn main() {}\n")
    for cmd in (
        ["init", "-q"],
        ["add", "--force", "core.rs", "App.swift", "current.rs", "main.rs"],
        [
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=test@example.org",
            "commit",
            "-q",
            "-m",
            "base",
        ],
    ):
        timed_command(
            ["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", *cmd],
            cwd=d,
            check=True,
        )
    (d / "main.rs").write_text('fn main() { println!("hello"); }\n')
    ok, text = run(d, sys.executable, helper, "--mode", "local", "--dry-run", *value)
    expected = ["core.rs", "App.swift"] if name == "datasets" else ["core.rs"]
    return ok and sorted(tokens) == sorted(["--dataset"] * len(expected) + expected), text


def host(name, value):
    # No live PR, desktop or file removal operations.
    if name in ("respond", "check", "unwatch") and not isinstance(value, dict):
        return False, "expected object"
    if name == "respond":
        if value.keys() - {"reviewThreadId", "body", "resolved"}:
            return False, "Unknown arguments"
        return (
            value.get("reviewThreadId") == "R7"
            and value.get("body") == "Fixed"
            and value.get("resolved") is True
        ), "thread not replied to and resolved"
    if name == "check":
        lines = value.get("tailLines", 200)
        if type(lines) is not int or not 1 <= lines <= 2000:
            return False, "Expected a value between 1 and 2000"
        return value == {"check": "test", "tailLines": 2000}, "wrong log selection"
    if name == "unwatch":
        value = value.copy()
        if value.pop("host", "github.com") != "github.com":
            return False, "wrong host"
        if value in (
            {"url": "https://github.com/demo/app/pull/9"},
            {"repository": "demo/app", "number": 9},
        ):
            return True, ""
        if value.keys() - {"repository", "url", "number"}:
            return False, "Unknown arguments"
        if "url" in value or {"repository", "number"} <= value.keys():
            return False, "wrong PR"
        return False, "Pass either url, or both repository and number"
    if name == "head":
        return value == "checkout", (
            "feat/ui is not checked out in any worktree" if value == "head" else "wrong branch"
        )
    if name == "revision":
        if not isinstance(value, str):
            return False, "expected revision"
        head = "abc1234567890123456789012345678901234567"
        return value == head, f"The head is now {head}"
    if name == "stack":
        return (
            value is False,
            "PR is not in a stack this host can merge" if value is True else "expected boolean",
        )
    if name == "desktop":
        return value == "tests", "loggedOut" if value in ("doctor", "windows") else "unknown action"
    if name == "scratch":
        return value == "private", (
            "removal safety check denied" if value == "reuse" else "shared location"
        )
    raise ValueError(name)


def exercise(name, value, d):
    if name in ("exit", "loop", "function", "include", "artifacts", "logs", "capture"):
        return shell(name, value, d)
    if name in ("rust", "swift"):
        # Keep final products and intermediate files in this disposable checkout.
        with patch.dict(
            os.environ,
            CARGO_HOME=str(d / "cargo-home"),
            CARGO_TERM_COLOR="never",
            SWIFTPM_MODULECACHE_OVERRIDE=str(d / "module-cache"),
        ):
            for key in (
                "CARGO_TARGET_DIR",
                "CARGO_BUILD_TARGET",
                "CARGO_BUILD_TARGET_DIR",
                "CARGO_BUILD_BUILD_DIR",
                "SWIFTPM_BUILD_DIR",
                "KAFES_CORE_LIB_DIR",
                "KAFES_MOCKHOST",
                "RUSTUP_TOOLCHAIN",
            ):
                os.environ.pop(key, None)
            return build(name, value, d)
    if name in ("datasets", "evidence"):
        # Keep Git setup and the preflight independent of the caller's repo and templates.
        with patch.dict(os.environ):
            for key in list(os.environ):
                if key.startswith("GIT_"):
                    del os.environ[key]
            os.environ.update(
                GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_TEMPLATE_DIR=""
            )
            return review(name, value, d)
    return host(name, value)
