# Index tuning: measured, not assumed

Every index in [`31_indexes_tuned.sql`](../sql/31_indexes_tuned.sql) exists
because a captured baseline plan showed a specific problem. Every number below
came out of `EXPLAIN (ANALYZE, BUFFERS)` on the real 5.5M-row dataset.

The interesting results here are the three that *didn't* work.

## Method

- **Parallelism and JIT off** (`max_parallel_workers_per_gather = 0`, `jit = off`).
  Measuring access paths, not scheduler luck or compile-time noise.
- **Each query runs twice; only the second is recorded.** The first pays the
  cold-cache cost, and recording it would attribute buffer warm-up to the
  absence of an index.
- **`VACUUM ANALYZE` before each phase.** Without current statistics the
  baseline measures stale planner estimates rather than missing indexes, and
  index-only scans can't skip heap fetches.
- Plans are captured as JSON into `mart.plan_capture`, so before/after is
  diffed **in SQL** rather than by eyeballing two walls of text.

### One methodology correction worth recording

The first version of the comparison reported a single `buffers` figure —
`shared_hit + shared_read` summed together. That made the billing pivot's
genuine **3× reduction in disk I/O** look like a **264% regression**.

The two are not the same unit. `shared_read` is a page fetched from disk;
`shared_hit` is a page already in memory. An index-only scan walks a narrow
index and revisits its leaf pages repeatedly, so it accumulates enormous *hit*
counts while collapsing *read* counts. Adding them together hides precisely the
effect being measured. The report now separates them and leads with disk reads.

---

## Results

| Query | Baseline | Tuned | Speedup | Disk reads | Δ I/O |
|---|---:|---:|---:|---|---:|
| `patient_ledger_lookup` | 646.1 ms | 14.8 ms | **43.6×** | 134,902 → 0 | −100% |
| `emergency_encounters_by_org` | 63.3 ms | 2.6 ms | **24.6×** | 9,593 → 0 | −100% |
| `q1_department_load` | 62.4 ms | 3.5 ms | **17.7×** | 9,781 → 0 | −100% |
| `billing_pivot` | 12,641.4 ms | 4,282.4 ms | **3.0×** | 135,184 → 45,668 | −66% |
| `q5_readmission_window` | 82.7 ms | 84.2 ms | 1.0× | 9,969 → 8,303 | −17% |
| `ed_local_hour_rollup` | 80.1 ms | 79.3 ms | 1.0× | 0 → 0 | — |

Wall-clock figures move between runs — the rollups have ranged from 13× to 25×
across repeats — so treat the *magnitude* as approximate and the **ranking and
the disk-read column** as the stable results. `ed_local_hour_rollup` runs
entirely from cache in both phases, which is why it cannot move.

**A measurement trap worth naming.** Re-running `30_explain_baseline.sql` without
first dropping the tuning indexes captures a "baseline" that already has them,
and every speedup comes out at exactly 1.0×. That happened once here and the
numbers looked plausible enough to publish. The sequence must always be
**drop indexes → 30 → 31 → 32**.

### A benchmark bug worth admitting

`patient_ledger_lookup` originally reported **2.0×**. That number was wrong, and
the cause was my own benchmark:

```sql
WHERE t.patient_id = (SELECT patient_id FROM stg.claim_transactions
                       GROUP BY patient_id ORDER BY count(*) DESC LIMIT 1)
```

That subquery is a full aggregate over all 5.5M rows and it runs in **both**
phases. No index on `patient_id` can help it, so it dominated the timing and
buried the effect being measured. Resolving the target patient once into
`ref.benchmark_params` and inlining the literal gives the real figure: **39.5×**,
646 ms → 16 ms, disk reads to zero.

Storing the id rather than re-selecting it in the tuned phase also guarantees
both phases hit the same patient — a tie in row counts could otherwise swap the
target silently between runs.

### What worked

