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
| `q1_department_load` | 83.8 ms | 3.4 ms | **24.3×** | 6,843 → 0 | −100% |
| `emergency_encounters_by_org` | 62.4 ms | 3.4 ms | **18.5×** | 6,655 → 0 | −100% |
| `billing_pivot` | 12,790.9 ms | 4,281.3 ms | **3.0×** | 135,184 → 45,668 | −66% |
| `patient_ledger_lookup` | 2,499.8 ms | 1,230.7 ms | **2.0×** | 269,707 → 0 | −100% |
| `q5_readmission_window` | 83.2 ms | 76.9 ms | 1.1× | 7,031 → 10,695 | **+52%** |
| `ed_local_hour_rollup` | 78.1 ms | 82.1 ms | 1.0× | 0 → 0 | — |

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

**Disk reads actually got 52% worse** (7,031 → 10,695) with the indexes in
place. Nothing about the query changed; the new indexes consumed shared buffers
and evicted `stg.encounters` pages that had previously been cached. Indexes are
not free even for queries that ignore them.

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

## What I'd do next

- **Drop `ix_enc_start_patient_WRONGORDER`** once the comparison has been read.
  It exists to be looked at, not kept.
- **Reconsider `ix_enc_patient_start`.** Useless for the full-table window scan,
  but it would matter for a per-patient lookup — a patient timeline screen. The
  benchmark doesn't contain that query; a real workload would.
- **Fix the `patient_ledger_lookup` benchmark.** It embeds
  `(SELECT patient_id … GROUP BY … ORDER BY count(*) DESC LIMIT 1)`, so a full
  aggregate over 5.5M rows dominates the measurement and understates what the
  index does for the lookup itself. The 2.0× is a floor, not the real figure.
- **Consider BRIN on `start_ts`.** Encounters are broadly time-ordered on disk;
  BRIN would be a fraction of the B-tree's size for range scans.
