#!/usr/bin/env bash
# Regenerates every Huff file of the vault from its BALLS source, assembles src/vault/huff/main.huff, compiles
# src/Vault.huff and checks the dispatcher's selector hash.
# Needs BALLS 0.0.4, the version the committed .huff files were built with: it stops before writing anything
# with any other version (or none).
# BALLS only reruns for a .balls whose content, flags or BALLS version changed, or whose
# output was edited since the last run (stamps live in .build-cache/). FORCE=1 rebuilds all.
set -euo pipefail
cd "$(dirname "$0")"

BALLS_REQUIRED="balls 0.0.4"
BALLS_VERSION=$(balls --version 2>/dev/null || true)
if [[ $BALLS_VERSION != "$BALLS_REQUIRED" ]]; then
  echo "build.sh: needs $BALLS_REQUIRED, found: ${BALLS_VERSION:-no balls on PATH}. Install it with" >&2
  echo "  cargo install --locked --git https://github.com/eugenioclrc/balls --tag v0.0.4" >&2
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
VAULT=(Slots Ledger Liquidity Swap Views)
for f in "${VAULT[@]}"; do balls_cached src/vault/huff "$f"; done
assemble src/vault/huff "${VAULT[@]}"
$HNC -b src/Vault.huff >/dev/null

# the vault dispatcher: swapInternal is checked before the table, the rest hash to ((sig * 3571) >> 29) & 31
seen=" "
while read -r sig; do
  [[ $sig == swapInternal\(* ]] && continue
  sel=$(cast sig "$sig")
  bucket=$(( ((sel * 3571) >> 29) & 31 ))
  if [[ $seen == *" $bucket "* ]]; then echo "vault dispatcher: $sig collides in bucket $bucket, pick a new hash in src/Vault.huff" >&2; exit 1; fi
  if ! grep -q "$sel sub callvalue or not_found jumpi" src/Vault.huff; then echo "vault dispatcher: $sig ($sel) has no jumptable entry in src/Vault.huff" >&2; exit 1; fi
  seen+="$bucket "
done < <(sed -n 's/^#define function \([^ ]*\) .*/\1/p' src/Vault.huff)
