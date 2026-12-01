"""Run a frozen workbench task in the dedicated Doubao Work virtual machine."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import sqlite3
import subprocess
import time
from uuid import uuid4

from attempt_completion import COMPLETION_EVENTS, CompletionNotVerified, close_completed_attempt, close_skipped_diagnostic
from attempt_ledger import register_attempt, require_no_open_attempt
from host_powershell import windows_powershell
from run_workbuddy_copy_line import check_results, elevation_cancelled, host_command, validate_task as validate_windows_task
from startup_lock import StartupLockBusy, WINDOWS_LOCK_DATABASE, acquire_windows_startup_lock
from submission_permit import begin_submission, issue_submission_permit
from task_request import atomic_write_json, freeze_request, load_manifest, sha256_bytes


PACKAGE = Path(__file__).resolve().parent
CONTROL = WINDOWS_LOCK_DATABASE.parent
LEDGER = CONTROL / "attempts.sqlite3"
WORKBENCH_BASELINE = "@@CFG:doubao.checkpoint_1_name@@"
REASONING = "高"
VM_ID = "@@CFG:doubao.vm_id@@"
CHECKPOINT_ID = "@@CFG:doubao.checkpoint_1_id@@"
COPY_LINE = PACKAGE.parents[1] / "tasks" / "copy-line-v1" / "task.json"
DATA_EXTENSIONS = {".txt", ".csv", ".tsv", ".json", ".md", ".xlsx", ".docx", ".pptx", ".pdf", ".png", ".jpg", ".jpeg"}


def validate_task(task: dict) -> None:
    validate_windows_task(task, "豆包工作")
    for name in task.get("inputs") or []:
        if Path(name).suffix.lower() not in DATA_EXTENSIONS:
            raise ValueError(f"豆包工作入口只接受数据文件作为题包材料，无法使用 {name!r}。")


def release_once(work: Path, request: dict):
    raw = (work / "dispatch-ready.json").read_bytes()
    ready = json.loads(raw)
    run_id = request["request_id"]
    prompt = request["prompt"].replace("\r\n", "\n")
    expected = {
        "RunId": run_id, "VmId": VM_ID, "CheckpointId": CHECKPOINT_ID,
        "Workspace": rf"C:\Users\@@CFG:doubao.user@@\Documents\DOUBAO-{run_id[3:]}",
        "PromptSha256": request["prompt_sha256"], "DraftSha256": sha256_bytes(prompt.encode("utf-8")),
        "Inputs": request["inputs"], "Outputs": request["outputs"], "VerifiedDraft": True, "SendEnabled": True,
        "Reasoning": REASONING,
    }
    if any(ready.get(key) != value for key, value in expected.items()):
        raise RuntimeError("现场题面、工作目录或输入文件与题库冻结记录不一致。")
    if not ready.get("Model") or ready.get("Permission") != "按需确认":
        raise RuntimeError("豆包模型或当前交互权限无法核对。")
    if not ready["Model"].endswith(f" {REASONING}"):
        raise RuntimeError(f"豆包模型按钮未确认推理强度为「{REASONING}」。")
    fingerprint = sha256_bytes(raw)
    expires = datetime.now(timezone.utc) + timedelta(seconds=42)
    register_attempt(LEDGER, run_id, "diagnostic")
    permit = issue_submission_permit(LEDGER, run_id, fingerprint, expires, kind="diagnostic")
    begin_submission(LEDGER, run_id, permit, fingerprint)
    atomic_write_json(work / "dispatch-release.json", {
        **ready, "PermitId": permit, "BindingSha256": fingerprint, "ExpiresAt": expires.isoformat(),
    })


def finish_run(work: Path, request: dict, report_path: Path, report: dict) -> None:
    if (report.get("RunId") != request["request_id"] or report.get("ProductSubmissions") != 1
            or not all(report.get(key) is True for key in ("Accepted", "TerminalObserved", "ArchiveComplete", "CleanRestore"))
            or report.get("RestoredCheckpointId") != CHECKPOINT_ID or report.get("RestoredState") != "Off"):
        raise RuntimeError(report.get("Error") or "豆包工作未取得完整关账回执。")
    score = check_results(work / "results", request, report["Outputs"])
    atomic_write_json(work / "result-check.json", score)
    if score["verdict"] == "collection_incomplete":
        raise RuntimeError("回收文件仍缺少核验依据。")
    run_id = report["RunId"]
    report_hash = sha256_bytes(report_path.read_bytes())
    receipts = work / "receipts"
    for event in COMPLETION_EVENTS:
        atomic_write_json(receipts / f"{event}.json", {
            "attempt_id": run_id, "event": event, "host_report": str(report_path), "host_report_sha256": report_hash,
        })
    close_completed_attempt(LEDGER, run_id, receipts, kind="diagnostic")
    atomic_write_json(work / "ledger-result.json", {"RunId": run_id, "Closed": True, "Kind": "diagnostic"})
    print(f"Result: {score['verdict']}", flush=True)


def recovery_request(control: Path, run_id: str) -> dict | None:
    work = control / "diagnostics" / run_id
    try:
        request = json.loads((work / "request.json").read_bytes())
        original = json.loads((work / "host-report.json").read_bytes())
        raw = (work / "dispatch-ready.json").read_bytes()
        ready = json.loads(raw)
        release = json.loads((work / "dispatch-release.json").read_bytes())
        invocation = json.loads((work / "dispatch-invoked.json").read_bytes())
        workspace = rf"C:\Users\@@CFG:doubao.user@@\Documents\DOUBAO-{run_id[3:]}"
        if (request["request_id"] != run_id or original["ProductSubmissions"] != 1
                or not original["Desktop"]["BootUtc"]
                or any(record.get("RunId") != run_id or record.get("Workspace") != workspace
                       for record in (original, ready, release, invocation))
                or any(record.get("VmId") != VM_ID or record.get("CheckpointId") != CHECKPOINT_ID
                       for record in (original, ready, release))
                or any(record.get("PromptSha256") != request["prompt_sha256"] for record in (ready, release, invocation))
                or release["BindingSha256"] != sha256_bytes(raw)
                or release["PermitId"] != invocation["PermitId"] or not invocation["InvokedAt"]
                or not ready["ProcessId"] or not ready["WindowHandle"]):
            return None
        uri = (control / "attempts.sqlite3").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=2)) as db:
            verified = db.execute("""
                SELECT p.permit_id, p.binding_fingerprint FROM attempts a
                JOIN submissions s USING (attempt_id) JOIN submission_permits p USING (attempt_id)
                WHERE a.attempt_id=? AND a.kind='diagnostic' AND a.closed_at IS NULL AND p.consumed_at IS NOT NULL
            """, (run_id,)).fetchone()
        if verified == (release["PermitId"], release["BindingSha256"]):
            return request
    except (OSError, ValueError, TypeError, KeyError, sqlite3.Error):
        pass
    return None


def finish_recovery(work: Path, request: dict, path: Path, report: dict) -> None:
    if report.get("RecoveryAction") != "Skip":
        finish_run(work, request, path, report)
        return
    run_id = request["request_id"]
    if (report.get("RunId") != run_id or report.get("Verdict") != "skipped" or report.get("ProductSubmissions") != 1
            or report.get("CleanRestore") is not True or report.get("RestoredCheckpointId") != CHECKPOINT_ID
            or report.get("RestoredState") != "Off"):
        raise RuntimeError("豆包场次未取得跳过及恢复回执。")
    report_hash = sha256_bytes(path.read_bytes())
    receipts = work / "receipts"
    for event in ("skipped", "cleaned"):
        atomic_write_json(receipts / f"{event}.json", {
            "attempt_id": run_id, "event": event, "host_report": str(path), "host_report_sha256": report_hash,
        })
    close_skipped_diagnostic(LEDGER, run_id, receipts)
    atomic_write_json(work / "ledger-result.json", {"RunId": run_id, "Closed": True, "Kind": "diagnostic", "Skipped": True})


def recover_run(work: Path, action: str, timeout: int) -> int:
    try:
        with acquire_windows_startup_lock():
            request = recovery_request(CONTROL, work.name)
            if not request:
                raise RuntimeError("找不到匹配的原场提交凭证和未关账记录。")
            path = work / "recovery-report.json"
            # A crash after restore must never start another VM session merely to close the ledger.
            if path.is_file():
                report = json.loads(path.read_bytes())
                if report.get("CleanRestore") is True:
                    finish_recovery(work, request, path, report)
                    return 0
            command = [
                str(windows_powershell()), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                "-File", str(PACKAGE / "doubao_host.ps1"), "-WorkDirectory", str(work),
                "-TurnSeconds", str(timeout), "-RecoveryAction", action,
            ]
            with (work / "recovery-host-output.txt").open("ab") as log:
                process = subprocess.run(host_command(command), stdin=subprocess.DEVNULL, stdout=log,
                                         stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NO_WINDOW)
            report = json.loads(path.read_bytes()) if path.is_file() else {}
            if process.returncode or not report.get("CleanRestore"):
                raise RuntimeError(report.get("Error") or "原场恢复未完成，请查看恢复日志。")
            finish_recovery(work, request, path, report)
            return 0
    except (OSError, ValueError, RuntimeError, StartupLockBusy, CompletionNotVerified, sqlite3.Error) as error:
        atomic_write_json(work / "recovery-error.json", {
            "RunId": work.name, "Action": action, "Error": str(error),
            "At": datetime.now(timezone.utc).isoformat(),
        })
        print(error, flush=True)
        return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--request-id")
    parser.add_argument("--task", type=Path, default=COPY_LINE)
    parser.add_argument("--checkpoint", choices=[WORKBENCH_BASELINE], default=WORKBENCH_BASELINE)
    parser.add_argument("--timeout", type=int, choices=range(20, 1801), metavar="20-1800", default=300)
    parser.add_argument("--probe", action="store_true", help="prepare the desktop and draft, then restore without sending")
    parser.add_argument("--recover", choices=("Retry", "Skip"))
    args = parser.parse_args()
    run_id = args.request_id or f"wb-{uuid4().hex[:24]}"
    if not re.fullmatch(r"wb-[a-f0-9]{24}", run_id):
        parser.error("invalid workbench request ID")

    work = CONTROL / "diagnostics" / run_id
    if args.recover:
        if not args.request_id or args.probe or not work.is_dir():
            parser.error("recovery requires an existing request ID")
        return recover_run(work, args.recover, args.timeout)
    work.mkdir(parents=True, exist_ok=False)
    print(work, flush=True)
    released = False
    startup_error = None
    started = datetime.now(timezone.utc)
    try:
        manifest = args.task.resolve()
        validate_task(json.loads(manifest.read_bytes()))
        task = load_manifest(manifest)
        for relative in task["inputs"]:
            if not (manifest.parent / relative).resolve().is_relative_to(manifest.parent):
                raise ValueError(f"题包材料超出题目目录 {relative}")
        request, _ = freeze_request(work, run_id, manifest)
        if (any(request[key] != task[key] for key in ("prompt", "outputs", "expect"))
                or request["task_id"] != task["task_id"] or request["task_version"] != task["version"]
                or [item["path"] for item in request["inputs"]] != task["inputs"]):
            raise RuntimeError("准备期间题包清单发生变化。")

        command = [
            str(windows_powershell()), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File", str(PACKAGE / "doubao_host.ps1"), "-WorkDirectory", str(work),
            "-CheckpointName", args.checkpoint, "-TurnSeconds", str(args.timeout), "-Reasoning", REASONING,
        ]
        if args.probe:
            command.append("-Probe")
        with acquire_windows_startup_lock():
            require_no_open_attempt(LEDGER)
            log_path = work / "host-output.txt"
            release_error = None
            with log_path.open("wb") as log:
                process = subprocess.Popen(host_command(command), stdin=subprocess.DEVNULL,
                                           stdout=log, stderr=subprocess.STDOUT,
                                           creationflags=subprocess.CREATE_NO_WINDOW)
                while process.poll() is None:
                    if not (args.probe or released or release_error) and (work / "dispatch-ready.json").is_file():
                        try:
                            release_once(work, request)
                            released = True
                        except Exception as error:
                            release_error = error
                    time.sleep(0.65)
            if release_error:
                raise release_error

            report_path = work / "host-report.json"
            if not report_path.is_file():
                if elevation_cancelled(log_path):
                    startup_error = "elevation_cancelled"
                    raise RuntimeError("Windows 管理员授权已取消，题面尚未发送。")
                raise RuntimeError(f"豆包宿主进程退出（代码 {process.returncode}），未生成报告。请查看 host-output.txt。")
            report = json.loads(report_path.read_bytes())
            if args.probe:
                if (report.get("RunId") != run_id or report.get("ProductSubmissions") != 0
                        or report.get("Reasoning") != REASONING
                        or not report.get("CleanRestore") or report.get("Verdict") != "pass"):
                    raise RuntimeError(report.get("Error") or "豆包界面预检未通过。")
                print("Probe passed, product submissions: 0", flush=True)
                return 0
            if report.get("Error"):
                raise RuntimeError(report["Error"])
            finish_run(work, request, report_path, report)
            return 0
    except Exception as error:
        atomic_write_json(work / "runner-error.json", {
            "RunId": run_id, "Activity": "product_run" if released else "interface_preflight",
            "StartedAt": started.isoformat(), "FinishedAt": datetime.now(timezone.utc).isoformat(),
            "Verdict": "blocked", "Error": str(error), "ReleasePublished": released, "StartupError": startup_error,
        })
        print(str(error), flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
