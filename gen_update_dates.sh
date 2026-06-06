#!/usr/bin/env bash
#
# gen_update_dates.sh - Build per-prefix update-date cache for stiinvtr
#
# Output: /var/www/html/react-menu/filepro-update-dates-cache.json
# Format: { "error":null, "prefix_dates":{ "ABE":{"date":"10/12/24","source":"ud"}, ... },
#          "generated":"<ISO8601>", "prefixes_queried":<n>, "runtime_s":<n> }
#
# Strategy: ONE rreport pass over all stiinvtr records (vs. 707 per-prefix calls
# in the legacy /tmp/gen_update_dates.sh). Aggregates max(@ud) per 3-char prefix
# in awk, falls back to max(@cd) if no record in that prefix has ever been updated.
#
# Drop-in replacement for legacy /tmp/gen_update_dates.sh (which ran ~4-5 min);
# new wall time should be ~5-15 sec.
#
# Usage:
#   gen_update_dates.sh           # production: writes cache atomically
#   gen_update_dates.sh --dry-run  # writes to .new.dryrun, does NOT replace cache
#   gen_update_dates.sh --verbose  # echoes progress to stderr
#
set -euo pipefail

# ---------- config ----------
CACHE_DIR="/var/www/html/react-menu"
CACHE_FILE="${CACHE_DIR}/filepro-update-dates-cache.json"
EXPORT_DIR="/appl/fpmerge"
EXPORT_FILE="${EXPORT_DIR}/stiinvtr_update_dates.txt"
FORMAT_NAME="update-dates"     # corresponds to /appl/filepro/stiinvtr/prc.update-dates
TABLE="stiinvtr"
PREFIX_RE='^[A-Z]{2,10}-'      # match prefix-N pattern (2-10 uppercase letters then dash)

DRY_RUN=0
VERBOSE=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --verbose|-v) VERBOSE=1 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $arg" >&2; exit 2 ;;
  esac
done

log() { [ "$VERBOSE" = 1 ] && echo "[$(date +%H:%M:%S)] $*" >&2 || true; }

# ---------- preflight ----------
if [ "$(id -un)" != "filepro" ]; then
  echo "ERROR: must run as user 'filepro' (current: $(id -un))" >&2
  exit 1
fi
if [ ! -x /appl/fp/rreport ]; then
  echo "ERROR: /appl/fp/rreport not found or not executable" >&2
  exit 1
fi
if [ ! -f "/appl/filepro/${TABLE}/prc.${FORMAT_NAME}" ]; then
  echo "ERROR: missing /appl/filepro/${TABLE}/prc.${FORMAT_NAME}" >&2
  echo "       Install prc.update-dates from update_dates_drafts/ first." >&2
  exit 1
fi
if [ ! -d "$CACHE_DIR" ]; then
  echo "ERROR: cache dir not found: $CACHE_DIR" >&2
  exit 1
fi
if [ ! -w "$CACHE_DIR" ] && [ "$DRY_RUN" = 0 ]; then
  echo "ERROR: cache dir not writable by $(id -un): $CACHE_DIR" >&2
  exit 1
fi

# filePro env (per CLAUDE.md operational rules)
export TERM=ansi FPTERM=ansi FP=/appl/fp PFSKIPLOCKED=1
export PATH=/appl/fp:/usr/bin:/bin:$PATH

# ---------- run rreport (single pass) ----------
mkdir -p "$EXPORT_DIR"
rm -f "$EXPORT_FILE"
log "starting rreport ${TABLE} -f ${FORMAT_NAME} (single full-table pass)"
T0=$(date +%s)
cd "$EXPORT_DIR"

if ! /appl/fp/rreport "$TABLE" -f "$FORMAT_NAME" -A </dev/null >/dev/null 2>&1; then
  echo "ERROR: rreport failed" >&2
  exit 3
fi
RREPORT_S=$(( $(date +%s) - T0 ))
log "rreport done in ${RREPORT_S}s"

if [ ! -s "$EXPORT_FILE" ]; then
  echo "ERROR: export file empty or missing: $EXPORT_FILE" >&2
  exit 4
fi
ROW_COUNT=$(wc -l < "$EXPORT_FILE")
log "export rows: ${ROW_COUNT}"

