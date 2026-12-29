#!/bin/sh
# Download an artifact another job of this workflow run uploads while both run.
# Fails as soon as that job has finished without uploading it.
# Usage: scripts/await-artifact.sh <artifact> <directory> <job> [polls]
set -eu

artifact=$1 dir=$2 job=$3
# GitHub can take more than an hour to find a Mac for a job.
for _ in $(seq "${4:-150}"); do
    if gh run download "$GITHUB_RUN_ID" -n "$artifact" -D "$dir" 2>/dev/null; then
        exit 0
    fi
    status=$(gh run view "$GITHUB_RUN_ID" --json jobs -q ".jobs[] | select(.name == \"$job\") | .status")
    if [ "$status" = completed ]; then
        echo "The $job job finished without uploading $artifact" >&2
        exit 1
    fi
    sleep 60
done
echo "Timed out waiting for $artifact from the $job job" >&2
exit 1
