#!/bin/bash
# Run the live smoke suite against the real USGS services.
#   test/run_live.sh                      all queries
#   DATARETRIEVAL_LIVE_ONLY=WQP test/run_live.sh   only queries whose name contains "WQP"
# Set API_USGS_PAT for higher Water Data rate limits.
set -eu
cd "$(dirname "$0")/.."
DATARETRIEVAL_TEST_GROUP=live exec julia --project=. -e 'using Pkg; Pkg.test()'
