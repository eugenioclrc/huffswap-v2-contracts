#!/usr/bin/env bash
# Regenerates every Huff file of the vault from its BALLS source, assembles src/vault/huff/main.huff, compiles
# src/Vault.huff and checks the dispatcher's selector hash and jump table.
# Needs BALLS 0.0.5, the version the committed .huff files were built with: it stops before writing anything
# with any other version (or none).
# BALLS only reruns for a .balls whose content, flags or BALLS version changed, or whose
# output was edited since the last run (stamps live in .build-cache/). FORCE=1 rebuilds all.
set -euo pipefail
cd "$(dirname "$0")"

BALLS_REQUIRED="balls 0.0.5"
BALLS_VERSION=$(balls --version 2>/dev/null || true)
if [[ $BALLS_VERSION != "$BALLS_REQUIRED" ]]; then
  echo "build.sh: needs $BALLS_REQUIRED, found: ${BALLS_VERSION:-no balls on PATH}. Install it with" >&2
  echo "  cargo install --locked --git https://github.com/eugenioclrc/balls --tag v0.0.5" >&2
  exit 1
fi

BALLS_FLAGS="-d"
HNC="hnc -e cancun"
CACHE=.build-cache

sha() { shasum -a 256 | cut -d' ' -f1; }

# balls_cached <dir> <name>: <dir>/<name>.balls -> <dir>/<name>.huff
balls_cached() {
  local src="$1/$2.balls" out="$1/$2.huff" stamp key
  stamp="$CACHE/$src.sha256"
  key=$( { printf '%s\n%s\n' "$BALLS_VERSION" "$BALLS_FLAGS"; cat "$src"; } | sha)
  if [[ -z "${FORCE:-}" && -f "$out" && -f "$stamp" && "$(<"$stamp")" == "$key $(sha <"$out")" ]]; then
    return
  fi
  balls "$src" $BALLS_FLAGS --output-path "$out"
  mkdir -p "$(dirname "$stamp")"
  echo "$key $(sha <"$out")" >"$stamp"
}

# assemble <dir> <parts...>: <dir>/main.huff = template + parts, blank line between each
assemble() {
  local dir=$1 out="$1/main.huff"; shift
  cat "$dir/template.huff" >"$out"
  for part in "$@"; do printf '\n\n' >>"$out"; cat "$dir/$part.huff" >>"$out"; done
}

# libraries the vault includes
for f in SafeERC20 SafeMath; do balls_cached src/libraries "$f"; done

# vault: Huff port of src/vault/*.sol (the reference)
VAULT=(Slots Ledger Liquidity Swap SwapOut Views)
for f in "${VAULT[@]}"; do balls_cached src/vault/huff "$f"; done
assemble src/vault/huff "${VAULT[@]}"
$HNC -b src/Vault.huff >/dev/null

# the vault dispatcher: swapInternal is checked before the table, the rest hash to ((sig * 337) >> 25) & 63.
# Each of them needs word <bucket> of VAULT_DISPATCH to be jt_<bucket>, and its selector re-check to appear once,
# right under the line "jt_<bucket>:". Every other word must be not_found. The re-check folds callvalue in
# (`__FUNC_SIG(name) sub callvalue or`) for every function but depositETH(), the only payable one.
read -r -a table <<<"$(awk '$1 == "#define" && $3 == "VAULT_DISPATCH" {on = 1; next} on && $1 == "}" {exit} on' src/Vault.huff | tr '\n' ' ')"
if [[ ${#table[@]} != 64 ]]; then echo "vault dispatcher: VAULT_DISPATCH has ${#table[@]} entries, not 64" >&2; exit 1; fi
seen=" "
while read -r sig; do
  [[ $sig == swapInternal\(* ]] && continue
  sel=$(cast sig "$sig")
  bucket=$(( ((sel * 337) >> 25) & 63 ))
  entry="__FUNC_SIG(${sig%%(*}) sub callvalue or not_found jumpi"
  [[ $sig == "depositETH()" ]] && entry="__FUNC_SIG(depositETH) sub not_found jumpi"
  # how many lines hold the entry, and the first word of the line above it
  above=$(awk -v e="$entry" 'index($0, e) {n++; l = p} {p = $1} END {print n + 0, l}' src/Vault.huff)
  if [[ $seen == *" $bucket "* ]]; then echo "vault dispatcher: $sig collides in bucket $bucket, pick a new hash in src/Vault.huff" >&2; exit 1; fi
  if [[ $above != "1 jt_$bucket:" ]]; then echo "vault dispatcher: $sig ($sel) needs one \"$entry\" in src/Vault.huff, right under jt_$bucket:" >&2; exit 1; fi
  if [[ ${table[$bucket]} != "jt_$bucket" ]]; then echo "vault dispatcher: bucket $bucket of VAULT_DISPATCH is ${table[$bucket]}, $sig needs jt_$bucket" >&2; exit 1; fi
  seen+="$bucket "
done < <(sed -n 's/^#define function \([^ ]*\) .*/\1/p' src/Vault.huff)
for i in "${!table[@]}"; do
  if [[ $seen != *" $i "* && ${table[$i]} != not_found ]]; then echo "vault dispatcher: bucket $i of VAULT_DISPATCH is ${table[$i]}, but no selector hashes there: make it not_found" >&2; exit 1; fi
done
