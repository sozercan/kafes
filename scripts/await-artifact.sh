#!/bin/sh
# Download an artifact another job of this workflow run uploads while both run.
# Fails as soon as that job has finished without uploading it. Exits with 3 if nobody failed, but
# the artifact will not come: that job gave up on this one and passed, or with <minutes>, it was
# still in the queue after that long.
# Usage: scripts/await-artifact.sh <artifact> <directory> <job> [<minutes>]
set -eu

artifact=$1 dir=$2 job=$3 patience=${4:-}
start=$(date +%s)
# GitHub can take more than an hour to find a Mac for a job.
for _ in $(seq 150); do
    if gh run download "$GITHUB_RUN_ID" -n "$artifact" -D "$dir" 2>/dev/null; then
        exit 0
    fi
    status=$(gh run view "$GITHUB_RUN_ID" --json jobs -q ".jobs[] | select(.name == \"$job\") | .status + \" \" + .conclusion")
    case $status in
        "completed success")
            echo "The $job job passed without uploading $artifact" >&2
            exit 3
            ;;
        completed*)
            echo "The $job job finished without uploading $artifact" >&2
            exit 1
            ;;
        queued*)
            if [ -n "$patience" ] && [ $(($(date +%s) - start)) -ge $((patience * 60)) ]; then
                echo "The $job job is still in the queue after $patience minutes" >&2
                exit 3
            fi
            ;;
    esac
    sleep 60
done
echo "Timed out waiting for $artifact from the $job job" >&2
exit 1
