#!/usr/bin/env bash
#
# Earthquake Monitor - tear down an environment.
#   ./scripts/destroy.sh <dev|prod>
# Deletes the app + build stacks for that env. RDS keeps a final snapshot.
set -euo pipefail
ENV="${1:-}"
[[ -z "$ENV" ]] && { echo "usage: $0 <dev|prod>"; exit 1; }
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/deploy.sh" "$ENV" destroy
