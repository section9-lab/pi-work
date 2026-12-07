#!/usr/bin/env python3
"""Enforce the streaming render budget recorded in scripts/markdown-budget.json.

Reads the MARKDOWN_PERF lines written by scripts/benchmark-markdown-window.sh
(run-*.log under the benchmark root), takes the median per (batch, scenario),
and fails when a scenario is missing or a measured metric exceeds its budget.

Usage: scripts/check-markdown-budget.py [benchmark-root]
"""

import json
import pathlib
import statistics
import sys

ROOT = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "build/MarkdownWindowBenchmark")
BUDGET = json.loads(pathlib.Path(__file__).with_name("markdown-budget.json").read_text())


def load_records(root: pathlib.Path):
    records = []
    for path in sorted(root.glob("run-*.log")):
        for line in path.read_text(errors="replace").splitlines():
            if line.startswith("MARKDOWN_PERF "):
                records.append(json.loads(line.removeprefix("MARKDOWN_PERF ")))
    return records


def median(records, batch, scenario, metric):
    values = [
        row[metric]
        for row in records
        if row.get("batch") == batch and row.get("scenario") == scenario and metric in row
    ]
    return statistics.median(values) if values else None


def main() -> int:
    records = load_records(ROOT)
    if not records:
        print(f"FAIL no MARKDOWN_PERF records under {ROOT}; the benchmark did not run")
        return 1

    failures = []
    batches = sorted({row["batch"] for row in records})
    missing = sorted(
        scenario
        for scenario in BUDGET["required_scenarios"]
        if not any(row.get("scenario") == scenario for row in records)
    )
    for scenario in missing:
        failures.append(f"missing scenario {scenario}")

    absolute_batch = BUDGET.get("absolute_batch")

    def ratio(records_for_batch, scenario):
        baseline = median(records, records_for_batch, "open_cold_1000", "cpu_ms")
        value = median(records, records_for_batch, scenario, "cpu_ms")
        if baseline is None or value is None or baseline <= 0:
            return None
        return value / baseline

    print(f"# Streaming render budget (batches: {', '.join(map(str, batches))})")
    print("| batch | scenario | metric | measured | budget | status |")
    print("| ---: | --- | --- | ---: | ---: | --- |")

    for batch in batches:
        for rule in BUDGET["rules"]:
            for scenario in rule["scenarios"]:
                for metric in ("max_cpu_to_open_cold", "max_gap_p95_ms", "max_gap_max_ms", "max_first_frame_ms"):
                    limit = rule.get(metric)
                    if limit is None:
                        continue
                    if metric == "max_cpu_to_open_cold":
                        measured = ratio(batch, scenario)
                        label = "cpu_ms / open_cold.cpu_ms"
                    else:
                        if batch != absolute_batch:
                            continue
                        measured = median(records, batch, scenario, metric.removeprefix("max_"))
                        if measured is None:
                            continue
                        label = metric.removeprefix("max_")
                    if measured is None:
                        continue
                    ok = measured <= limit
                    print(
                        f"| {batch} | {scenario} | {label} | {measured:.2f} | {limit:.2f} | {'ok' if ok else 'OVER'} |"
                    )
                    if not ok:
                        failures.append(
                            f"batch {batch} {scenario} {label}={measured:.2f} exceeds {limit:.2f}"
                        )

    if failures:
        print("\nFAIL " + "; ".join(failures))
        return 1
    print("\nok: streaming render budget respected")
    return 0


if __name__ == "__main__":
    sys.exit(main())
