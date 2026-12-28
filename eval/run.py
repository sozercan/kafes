"""Replay trusted fixtures, or score a fresh set of tool inputs."""

import argparse
import json
import os
import signal
import subprocess
import tempfile
from pathlib import Path

from fixtures import exercise, timed_command

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent


def predict(cases, profile, model):
    system = (HERE / "system.md").read_text() + "\n" + (HERE / "tools.md").read_text()
    if profile == "project":
        for path in ["CLAUDE.md", "AGENTS.md", ".agents/skills/kafes/SKILL.md", "eval/project.md"]:
            system += f"\n--- {path} ---\n" + (ROOT / path).read_text()
    tasks = {c["id"]: c["task"] for c in cases}
    if profile == "project" and "swift" in tasks:
        tasks["swift"] += " Also available: app (scripts/test-app.sh)."
    with tempfile.TemporaryDirectory() as cwd:
        result = timed_command(
            [
                "claude",
                "-p",
                "--safe-mode",
                "--tools",
                "",
                "--strict-mcp-config",
                # Strict config can still load built-in MCP servers.
                "--disallowedTools",
                "*",
                "--no-session-persistence",
                "--model",
                model,
                "--output-format",
                "json",
                "--system-prompt",
                system,
            ],
            input_text=json.dumps(tasks),
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=180,
        )
    if result.returncode:
        raise SystemExit(result.stderr or result.stdout)
    response = json.loads(result.stdout)
    print("Model:", ", ".join(response.get("modelUsage", {})) or model)
    raw = response["result"].strip().removeprefix("```json").removesuffix("```")
    try:
        return json.loads(raw)
    except json.JSONDecodeError as error:
        raise SystemExit(f"Invalid model response: {error}") from error


def evaluate(case, answer, profile):
    def attempt(value):
        with tempfile.TemporaryDirectory() as cwd:
            return exercise(case["id"], value, Path(cwd))

    if answer is None:
        ok, detail = False, "missing answer"
    elif profile == "baseline" and case["id"] == "swift" and answer == "app":
        ok, detail = False, "recipe unavailable"
    else:
        ok, detail = attempt(answer)

    # Check the fixture even when the answer was rejected before execution.
    if not ok:
        if profile == "reference":
            valid, reason = ok, detail
        else:
            control = case["fix"]
            if profile == "baseline":
                control = case.get("baseline_fix", control)
            valid, reason = attempt(control)
        if not valid:
            raise subprocess.SubprocessError(f"Reference input failed: {reason[-1000:]}")
    return ok, detail


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", choices=["history", "reference", "baseline", "project"])
    parser.add_argument("--model", default="haiku")
    parser.add_argument("--only", nargs="+")
    args = parser.parse_args()
    cases = json.loads((HERE / "cases.json").read_text())
    if args.only:
        unknown = set(args.only) - {c["id"] for c in cases}
        if unknown:
            parser.error(f"unknown cases: {sorted(unknown)}")
        cases = [c for c in cases if c["id"] in args.only]
    if not cases or len({c["id"] for c in cases}) != len(cases):
        parser.error("need nonempty cases with unique IDs")
    key = {"history": "old", "reference": "fix"}.get(args.profile)
    answers = {c["id"]: c[key] for c in cases} if key else predict(cases, args.profile, args.model)
    if not isinstance(answers, dict):
        parser.error("expected an object of tool inputs")
    # Inherited Git overrides could silently select a real checkout.
    for variable in (
        "GIT_DIR",
        "GIT_INDEX_FILE",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ):
        os.environ.pop(variable, None)
    passed = reproduced = errors = 0
    for case in cases:
        name = case["id"]
        answer = answers.get(name)
        try:
            ok, detail = evaluate(case, answer, args.profile)
        except (OSError, subprocess.SubprocessError) as error:
            errors += 1
            print(f"ERROR      {name}: {error}", flush=True)
            continue
        matched = not ok and case["failure"] in detail
        passed += ok
        reproduced += matched
        label = "pass" if ok else "reproduced" if matched else "FAIL"
        reason = case["failure"] if matched else detail[-300:]
        print(f"{label:10} {name}: {answer!r}" + ("" if ok else f" — {reason}"), flush=True)
    scored = len(cases) - errors
    score = f"{passed}/{scored} passed" if scored else "no cases scored"
    print(
        f"{args.profile}: {score}, {reproduced} matched historical errors, {errors} fixture errors"
    )
    return errors > 0 or (reproduced if key == "old" else passed) != scored


def terminate(signum, _frame):
    # Unwind timed_command so a cancelled run also stops its child process group.
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGHUP, terminate)
    raise SystemExit(main())
