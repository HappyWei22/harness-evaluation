"""Cross-check public excerpts only. Original files require the controlled review package."""
from pathlib import Path
import csv,json,hashlib,subprocess,sys
ROOT=Path(__file__).resolve().parent
PREV=ROOT.parent/"windows-issue7-p1-2026-12-04/run-evidence"
read=lambda p:json.loads(p.read_bytes())
def check(test, reason):
    if not test:
        raise ValueError(reason)
def main():
    subprocess.run([sys.executable,"-B","-X","utf8",str(PREV/"verify.py")],check=True)
    old=read(PREV/"runs.json")["runs"]
    new=read(ROOT/"review.json")["records"]
    with (PREV/"pages.csv").open(encoding="utf-8-sig",newline="") as f:
        rows=list(csv.DictReader(f))
    check(len(new)==len(old)==6,"missing run")
    for x,y in zip(new,old,strict=True):
        key=x["id"]
        check((key,x["conditions"],x["minutes"],x["registration"])==
              (y["id"],y["configuration"],y["limit_minutes"],y["registration_sha256"]),key)
        check(x["raw"]=={v["format"]:v["sha256"] for v in y["files"]},key+" files")
        check(x["host_report"]==y["sources"]["host_report"]["sha256"] and
              x["source_pages"]==y["sources"]["page_judgments"]["sha256"],key+" sources")
        group=[r for r in rows if r["run"]==key]
        check(x["month"]==sum(a["month"]=="correct" for a in group),key+" month")
        check(x["footer"]==sum(a["both"]=="yes" for a in group)==y["pages"]["both"],key+" footer")
        flags=x["flags"]
        check(set(flags)==set("X1 X2 X3 P1 P2 P3 P4 P5 W1 W2".split()) and
              all(type(v) is bool for v in flags.values()),key+" fields")
        check(flags["P5"]==(x["footer"]==112) and x["old_score_preserved"],key+" previous result")
        print(key, x["product"], "Excel/PPT/Word", [sum(v for k,v in flags.items() if k.startswith(t)) for t in "XPW"])
    order=read(ROOT/"order_result.json")
    check(order["product_runs"]==0 and len(order["host"])==8 and
          all(t["restore_eligible"]==(t["file"] and t["terminal"] and t["delivery"]) for t in order["host"]),"restore")
    check({tuple(t["order"]) for t in order["traces"]}=={("terminal","file"),("file","terminal")},"orders")
    for t in order["traces"]:
        steps=t["steps"]
        check(len(steps)==6 and all(not s["closed"] and s["second"]=="queued" and s["admission"]=="blocked"
                                      for s in steps[:-1]),"early close")
        check(steps[-1]["duplicate_rejected"] and steps[-1]["ledger_closures"]==1 and
              steps[-1]["second"]=="claimed once","duplicate")
    print("Public evidence verified. Original files and human sign-off excluded.")
if __name__=="__main__":
    main()
