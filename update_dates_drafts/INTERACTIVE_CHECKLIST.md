# Interactive Checklist — Diagnose & Fix `prc.update-dates`

**Goal:** Find out why `prc.update-dates` exports 243,435 rows / 780 prefixes when the truth source (`prc.prefix-count`, see `filepro-inventory-status-cache.json`) shows 246,675 rows / 824 prefixes. 44 active brand prefixes (APA=635 records, ANA=249, BPX=153, AXL=45, ATS=80, ARL=51, …) are silently absent from our export.

**Hypothesis:** A selection set was created (or inherited) during the interactive `rreport` setup that compiled `tok.update-dates` / `out.update-dates`. filePro selection sets persist across batch invocations and silently filter records.

---

## Step 0 — Snapshot current state (BEFORE anything)

```
ls -la /appl/filepro/stiinvtr/{prc,tok,out}.update-dates
md5sum /appl/filepro/stiinvtr/{prc,tok,out}.update-dates
ls -la /appl/filepro/stiinvtr/sel.* 2>/dev/null
```

Note the timestamps and md5s. If anything goes sideways we want to know exactly what changed.

---

## Step 1 — List ALL selection sets on stiinvtr

Any `sel.*` file in `/appl/filepro/stiinvtr/` is a saved selection. Selections may also be **active in memory** for a format without a sel.* file on disk if they were defined during interactive setup and saved into `tok.update-dates`.

```
ls -la /appl/filepro/stiinvtr/sel.*
ls -la /appl/filepro/stiinvtr/ | grep -i sel
```

Expected: a handful of legitimate selections (e.g. `sel.estatus*`). Note them; we won't touch any.

---

## Step 2 — Inspect what `tok.update-dates` actually carries

The tok file is a binary holding the compiled format definition AND any selection criteria. Compare its size against a reference format that we know works correctly:

```
ls -la /appl/filepro/stiinvtr/tok.* | sort -k5 -n
```

Look for `tok.prefix-count` (the working format) vs `tok.update-dates` (ours). If our tok is much larger than prefix-count's, that's a strong indicator we baked in extra criteria. Also peek at the first ~200 bytes:

```
strings /appl/filepro/stiinvtr/tok.update-dates | head -40
strings /appl/filepro/stiinvtr/tok.prefix-count | head -40
```

Look for any field-comparison strings, date constants, or selection-set names embedded in update-dates that don't appear in prefix-count.

---

## Step 3 — Re-enter the format interactively, examine selection criteria

```
cd /appl/fpmerge
export TERM=ansi FPTERM=ansi FP=/appl/fp PFSKIPLOCKED=1
/appl/fp/rreport stiinvtr -f update-dates
```

No `-A` flag — we want the interactive menu.

### What you'll see and what to do:

