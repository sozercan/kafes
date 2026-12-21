#!/bin/bash
set -euo pipefail

check_subject() {
    local pattern='^[[:alpha:]][[:alnum:]_-]*(\([^)]+\))?!?: [^[:space:]]'
    if ! [[ $1 =~ $pattern ]]; then
        echo "$2 needs a Conventional Commit subject, e.g. fix(app): restore window focus" >&2
        exit 1
    fi
}

check_subject "$TITLE" "Pull request"
commits=$(git rev-list "$BASE..$HEAD_SHA")
for commit in $commits; do
    subject=$(git show -s --format=%s "$commit")
    if [[ $subject != "Merge "* ]] || ! git rev-parse --verify --quiet "$commit^2" >/dev/null; then
        check_subject "$subject" "$commit"
    fi
    if ! git show -s --format='%(trailers:key=Signed-off-by,valueonly)' "$commit" |
        grep -E '^[^<>]+ <[^<>[:space:]]+@[^<>[:space:]]+>$' >/dev/null; then
        echo "$commit needs a Signed-off-by trailer (git commit -s)" >&2
        exit 1
    fi
done
