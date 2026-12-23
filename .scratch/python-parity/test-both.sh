#!/bin/bash
# Usage: test-both.sh [worktree-dir]  -- runs the offline suite on Julia 1 and 1.10.
# Julia 1.10 runs in a temp copy without Manifest.toml (the local one is resolved on 1.12).
set -u
D=$(cd "${1:-.}" && pwd)
echo "== Julia 1 =="; (cd "$D" && julia --project=. -e 'using Pkg; Pkg.resolve(io=devnull); Pkg.test()' 2>&1 | tail -15); r1=${PIPESTATUS[0]}
T=$(mktemp -d); rsync -a --exclude .git --exclude Manifest.toml --exclude docs/build "$D"/ "$T"/
echo "== Julia 1.10 =="; (cd "$T" && julia +1.10 --project=. -e 'using Pkg; Pkg.test()' 2>&1 | tail -15)
rm -rf "$T"