**Screen 1: "OUTPUT FORMAT"**
Shows current settings: ASCII export, `stpexp=stiinvtr_update_dates.txt`, `R=\n F=\t`. Hit **Enter** through each field (don't change anything) until you reach the menu.

**Screen 2: Main menu (typically a row of options at the bottom)**
Look for a `Selection` or `[SELECT]` option. Press the corresponding letter/F-key.

**Screen 3: Selection criteria screen**
This is the smoking gun. If you see any criteria like:
- `Field NN equals XXXX`
- `@cd >= 01/01/20`
- `@ud is not blank`
- Or anything other than a fully empty selection screen

**…that's our bug.** Note the criteria verbatim, then clear them: typically **F1** or **C** or **CLEAR** (varies by termcap; the action bar will show options). After clearing, the screen should show no criteria.

**Screen 4: Save**
Exit selection (typically **ESC** or **Q**). When prompted to save the format changes, answer **Yes**. This rewrites `tok.update-dates` / `out.update-dates` with the cleared selection.

**Screen 5: Run prompt**
When asked "Run report now?", answer **No** — we'll run the batch test separately.

If Screen 3 shows NO criteria at all, the bug is somewhere else and we'll pivot to Hypothesis B (date-type coercion). Note that and exit without saving.

---

## Step 4 — Verify tok/out changed (if you cleared criteria)

```
ls -la /appl/filepro/stiinvtr/{tok,out}.update-dates
md5sum /appl/filepro/stiinvtr/{tok,out}.update-dates
```

Compare md5s against Step 0. If they changed, the selection clear was saved.

---

## Step 5 — Re-run the batch export and re-count

```
cd /appl/fpmerge
rm -f /appl/fpmerge/stiinvtr_update_dates.txt
time /appl/fp/rreport stiinvtr -f update-dates -A 2>&1 | tail -5
wc -l /appl/fpmerge/stiinvtr_update_dates.txt
awk -F'\t' '{print substr($1,1,3)}' /appl/fpmerge/stiinvtr_update_dates.txt | sort -u | wc -l
```

**Targets:**
- Row count: ~246,675 (matching inventory-status total_items)
- Distinct prefixes: ~824 (matching inventory-status total_prefixes)

If rows ≈ 246,675 and prefixes ≈ 824, the selection-set was indeed the bug — proceed to Step 6.

If still 243,435 / 780, Hypothesis A is wrong — stop and report back; we'll explore Hypothesis B.

---

## Step 6 — Spot-check the previously-missing prefixes

```
for p in APA ANA BAR ATS AXL BPX; do
  n=$(awk -F'\t' -v p="$p" 'substr($1,1,3)==p {c++} END {print c+0}' /appl/fpmerge/stiinvtr_update_dates.txt)
  echo "$p: $n rows"
done
```

**Expected:** APA=635, ANA=249, BAR=7, ATS=80, AXL=45, BPX=153 (or close — small drift is fine since data may have moved since the inventory-status cache was built at 09:34).

---

## Step 7 — Re-run the wrapper dry-run

```
~/agent_pim_prod_to_filepro/gen_update_dates.sh --dry-run --verbose
```

Then verify counts:

```
jq '.prefix_dates | keys | length' /var/www/html/react-menu/filepro-update-dates-cache.json.new.dryrun
# expect: ~824
```

And compare deltas vs live cache one more time:

```
comm -23 <(jq -r '.prefix_dates|keys[]' /var/www/html/react-menu/filepro-update-dates-cache.json | sort) \
         <(jq -r '.prefix_dates|keys[]' /var/www/html/react-menu/filepro-update-dates-cache.json.new.dryrun | sort) \
  | while read p; do n=$(jq -r ".prefixes.$p // 0" /var/www/html/react-menu/filepro-inventory-status-cache.json); [ "$n" != "0" ] && echo "REAL BUG: $p has $n records still missing"; done
```

**Target:** No output (zero real bugs remaining).

---

## Step 8 — Restore the wrapper's cleanup line

We disabled it for diagnostic. Restore before any production run:

```
cp ~/agent_pim_prod_to_filepro/update_dates_drafts/gen_update_dates.sh.draft.bak.before_keep_export \
   ~/agent_pim_prod_to_filepro/gen_update_dates.sh
sed -n '170,175p' ~/agent_pim_prod_to_filepro/gen_update_dates.sh
# verify line 173 is `rm -f "$EXPORT_FILE"` (uncommented)
```

---

## Step 9 — Promote (only if Steps 5–7 all passed)

```
~/agent_pim_prod_to_filepro/gen_update_dates.sh --verbose
ls -la /var/www/html/react-menu/filepro-update-dates-cache.json
jq '.prefix_dates | keys | length' /var/www/html/react-menu/filepro-update-dates-cache.json
```

Then hard-refresh `https://acct.ear.net/react-menu/stimport` and confirm the Updated column populates for ~824 brands.

---

## Rollback (if Step 9 makes things worse)

The wrapper writes via atomic `.new.$$` → `mv` so the previous cache is overwritten — no backup is automatically retained. Before promoting, save a copy:

```
cp /var/www/html/react-menu/filepro-update-dates-cache.json \
   /var/www/html/react-menu/filepro-update-dates-cache.json.bak.before_promote_$(date +%Y%m%d_%H%M)
```

To roll back:

```
cp /var/www/html/react-menu/filepro-update-dates-cache.json.bak.before_promote_<TIMESTAMP> \
   /var/www/html/react-menu/filepro-update-dates-cache.json
```

---

## If Hypothesis A is wrong — fallback diagnostic for Hypothesis B

If Step 3 reveals NO selection criteria, the issue is structural in the format. Try recreating the format from scratch:

```
# 1. Backup current
cp /appl/filepro/stiinvtr/prc.update-dates /appl/filepro/stiinvtr/prc.update-dates.bak.$(date +%Y%m%d)
mv /appl/filepro/stiinvtr/{tok,out}.update-dates /tmp/  # (so they recompile on next interactive run)

# 2. Rerun interactive setup, pay close attention to any prompts about field types or date handling
/appl/fp/rreport stiinvtr -f update-dates

# 3. Compare the rebuilt tok size against the original
ls -la /tmp/tok.update-dates /appl/filepro/stiinvtr/tok.update-dates
```

If the rebuilt tok is meaningfully different size, the original setup baked in something we didn't intend.

---

## Reference: source-of-truth counts as of 2026-04-29 09:34

- `inventory-status-cache.json`: 824 prefixes, 246,675 items, generated by `prc.prefix-count`
- Our `prc.update-dates` currently produces: 780 prefixes, 243,435 items (44 prefixes / 3,240 rows short)
- Live `update-dates-cache.json` (Apr 26 18:43 snapshot): 671 prefixes (stale, predates many active brands)
