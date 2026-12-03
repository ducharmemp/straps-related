set -eu
output=$(mktemp)
trap 'rm -f "$output"' EXIT
busted tests/integration_spec.lua >"$output" 2>&1 || { cat "$output"; exit 1; }
cat "$output"
count=$(sed -n 's/.*ASSERTIONS=\([0-9][0-9]*\).*/\1/p' "$output")
[ -n "$count" ]
index=1
while [ "$index" -le "$count" ]; do
  if STRAPS_RELATED_INVERT="$index" busted tests/integration_spec.lua >"$output" 2>&1; then
    printf 'Assertion %s did not reject its counterfactual\n' "$index"
    cat "$output"
    exit 1
  fi
  if ! grep -q "COUNTERFACTUAL=$index:" "$output"; then
    printf 'Assertion %s failed without its counterfactual marker\n' "$index"
    cat "$output"
    exit 1
  fi
  index=$((index + 1))
done
printf 'COUNTERFACTUAL_ASSERTIONS=%s\n' "$count"
