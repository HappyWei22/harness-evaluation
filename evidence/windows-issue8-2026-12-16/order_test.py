"""Offline only. Replay two orders against the published single-task Yuanbao gate and queue."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing
from datetime import datetime, timedelta, timezone

HERE = Path(__file__).resolve().parent
ROOT = Path(sys.argv[1]).resolve() if len(sys.argv)>1 else HERE.parents[1]
RUNNER = ROOT / "tools/windows-workbench-multiproduct"
def verify(ok, reason):
    if not ok:
        raise RuntimeError(reason)

def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

def check_host():
    ps = RUNNER/"runner-src/gate/windows/yuanbao_host.ps1"
    verify(sha(ps)=="3c35499703327a4f244c471fcfea087ee0b8d853909a81c55d7171e1233a6ef5","unexpected host version")
    shell = Path(os.environ["SystemRoot"])/"System32/WindowsPowerShell/v1.0/powershell.exe"
    states = json.loads(subprocess.check_output([str(shell),"-NoProfile","-NonInteractive","-File",
                          str(HERE/"host_order.ps1"),"-Source",str(ps)]))
    verify(len(states)==8 and sum(x["restore_eligible"] for x in states)==1,"host gates")
    return states

def scenario(tmp, order, states):
    from startup_lock import acquire_startup_lock
    from attempt_ledger import initialize_attempt_ledger, register_attempt, UnclosedAttempt
    from submission_permit import initialize_submission_tables, issue_submission_permit, begin_submission
    from attempt_completion import initialize_completion_table, CompletionNotVerified
    import run_yuanbao_task as y
    from store import Queue
    from desktop_diagnostics import DesktopDiagnostics
    from runner import read_ledger
    q=Queue(tmp/"queue", [], "simulation")
    gate=DesktopDiagnostics(q,tmp)
    y.LEDGER=tmp/"attempts.sqlite3"
    initialize_attempt_ledger(y.LEDGER)
    initialize_submission_tables(y.LEDGER)
    initialize_completion_table(y.LEDGER)
    a,b="wb-"+"a"*24,"wb-"+"b"*24
    checkpoint=next(iter(y.YUANBAO_CHECKPOINTS))
    cp=y.YUANBAO_CHECKPOINTS[checkpoint]
    out="output/result.txt"
    data=b"test"
    request={"outputs":[out],"expect":{out:"test"},"request_id":a}
    with q.connect() as db:
        db.execute("INSERT INTO batches VALUES ('order-test','test','now')")
        for ident in (a,b):
            db.execute("INSERT INTO jobs (id,batch,product,baseline,task,package,state,queued_at) VALUES (?, 'order-test','元宝',?,?,'unused','queued','now')",
                       (ident,checkpoint,json.dumps(request|{"request_id":ident})))
    job,fresh=q.claim()
    verify(fresh and job["id"]==a,"first claim")
    work=tmp/"diagnostics"/a
    target=work/"results"/out
    target.parent.mkdir(parents=True)
    path=work/"host-report.json"
    trace=[]
    def check_blocked(label):
        gate.tick(q.jobs()[0],False)
        current,new=q.claim()
        verify(current["id"]==a and not new and q.jobs()[1]["state"]=="queued","premature second claim")
        verify(not read_ledger(tmp,a).get("closed_at"),"premature close")
        try:
            register_attempt(y.LEDGER,b,"diagnostic")
        except UnclosedAttempt as e:
            verify(e.attempt_id==a,"wrong blocking job")
        else:
            raise RuntimeError("second attempt was admitted")
        trace.append(dict(event=label,closed=False,second="queued",admission="blocked"))
    def finish(report, expected):
        path.write_text(json.dumps(report),encoding="utf-8")
        try:
            result=y.finish_run(work,request,path,report,checkpoint)
        except (RuntimeError,CompletionNotVerified) as e:
            verify(expected and expected in str(e),repr(e))
            return
        verify(not expected and result["verdict"]=="pass","unexpected finish")
    with acquire_startup_lock(tmp/"startup-lock.sqlite3"):
        register_attempt(y.LEDGER,a,"diagnostic")
        permit=issue_submission_permit(y.LEDGER,a,"mock",datetime.now(timezone.utc)+timedelta(minutes=2),kind="diagnostic")
        begin_submission(y.LEDGER,a,permit,"mock")
        t=f=False
        for event in (order[0],order[0],order[1]):
            if event=="file":
                f=True
                target.write_bytes(data)
            else:
                t=True
            state=next(v for v in states if (v["terminal"],v["file"],v["delivery"])==(t,f,f))
            report=dict(RunId=a,ProductSubmissions=1,Accepted=True,TerminalObserved=t,ArchiveComplete=state["archive"],
                        CheckpointName=checkpoint,CheckpointId=cp,Model=y.MODEL,ThinkingMode=y.THINKING_MODE,
                        CleanRestore=False,Outputs=[dict(Path=out,HostMatches=f,Missing=not f,Size=len(data),
                                                       Sha256=hashlib.sha256(data).hexdigest())])
            verify(state["restore_eligible"]==(t and f),"early restore eligibility")
            finish(report,"未取得完整关账回执")
            check_blocked(event if not(t and f) else event+" (both present, awaiting restore)")
            trace[-1].update(terminal=t,file=f,restore_eligible=state["restore_eligible"])
        report.update(CleanRestore=True,RestoredState="Off",RestoredCheckpointId=cp)
        finish(report|{"RunId":b},"未取得完整关账回执")
        check_blocked("wrong run id")
        target.write_bytes(b"bad")
        finish(report,"changed after")
        check_blocked("corrupt host copy")
        target.write_bytes(data)
        finish(report,None)
        closed=read_ledger(tmp,a)
        verify(closed["closed_at"] and set(closed["completion_receipts"])==set(y.COMPLETION_EVENTS),"missing receipt")
        gate.tick(q.jobs()[0],False)
        verify(q.jobs()[0]["state"]=="closed","queue not closed")
        finish(report,"open diagnostic attempt")
        verify(read_ledger(tmp,a)==closed,"duplicate close")
        with closing(sqlite3.connect(y.LEDGER)) as db:
            counts=[db.execute("SELECT count(*) FROM "+table).fetchone()[0] for table in ("attempt_completion","submissions")]
        verify(counts==[1,1],"completion/submission count")
        nxt,fresh=q.claim()
        verify(fresh and nxt["id"]==b and not q.claim()[1],"second claim")
        register_attempt(y.LEDGER,b,"diagnostic")
        trace.append(dict(event="valid then duplicate",closed=True,second="claimed once",
                          ledger_closures=counts[0],synthetic_submission_markers=counts[1],duplicate_rejected=True))
    return dict(order=list(order),steps=trace)

def main():
    states=check_host()
    cfg=runpy.run_path(str(RUNNER/"启动.py"))
    vals=cfg["config_values"](json.loads((RUNNER/"配置.example.json").read_bytes()))
    with tempfile.TemporaryDirectory() as td:
        temp=Path(td).resolve()
        cfg["write_sources"](temp,cfg["load_sources"](vals))
        sys.path.insert(0,str(temp/"工作台"))
        sys.path.insert(0,str(temp/"gate/windows"))
        cases=[scenario(temp/str(i),seq,states) for i,seq in enumerate([("file","terminal"),("terminal","file")])]
    now=datetime.now(timezone.utc)
    print(json.dumps(dict(id="ORDER-"+now.strftime("%Y%m%dT%H%M%S%fZ"),activity="自测",time=now.isoformat(),
        task_version="Issue8-order-v1",product_version="不适用，元宝单题公开模板 1a847a2",model="未调用",skills="未调用",
        tools=["Python "+sys.version.split()[0],"Windows PowerShell","SQLite"],permissions="临时目录，普通用户",
        evidence="E1 自测结果，E2 模拟事件与程序输出",verdict="通过",product_runs=0,actual_dispatches=0,
        scripts={p.name:sha(p) for p in [Path(__file__),HERE/"host_order.ps1",RUNNER/"运行器指纹.json"]},
        host=states,traces=cases),indent=2,ensure_ascii=False))
if __name__=="__main__":
    main()
