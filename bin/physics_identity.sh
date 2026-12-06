#!/usr/bin/env bash
# physics_identity.sh [REV] — the physics identity of a commit (default HEAD): 12 hex digits naming the tracked
# content a forecast's prices depend on: the engine (src/), the run scripts (bin/*.jl), the run profiles
# (bin/forecast_profile_env.sh), the package environment (Project.toml, Manifest*.toml) and the repo's data
# tables (data/). Two commits with the same identity clear the same prices from the same inputs. A docs, web or
# workflow change keeps it. The as-of history is built and read per identity (docs/asof-history.md).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# (git ls-tree takes literal paths, not globs: list the whole tree and keep the physics paths)
git ls-tree -r "${1:-HEAD}" \
  | awk -F'\t' '$2 ~ /^(src|data)\// || $2 ~ /^bin\/[^\/]*\.jl$/ || $2 == "bin/forecast_profile_env.sh" ||
                $2 ~ /^(Project|Manifest[^\/]*)\.toml$/' \
  | git hash-object --stdin | cut -c1-12
