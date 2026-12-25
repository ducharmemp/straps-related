set -eu
if [ -n "${STRAPS_ROOT:-}" ]; then
  STRAPS_ROOT=$(cd "$STRAPS_ROOT" && pwd)
  export STRAPS_ROOT
fi
PYTHONPATH=. python3 -B tests/semantic_test.py
count=0
failed=0
for spec in tests/*_spec.lua; do
  [ -f "$spec" ] || continue
  count=$((count + 1))
  busted "$spec" </dev/null || failed=1
done
[ "$count" -gt 0 ] && [ "$failed" -eq 0 ]
