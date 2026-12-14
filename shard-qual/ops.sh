#!/usr/bin/env bash
set -euo pipefail
mkdir -p test-results
case "$BORINGCACHE_SHARD_NUMBER" in
  1) timeout 5m python3 shard-qual/cancel.py | tee test-results/cancel.txt ;;
  2|3|4)
    if ! command -v node >/dev/null || ! node -e 'process.exit(+(!globalThis.fetch))'; then
      bash shard-qual/pilot-node.sh
      export PATH="$PWD/.pilot-node/bin:$PATH"
    fi
    timeout 3m node shard-qual/monitor.cjs "$((BORINGCACHE_SHARD_NUMBER-1))" | tee test-results/monitor.txt ;;
  *) exit 2 ;;
esac