# ---------- aggregate per prefix ----------
# TSV columns from prc.update-dates: 1=item-number  2=@cd  3=@ud
# prefix = letters before first dash in column 1
# date = @ud if non-empty, else @cd; source code records which one
# To avoid string-compare bugs across MM/DD/YY year-boundaries, we convert each
# date to YYYY-MM-DD via mktime, then keep the max (epoch). At output time we
# reformat to MM/DD/YY for backward compatibility with the React renderer.

log "aggregating per-prefix max date in awk"
T1=$(date +%s)
AGG_TSV=$(awk -F'\t' -v re="$PREFIX_RE" '
  function to_epoch(s,    a, mm, dd, yy, yyyy, ts) {
    # Accept MM/DD/YY or MM/DD/YYYY
    if (s == "" || s == "  /  /  ") return 0
    n = split(s, a, "/")
    if (n != 3) return 0
    mm = a[1] + 0; dd = a[2] + 0; yy = a[3] + 0
    if (mm < 1 || mm > 12 || dd < 1 || dd > 31) return 0
    yyyy = (yy < 100) ? (yy < 70 ? 2000 + yy : 1900 + yy) : yy
    ts = mktime(sprintf("%04d %02d %02d 12 00 00", yyyy, mm, dd))
    return (ts < 0) ? 0 : ts
  }
  $1 ~ re {
    n = split($1, a, "-"); prefix = a[1]
    cd_e = to_epoch($2)
    ud_e = to_epoch($3)
    # Per-record effective date + source
    if (ud_e > 0) { eff = ud_e; src = "ud"; raw = $3 }
    else if (cd_e > 0) { eff = cd_e; src = "cd"; raw = $2 }
    else next
    if (eff > max[prefix]) {
      max[prefix] = eff; src_of[prefix] = src; raw_of[prefix] = raw
    }
  }
  END {
    for (p in max) printf "%s\t%s\t%s\n", p, raw_of[p], src_of[p]
  }
' "$EXPORT_FILE" | sort)
AGG_S=$(( $(date +%s) - T1 ))
PREFIX_COUNT=$(printf '%s\n' "$AGG_TSV" | grep -c $'\t' || true)
log "aggregated ${PREFIX_COUNT} prefixes in ${AGG_S}s"

if [ "$PREFIX_COUNT" -lt 100 ]; then
  echo "ERROR: prefix count suspiciously low (${PREFIX_COUNT}); refusing to overwrite cache" >&2
  exit 5
fi

# ---------- emit JSON via jq ----------
TIMESTAMP=$(date -Iseconds)
TOTAL_S=$(( $(date +%s) - T0 ))
JSON=$(printf '%s\n' "$AGG_TSV" | /bin/jq -Rn --arg ts "$TIMESTAMP" --arg n "$PREFIX_COUNT" --arg rt "$TOTAL_S" '
  [ inputs
    | select(length>0)
    | split("\t")
    | { (.[0]): { date: .[1], source: .[2] } }
  ]
  | add // {}
  | { error: null, prefix_dates: ., generated: $ts,
      prefixes_queried: ($n|tonumber), runtime_s: ($rt|tonumber) }
')

# ---------- atomic write (or dry-run) ----------
if [ "$DRY_RUN" = 1 ]; then
  OUT="${CACHE_FILE}.new.dryrun"
  printf '%s' "$JSON" > "$OUT"
  echo "[dry-run] wrote ${OUT} ($(wc -c < "$OUT") bytes, ${PREFIX_COUNT} prefixes, ${TOTAL_S}s total)"
else
  TMP="${CACHE_FILE}.new.$$"
  printf '%s' "$JSON" > "$TMP"
  # quick sanity: must be valid JSON and contain the prefix_dates key
  /bin/jq -e '.prefix_dates | length > 0' "$TMP" >/dev/null || {
    echo "ERROR: emitted JSON failed validation; not promoting" >&2
    rm -f "$TMP"
    exit 6
  }
  mv "$TMP" "$CACHE_FILE"
  echo "OK: wrote ${CACHE_FILE} ($(wc -c < "$CACHE_FILE") bytes, ${PREFIX_COUNT} prefixes, ${TOTAL_S}s)"
fi

# ---------- cleanup ----------
rm -f "$EXPORT_FILE"