**`q1_department_load` — 24.3×.** Baseline filtered on `encounter_class` and
`start_ts`, then grouped. `ix_enc_class_start (encounter_class, start_ts)
INCLUDE (organization_id, provider_id, total_claim_cost)` matches that shape:
equality column first, range column second, output columns along for the ride
in `INCLUDE` so they never bloat the key. Sequential scan → index scan, and the
query stopped touching disk entirely.

**`billing_pivot` — 3.0×, on the largest table.** 5.5M ledger rows aggregated
by `claim_id`, reading five columns out of thirty-three.
`ix_txn_claim_type_covering (claim_id, txn_type) INCLUDE (amount, payments,
adjustments, transfers)` turns it into an **Index Only Scan with
`Heap Fetches: 0`** — confirmed in the plan JSON, not assumed. The index is
359 MB against a 1,059 MB table, so reading it instead of the heap is a 3×
saving on disk I/O.

---

## What didn't work — the useful part

### 1. The readmission index was never used

`ix_enc_patient_start (patient_id, start_ts)` was designed for the `LEAD(...)
OVER (PARTITION BY patient_id ORDER BY start_ts)` window. The plan is
**identical before and after** — `Seq Scan → Sort → WindowAgg` both times, and
`pg_stat_user_indexes` shows **0 scans** on the index.

The planner is right. The query has no selective predicate on `patient_id`: it
needs *every* inpatient encounter. Reading 100% of a table through an index
means random I/O across the whole heap plus the index pages on top — strictly
worse than a sequential scan and a sort. An index helps you *skip* rows. This
query skips nothing.

**A retracted claim.** An earlier version of this document reported that disk
reads got *52% worse* here (7,031 → 10,695) and explained it as the new indexes
evicting `stg.encounters` pages from shared buffers. That was a plausible story
about an unstable measurement. On a clean re-run from dropped indexes the same
comparison came out at **−17%** (10,439 → 8,679). The effect was cache state
between runs, not a property of the indexes, and it should not have been written
up as a finding on a single observation.

What *is* reproducible across runs: zero speedup, and `idx_scan = 0` on the
index built for this query.

### 2. The partial index lost to the composite index

`ix_enc_emergency_partial ... WHERE encounter_class = 'emergency'` is 808 kB —
**0.9% of the table**, against 31 MB (36%) for the full composite. Beautifully
small, and the planner never picked it: **0 scans**.

`emergency_encounters_by_org` still got 18.5× faster, using
`ix_enc_class_start` instead. That composite already covers the predicate *and*
carries `total_claim_cost` in `INCLUDE`, so it answers the query without a heap
visit. The partial index would have required one. Smaller lost to covering.

The prediction was wrong and the measurement is what settled it. A partial index
earns its place when no covering alternative exists — not automatically.

### 3. The control index behaved exactly as designed

`ix_enc_start_patient_WRONGORDER (start_ts, patient_id)` — same two columns as
`ix_enc_patient_start`, reversed — records **0 scans**, as intended.

Leading with `start_ts` produces global time order. The window function needs
rows grouped by patient *first*, then ordered by time within each patient. A
B-tree can only deliver that if `patient_id` leads. Column order is a property
of the query, not a style preference.

PG18's B-tree **skip scan** softens this for low-cardinality leading columns —
it can hop between distinct prefix values instead of scanning everything. It
does not rescue this case: `patient_id` has ~2,300 distinct values here and the
query needs all of them.

---

## Index inventory

| Index | Size | % of table | Chosen? |
|---|---:|---:|---|
| `ix_txn_claim_type_covering` | 359 MB | 34.0% | yes — index-only scan |
| `ix_txn_patient` | 76 MB | 7.1% | yes |
| `ix_enc_class_start` | 31 MB | 36.2% | yes |
| `ix_enc_provider` | 21 MB | 24.9% | yes |
| `ix_enc_patient_start` | 14 MB | 16.9% | **no — seq scan wins** |
| `ix_enc_start_patient_WRONGORDER` | 14 MB | 16.9% | **no — control, by design** |
| `ix_enc_emergency_partial` | 808 kB | 0.9% | **no — composite won** |

