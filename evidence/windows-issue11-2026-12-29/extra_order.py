"""Offline single-job gate tests. Fixture based on Issue 8 order_test.py, no host invocation."""
import json, sys, tempfile, runpy, hashlib
from datetime import datetime, timezone, timedelta
from pathlib import Path
root=Path(__file__).resolve().parent
runner=root/'tools/windows-workbench-multiproduct'
def case(tmp,label):
    from startup_lock import acquire_startup_lock
    from attempt_ledger import initialize_attempt_ledger, register_attempt, UnclosedAttempt
    from submission_permit import initialize_submission_tables, issue_submission_permit, begin_submission
    from attempt_completion import initialize_completion_table,CompletionNotVerified,close_completed_attempt
    from store import Queue
    from desktop_diagnostics import DesktopDiagnostics
    from runner import read_ledger
    import run_yuanbao_task as y
    q=Queue(tmp/'queue',[],'simulation')
    gate=DesktopDiagnostics(q,tmp)
    y.LEDGER=tmp/'attempts.sqlite3'
    for init in (initialize_attempt_ledger,initialize_submission_tables,initialize_completion_table):init(y.LEDGER)
    a,b='wb-'+'a'*24,'wb-'+'b'*24
    checkpoint=next(iter(y.YUANBAO_CHECKPOINTS));cp=y.YUANBAO_CHECKPOINTS[checkpoint]
    out='output/result.txt'
    request=dict(outputs=[out],expect={out:'test'},request_id=a)
    with q.connect() as db:
        db.execute("INSERT INTO batches VALUES ('order-test','test','now')")
        for ident in (a,b):
            db.execute("INSERT INTO jobs (id,batch,product,baseline,task,package,state,queued_at) VALUES (?, 'order-test','元宝',?,?,'unused','queued','now')",(ident,checkpoint,json.dumps(request|{'request_id':ident})))
    job,fresh=q.claim()
    assert job['id']==a and fresh
    work=tmp/'diagnostics'/a
    path=work/'host-report.json'
    target=work/'results'/out
    target.parent.mkdir(parents=True)
    data=b'nope' if label=='wrong_content' else b'test'
    row=dict(Path=out,HostMatches=True,Missing=False,Size=len(data),Sha256=hashlib.sha256(data).hexdigest())
    report=dict(RunId=a,ProductSubmissions=1,Accepted=True,TerminalObserved=True,ArchiveComplete=True,
        CheckpointName=checkpoint,CheckpointId=cp,Model=y.MODEL,ThinkingMode=y.THINKING_MODE,
        CleanRestore=True,RestoredState='Off',RestoredCheckpointId=cp,Outputs=[row])
    if label in ('download_failed','contradictory_missing'):
        row.update(HostMatches=False,Missing=True)
        for k in ('Size','Sha256'):row.pop(k)
        if label=='download_failed':report.update(CleanRestore=False,ArchiveComplete=False)
    elif label=='wrong_disk_path':(target.parent/'other.txt').write_bytes(data)
    else:target.write_bytes(data)
    if label=='wrong_receipt_path':row['Path']='output/other.txt'
    if label=='host_mismatch':row['HostMatches']=False
    if label=='wrong_checkpoint':report['RestoredCheckpointId']='different'
    if label=='no_restore':report.pop('CleanRestore')
    if label=='download_unconfirmed':report.update(ArchiveComplete=False,CleanRestore=False)
    if label=='wrong_run':report['RunId']=b
    if label=='no_terminal':report['TerminalObserved']=False
    path.write_text(json.dumps(report),encoding='utf-8')
    expected={'ok':'pass','wrong_content':'task_wrong_content'}.get(label,'blocked')
    with acquire_startup_lock(tmp/'lock.sqlite3'):
        register_attempt(y.LEDGER,a,'diagnostic')
        permit=issue_submission_permit(y.LEDGER,a,'mock',datetime.now(timezone.utc)+timedelta(minutes=2),kind='diagnostic')
        begin_submission(y.LEDGER,a,permit,'mock')
        error=None
        try:
            if label=='no_cleaned_receipt':
                receipts=work/'receipts';receipts.mkdir()
                for event in ('accepted','terminated','archived'):
                    (receipts/(event+'.json')).write_text(json.dumps(dict(event=event,attempt_id=a)),encoding='utf8')
                close_completed_attempt(y.LEDGER,a,receipts,kind='diagnostic')
                actual='closed'
            else:actual=y.finish_run(work,request,path,report,checkpoint)['verdict']
        except (RuntimeError,CompletionNotVerified) as e:
            actual='blocked';error=str(e)
        closed=bool(read_ledger(tmp,a).get('closed_at'))
        gate.tick(q.jobs()[0],False)
        state=q.jobs()[1]['state']
        current,new=q.claim()
        second=(current['id']==b and new)
        blocked=(current['id']==a and not new and state=='queued')
        try:register_attempt(y.LEDGER,b,'diagnostic');admitted=True
        except UnclosedAttempt as e:
            assert e.attempt_id==a
            admitted=False
        ok=actual==expected and (closed and second and admitted if expected!='blocked' else not closed and blocked and not admitted)
        return dict(case=label,expect=expected,actual=actual,error=error,closed=closed,queue_before_claim=state,second_claimed=second,second_admitted=admitted,ok=ok)
if __name__=='__main__':
    if not __debug__:raise RuntimeError('use Python without -O')
    cfg=runpy.run_path(str(runner/'启动.py'))
    vals=cfg['config_values'](json.loads((runner/'配置.example.json').read_bytes()))
    with tempfile.TemporaryDirectory() as td:
        tmp=Path(td).resolve()
        cfg['write_sources'](tmp,cfg['load_sources'](vals))
        sys.path[:0]=[str(tmp/'工作台'),str(tmp/'gate/windows')]
        results=[case(tmp/l,l) for l in ('download_failed','download_unconfirmed','wrong_disk_path','wrong_receipt_path','host_mismatch','no_terminal','no_restore','no_cleaned_receipt','wrong_checkpoint','wrong_run','ok','wrong_content','contradictory_missing')]
        print(json.dumps(results,ensure_ascii=False,indent=2))
        sys.exit(0 if all(x['ok'] for x in results) else 2)
