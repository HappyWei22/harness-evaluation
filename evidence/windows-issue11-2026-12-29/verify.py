"""Check public excerpts against prior public receipts. Does not read Office files."""
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def require(ok, label):
    if not ok:
        raise ValueError(label)


def check_logs(doc, old):
    public = ROOT / "evidence/windows-issue7-p1-2026-12-04/run-evidence/runs.json"
    original = json.loads(public.read_bytes())["runs"][2]
    timeline = json.loads((HERE / "r03-receipts.json").read_bytes())
    require(original["id"] == timeline["id"] == "R03", "R03 identity")
    for name, stamp in timeline["events"].items():
        require(stamp == original["events"][name]["at"], name)
    pre, post = timeline["reports"]
    require(not pre["terminal"] and not pre["archive_complete"] and post["terminal"]
            and post["archive_complete"] and post["clean_restore"], "R03 phases")
    require(pre["outputs"] == post["outputs"] and len(pre["outputs"]) == 3, "R03 outputs")
    require(post["sha256"] == old["records"][2]["host_report"], "R03 recovery")
    for file in original["files"]:
        row = post["outputs"][file["format"]]
        require(row["sha256"] == file["sha256"] and row["bytes"] == file["bytes"]
                and row["host_matches"] and not row["missing"], file["format"])
    require(set(timeline["receipts"]) == {"accepted", "terminated", "archived", "cleaned"}
            and all(r["report_sha256"] == post["sha256"] for r in timeline["receipts"].values()),
            "R03 lifecycle")
    samples = timeline["snapshots"]
    require(samples[1]["time"] == doc["workspace_R03"]["last_absent"]
            and samples[2]["time"] == doc["workspace_R03"]["first_present"]
            and not samples[1]["formats"] and set(samples[2]["formats"]) == set(post["outputs"]),
            "R03 file observations")
    review = json.loads((HERE / "review-excerpts.json").read_bytes())
    require(review["review_id"] == doc["review_id"], "review identity")
    activities = {r["id"]: r for r in doc["activities"]}
    logs = review["logs"]
    for part in logs.values():
        require(activities[part["id"]]["code"] == part["code"], part["id"])
    require(sum(line.endswith(" ... ok") for line in logs["policy"]["lines"]) == 16, "policy")
    for case, ref in zip(logs["legacy"]["cases"], old["records"], strict=True):
        require(case["id"] == ref["id"] and case["flags"] == ref["flags"]
                and case["footer"] == ref["footer"] and case["pages"] == 112
                and case["sha256"] == ref["raw"], case["id"])
    replay = json.loads((HERE / "windows-replay.json").read_bytes())
    for name in ("extra_order.py", "download.ps1", "replay.py"):
        require(sha256((HERE / name).read_bytes()).hexdigest() == replay["script_sha256"][name], name)
    steps = replay["result"]["steps"]
    require([s["exit"] for s in steps] == [0, 0, 2], "replay exit codes")
    require(len(steps[0]["observations"]["host"]) == 8 and
            len(steps[0]["observations"]["traces"]) == 2, "two orders")
    for step in steps[1:]:
        cases = [{k: v for k, v in row.items() if k != "error"} for row in step["observations"]]
        require(cases == doc["tests"][step["name"]]["cases"], step["name"])
    print("Logs linked: R03 receipts, 16 tests, 60 prior checks, 672 pages and replay cases.")


def main():
    doc = json.loads((HERE / "observations.json").read_bytes())
    old = json.loads((HERE.parent / "windows-issue8-2026-12-16/review.json").read_bytes())
    require(doc["raw_manifest"] == old["raw_manifest"], "archive index")
    require(set(doc["review_programs"]) == {"office.py", "review.py", "policy.py"}, "program set")
    for name, digest in doc["review_programs"].items():
        body = (ROOT / "checks/art04_authorization" / name).read_bytes()
        windows = body.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        require(sha256(windows).hexdigest() == digest, name)
    check_logs(doc, old)
    records = doc["records"]
    require([r["id"] for r in records] == [f"R{i:02}" for i in range(1, 7)], "six runs")
    for new, ref in zip(records, old["records"], strict=True):
        rid = ref["id"]
        require(new["id"] == rid and new["minutes"] == ref["minutes"], rid)
        require(len(new["sha256"]) == 3 and new["sha256"] == ref["raw"], rid + " receipt")
        require(new["bad_vs_summary"] == ref["worksheet_share_mismatches"], rid + " share")
        require(new["bad_count"] == ref["summary_count_mismatches"], rid + " count")
    require(doc["verified"] == doc["read"] == 18 and doc["partial"] == 0, "file totals")
    acts = doc["activities"]
    require(len({r["id"] for r in acts}) == len(acts), "activity ids")
    require(Counter(r["activity"] for r in acts) == Counter(doc["counts"]), "activity totals")
    require(doc["counts"]["产品运行"] == 0, "no new dispatch")
    require(doc["workbench_id"] in {r["id"] for r in acts}, "replay source")
    for name, n in [("download", 7), ("queue", 13)]:
        cases = doc["tests"][name]["cases"]
        require(len(cases) == len({r["case"] for r in cases}) == n, name)
        misses = [r["case"] for r in cases if not r["ok"]]
        require(misses == ([] if name == "download" else ["contradictory_missing"]), name)
        print(name, n, "unexpected:", misses)
    print("Verified public links to 18 receipts. No original files or human sign-off checked.")
    for key in ("name", "name_old", "fallback"):
        print(key, dict(Counter(r[key] for r in records)))


if __name__ == "__main__":
    main()
