#!/bin/sh
set -eu

ESC50_COMMIT=33c8ce9eb2cf0b1c2f8bcf322eb349b6be34dbb6
BASE="https://raw.githubusercontent.com/karolpiczak/ESC-50/$ESC50_COMMIT"
# Usage: install-relevance-fixtures.sh [DEST [all]]
# "all" selects every ESC-50 category (250 clips) and writes the English and
# Spanish judgments of core/src/fixtures/esc50-bilingual-queries.tsv.
DEST=${1:-"$PWD/.relevance/esc50"}
MODE=${2:-default}
CATEGORIES="dog rain sea_waves footsteps helicopter chainsaw clock_tick crackling_fire"
EXPECTED=40
if [ "$MODE" = all ]; then
    EXPECTED=250
elif [ "$MODE" != default ]; then
    echo "Unknown mode: $MODE (expected: all)" >&2
    exit 2
fi
QUERIES="$(cd "$(dirname "$0")/.." && pwd)/core/src/fixtures/esc50-bilingual-queries.tsv"

mkdir -p "$DEST/audio"
DEST=$(cd "$DEST" && pwd)
TMP="$DEST/.metadata.tmp"
curl --fail --location --silent --show-error --retry 3 "$BASE/meta/esc50.csv" -o "$TMP"
curl --fail --location --silent --show-error --retry 3 "$BASE/LICENSE" -o "$DEST/LICENSE"

: > "$DEST/labels.tsv"
: > "$DEST/manifest.tsv"
printf '# ESC-50 commit\t%s\n' "$ESC50_COMMIT" >> "$DEST/manifest.tsv"
printf '# opaque_name\toriginal_name\tcategory\tfold\tsha256\n' >> "$DEST/manifest.tsv"

SELECTED="$DEST/.selected.tmp"
awk -F, -v wanted="$CATEGORIES" -v all="$MODE" '
BEGIN { split(wanted, a, " "); for (i in a) keep[a[i]]=1 }
NR > 1 && (all == "all" || keep[$4]) && !seen[$2 SUBSEP $4]++ { print $1 "\t" $4 "\t" $2 }
' "$TMP" > "$SELECTED"

count=0
while IFS="	" read -r original category fold; do
    opaque=$(printf 'clip-%03d.wav' "$count")
    target="$DEST/audio/$opaque"
    curl --fail --location --silent --show-error --retry 3 "$BASE/audio/$original" -o "$target.tmp"
    mv "$target.tmp" "$target"
    sha=$(shasum -a 256 "$target" | awk '{print $1}')
    printf '%s\t%s\n' "$opaque" "$category" >> "$DEST/labels.tsv"
    printf '%s\t%s\t%s\t%s\t%s\n' "$opaque" "$original" "$category" "$fold" "$sha" >> "$DEST/manifest.tsv"
    count=$((count + 1))
done < "$SELECTED"

rm -f "$TMP" "$SELECTED"
if [ "$count" -ne "$EXPECTED" ]; then
    echo "Expected $EXPECTED fixtures, downloaded $count" >&2
    exit 1
fi
if [ "$MODE" = all ]; then
    for column in 2 3; do
        name=$([ "$column" = 2 ] && echo en || echo es)
        awk -F'\t' -v column="$column" 'NR == FNR { query[$1] = $column; next } { print query[$2] "\t" $1 "\t1" }' \
            "$QUERIES" "$DEST/labels.tsv" > "$DEST/judgments-$name.tsv"
    done
    echo "Wrote English and Spanish judgments for 50 queries."
fi

echo "Installed $count opaque-name ESC-50 clips in $DEST"
echo "Run:"
echo "  cd core"
echo "  zig build relevance -- \"\$WS_ORT_LIBRARY\" \"\$WS_CLAP_MODEL_DIR\" \"$DEST/audio\" \"$DEST/labels.tsv\""
