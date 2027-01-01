#!/bin/bash
# Gate test of bots/ (aogowimsy, asutowimsy, genawimsy, xujiwimsy, wimsylocal).
set -euo pipefail
ROOT=$(dirname "$(dirname "$(readlink -f "$0")")")
cd "$ROOT/bots"
for pkg in aogo asuto gena xuji local; do
    echo "== bots/$pkg =="
    python3 -m unittest discover -s "$pkg" -p 'test_*.py' -q
done
echo "bots: passed"