Scan counts cover only the six benchmark queries. An index at zero here may
still serve the Q3/Q5 analysis scripts, which aren't part of the capture —
"unused in this benchmark" is not the same claim as "useless".

---

## BRIN: 332× smaller, and still the wrong answer

[`33_brin_experiment.sql`](../sql/33_brin_experiment.sql) tests BRIN against
B-tree on `stg.encounters.start_ts`. A B-tree stores one entry per row; a BRIN
stores a min/max summary per 128-page block range, which makes it dramatically
smaller — but it only works if the column is **physically correlated with disk
order**, so that whole block ranges can be excluded.

The script measures that correlation *before* building anything:

| Column | Correlation | Verdict |
|---|---:|---|
| `patient_id` | 0.0459 | poor — BRIN will not help |
| `stop_ts` | 0.0440 | poor — BRIN will not help |
| `start_ts` | **0.0440** | **poor — BRIN will not help** |

0.044 is essentially random ordering. The reason is structural: the table was
loaded from six Synthea runs appended in sequence, and Synthea generates one
patient at a time with a complete lifetime history. So consecutive rows on disk
span decades, and every block range's min/max covers nearly the entire date
range. Nothing can be skipped.

The size advantage is real and enormous:

| | Size |
|---|---:|
| B-tree on `start_ts` | 7,984 kB |
| **BRIN on `start_ts`** | **24 kB** |
| Table, for scale | 84 MB |

**332× smaller.** And on a one-year range scan it loses to *everything*:

| Path | Time | Plan |
|---|---:|---|
| **B-tree** | **2.8 ms** | Index Only Scan |
| Seq scan, no index | 63.2 ms | Seq Scan |
| **BRIN** | **80.8 ms** | Bitmap Index Scan → Bitmap Heap Scan |

BRIN is slower than having **no index at all** — it pays for the index lookup and
then still visits nearly every heap page, because it excluded almost nothing.

The lesson isn't "BRIN is bad". It's that `pg_stats.correlation` answers the
question for free, before any index is built, and a 332× size advantage is worth
exactly nothing without it. BRIN would be the right call on an append-only table
whose timestamps march forward with disk order — which is what a real hospital's
encounter table looks like, and what this synthetic one does not.

Both experiment indexes are dropped at the end of the script. It's an
experiment, not schema.

---

## What I'd do next

Three items previously listed here are now done and folded into the sections
above: the `patient_ledger_lookup` benchmark is fixed (2.0× → 39.5×), the BRIN
question is answered, and `ix_enc_start_patient_WRONGORDER` is dropped
automatically at the end of [`32_explain_after.sql`](../sql/32_explain_after.sql)
once its zero-scan result has been reported. `31_indexes_tuned.sql` recreates it,
so a fresh run of the full sequence still demonstrates it.

Remaining:

- **Reconsider `ix_enc_patient_start`.** Useless for the full-table window scan,
  but it would matter for a per-patient lookup — a patient timeline screen. The
  benchmark doesn't contain that query; a real workload would. Keeping it is a
  bet on a workload that isn't measured here, which is worth being explicit
  about rather than quietly leaving in.
- **Reconsider `ix_enc_emergency_partial`** for the same reason in reverse: it
  lost to the composite index on the one query that could use it, so on current
  evidence it is 808 kB of pure write cost.
- **Revisit BRIN if the load order changes.** Loading encounters sorted by
  `start_ts` would raise the correlation from 0.044 toward 1.0 and flip the
  result entirely. That is a property of the ETL, not of the data.
- **Extended statistics on `(encounter_class, organization_id)`.** The estimate
  accuracy report at the end of `32` is where to look first if any plan starts
  misbehaving — a bad row estimate is a different problem from a missing index
  and adding indexes will not fix it.
