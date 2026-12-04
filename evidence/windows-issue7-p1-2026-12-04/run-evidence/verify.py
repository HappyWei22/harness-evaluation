"""Reconcile the published ART04 event excerpts, file receipts and page rows."""

import csv
from datetime import datetime, timedelta
import json
from pathlib import Path
import re


def check(condition, message):
    if not condition:
        raise ValueError(message)


def verify(folder):
    runs = json.loads((folder / "runs.json").read_bytes())["runs"]
    with (folder / "pages.csv").open(encoding="utf-8", newline="") as stream:
        pages = list(csv.DictReader(stream))
    check(len(runs) == 6 and len({r["id"] for r in runs}) == 6, "Run count or public IDs")
    check(len(pages) == 672 and {p["run"] for p in pages} == {r["id"] for r in runs}, "Page coverage")
    last_closed = None
    outputs = 0
    for run in runs:
        name = run["id"]
        events = run["events"]
        times = {key: datetime.fromisoformat(entry["at"]) for key, entry in events.items() if entry.get("at")}
        sources = run["sources"]
        check(all(re.fullmatch("[0-9a-f]{64}", v["sha256"]) for v in sources.values()), f"{name} source fingerprints")
        for event in events.values():
            check(event["source"] in sources, f"{name} event source")
        check(events["dispatch"]["count"] == events["close"]["ledger_submissions"] == 1, f"{name} one submission")
        check(events["accept"]["linked_user_messages"] == 1, f"{name} matched user message")
        check(events["terminal"]["verified"] and events["restore"]["verified"] and events["close"]["completion_records"] == 1,
              f"{name} terminal, restore and closure")
        check(times["dispatch"] <= times["accept"] <= times["terminal"] <= times["restore"] <= times["close"], f"{name} time order")
        check(last_closed is None or last_closed < times["dispatch"], f"{name} serial order")
        last_closed = times["close"]
        deadline = times["dispatch"] + timedelta(minutes=run["limit_minutes"])
        if "stop" in events:
            check(events["terminal"]["status"] == "ended_after_stop" and deadline <= times["stop"] <= times["terminal"], f"{name} stop threshold")
            check(events["before_stop"]["active_stop_controls"] == 1 and times["before_stop"] <= times["stop"], f"{name} before stop")
            check(events["terminal"]["active_stop_controls"] == 0, f"{name} stop no longer active")
        else:
            check(events["terminal"]["status"] == "completed" and times["terminal"] <= deadline, f"{name} normal ending")
        files = run["files"]
        check(len(files) == 3 and {x["format"] for x in files} == {"xlsx", "pptx", "docx"}, f"{name} file formats")
        for file in files:
            check(file["bytes"] > 0 and re.fullmatch("[0-9a-f]{64}", file["sha256"]), f"{name} Office fingerprint")
            check(file["host_matches"] and file["parseable"] and all(file[k] in sources for k in ("source", "parse_source")),
                  f"{name} Office receipt")
        outputs += len(files)
        ordered = [p for p in pages if p["run"] == name]
        check([int(p["page"]) for p in ordered] == list(range(1, 113)), f"{name} page index")
        pairs = 0
        for page in ordered:
            both = page["month"] == page["version"] == "correct" and page["readable"] == "yes"
            check(page["both"] == ("yes" if both else "no"), f"{name} page {page['page']} flags")
            pairs += both
        summary = run["pages"]
        check(summary["both"] == pairs and summary["expected"] == summary["actual"] == len(ordered) == 112, f"{name} page tally")
        check(summary["unreadable"] == sum(p["readable"] == "no" for p in ordered), f"{name} unreadable count")
        check(summary["missing"] == summary["extra"] == 0, f"{name} slide count exceptions")
        check(summary["numeric_month"] == sum(p["numeric_month"] == "yes" for p in ordered), f"{name} numeric months")
        check(summary["pptx_sha256"] == next(x["sha256"] for x in files if x["format"] == "pptx"), f"{name} page-file binding")
        check(summary["source"] in sources, f"{name} page source")
        print(f"{name} {run['product']} | 1 send | 3 files | {pairs}/112")
    print(f"Verified {len(runs)} runs, {outputs} file receipts, {len(pages)} page rows.")


if __name__ == "__main__":
    verify(Path(__file__).resolve().parent)
