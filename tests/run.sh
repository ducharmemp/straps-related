set -eu
count=0
failed=0
for spec in tests/*_spec.lua; do
  [ -f "$spec" ] || continue
  count=$((count + 1))
  busted "$spec" || failed=1
done
[ "$count" -gt 0 ] && [ "$failed" -eq 0 ]
