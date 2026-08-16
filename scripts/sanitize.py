"""
sanitize.py -- quarantine structurally malformed rows from the Synthea CSVs.

WHY THIS EXISTS
---------------
Synthea's CSV exporter is not thread-safe. Its worker threads write to
the same file without synchronising, and occasionally two records land on
one line: the tail of record A and the head of record B fuse into a
single corrupted field, producing a line with 65 fields instead of 33.

Postgres COPY, correctly, refuses the entire load over this.

The corruption is NOT recoverable. In a fused line, record A has lost its
last field and record B has lost its id -- both are truncated at the seam
and there is no way to know what was there. So these rows are
quarantined, never repaired. Inventing the missing values would be worse
than dropping them: it would inject fabricated data into tables the rest
of the project treats as source truth.

WHAT IT WRITES (and what it never touches)
------------------------------------------
    data/raw/csv/          <- YOUR ORIGINALS. Never modified, never moved.
    data/raw/load/         <- what the loader reads.
    data/raw/quarantine/   <- every rejected row, with its line number.

Files that are already clean are HARDLINKED into load/ rather than
copied, so this costs no meaningful disk for the ~2.4 GB of good data.
Only a file that actually needed filtering gets a real second copy.

Nothing here is silent. Every rejected row is preserved with its original
line number and field count, counts are printed per file, and if any file
exceeds 0.1% corruption the script fails outright -- at that point the
right answer is to regenerate the dataset, not to clean it.

Usage:
    python scripts/sanitize.py [data/raw]
"""

import csv
import json
import os
import shutil
import sys

# Corruption above this fraction means something systemic is wrong and
# filtering is the wrong response.
MAX_BAD_FRACTION = 0.001

# Synthea description fields are long, and a fused line concatenates two
# of them. The stdlib default limit is not enough.
csv.field_size_limit(10_000_000)


def link_or_copy(src, dst):
    """Hardlink when possible, copy when not. Same content either way."""
    if os.path.exists(dst):
        os.remove(dst)
    try:
        os.link(src, dst)
        return "linked"
    except OSError:
        shutil.copy2(src, dst)
        return "copied"


def sanitize(src_path, load_dir, quar_dir):
    name = os.path.basename(src_path)
    tmp_path = os.path.join(load_dir, name + ".tmp")
    load_path = os.path.join(load_dir, name)
    quar_path = os.path.join(quar_dir, name)

    total = 0
    bad = 0

    with open(src_path, "r", newline="", encoding="utf-8") as src, \
         open(tmp_path, "w", newline="", encoding="utf-8") as dst, \
         open(quar_path, "w", newline="", encoding="utf-8") as quar:

        reader = csv.reader(src)
        writer = csv.writer(dst, lineterminator="\n")
        qwriter = csv.writer(quar, lineterminator="\n")

        try:
            header = next(reader)
        except StopIteration:
            print(f"  {name:<26} EMPTY")
            return {"rows": 0, "quarantined": 0, "load_path": None}

        width = len(header)
        writer.writerow(header)
        qwriter.writerow(["_line_number", "_field_count"] + header)

        for row in reader:
            total += 1
            if len(row) == width:
                writer.writerow(row)
            else:
                bad += 1
                qwriter.writerow([reader.line_num, len(row)] + row)

    frac = bad / total if total else 0.0

    if frac > MAX_BAD_FRACTION:
        os.remove(tmp_path)
        raise SystemExit(
            f"\nFAIL: {name} is {frac:.2%} corrupt, above the "
            f"{MAX_BAD_FRACTION:.2%} threshold.\n"
            f"Filtering is not the right fix at this scale -- regenerate."
        )

    if bad == 0:
        # Nothing was stripped, so the rewritten copy is byte-equivalent
        # to the original. Discard it and hardlink instead.
        os.remove(tmp_path)
        os.remove(quar_path)
        how = link_or_copy(src_path, load_path)
        print(f"  {name:<26} {total:>9,} rows  clean ({how})")
    else:
        os.replace(tmp_path, load_path)
        print(f"  {name:<26} {total:>9,} rows  {bad} quarantined ({frac:.4%})")

    return {"rows": total, "quarantined": bad, "load_path": load_path}


def main():
    raw_dir = sys.argv[1] if len(sys.argv) > 1 else "data/raw"
    csv_dir = os.path.join(raw_dir, "csv")
    load_dir = os.path.join(raw_dir, "load")
    quar_dir = os.path.join(raw_dir, "quarantine")

    if not os.path.isdir(csv_dir):
        raise SystemExit(f"No such directory: {csv_dir}. Run scripts/generate.ps1 first.")

    os.makedirs(load_dir, exist_ok=True)
    os.makedirs(quar_dir, exist_ok=True)

    print(f"== sanitising {csv_dir} ==")
    print(f"   originals are read-only; output goes to {load_dir}\n")

    report = {}
    grand_total = grand_bad = 0

    for name in sorted(os.listdir(csv_dir)):
        if not name.endswith(".csv"):
            continue
        result = sanitize(os.path.join(csv_dir, name), load_dir, quar_dir)
        report[name] = result
        grand_total += result["rows"]
        grand_bad += result["quarantined"]

    with open(os.path.join(raw_dir, "sanitize_report.json"), "w") as fh:
        json.dump(report, fh, indent=2)

    print(f"\n{grand_total:,} rows scanned, {grand_bad:,} quarantined "
          f"({grand_bad / grand_total:.5%})" if grand_total else "nothing scanned")

    if grand_bad:
        print(f"Rejected rows preserved with line numbers in {quar_dir}")
    print(f"Loader should read from {load_dir}")


if __name__ == "__main__":
    main()
