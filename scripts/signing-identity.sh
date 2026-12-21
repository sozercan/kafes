#!/bin/sh
# Keep the local signing preference in the clone, shared by its worktrees.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
identity=${KAFES_SIGN_IDENTITY:--}
if [ -z "${KAFES_SIGN_IDENTITY:-}" ] && [ -e "$root/.git" ]; then
    identity=$(git -C "$root" config --local --default - --get kafes.signingIdentity)
    if [ -z "$identity" ]; then
        echo "Set kafes.signingIdentity to a signing identity or unset it for ad hoc signing." >&2
        exit 1
    fi
fi
printf '%s\n' "$identity"
