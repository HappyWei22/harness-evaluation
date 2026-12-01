"""Run a frozen task through the Codex Windows desktop in its dedicated VM."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time
from uuid import uuid4

from attempt_completion import close_completed_attempt
from attempt_ledger import register_attempt, require_no_open_attempt
from host_powershell import windows_powershell
from run_workbuddy_copy_line import check_results, elevation_cancelled, host_command, validate_task as validate_windows_task
from startup_lock import WINDOWS_LOCK_DATABASE, acquire_windows_startup_lock
from submission_permit import begin_submission, issue_submission_permit
from task_request import atomic_write_json, freeze_request, load_manifest, sha256_bytes


PACKAGE = Path(__file__).resolve().parent
CONTROL = WINDOWS_LOCK_DATABASE.parent
LEDGER = CONTROL / "attempts.sqlite3"
COPY_LINE = PACKAGE.parents[1] / "tasks" / "copy-line-v1" / "task.json"
VM_ID = "@@CFG:codex.vm_id@@"
CHECKPOINTS = {
    "@@CFG:codex.checkpoint_1_name@@": "@@CFG:codex.checkpoint_1_id@@",
    "@@CFG:codex.checkpoint_2_name@@": "@@CFG:codex.checkpoint_2_id@@",
    "@@CFG:codex.checkpoint_3_name@@": "@@CFG:codex.checkpoint_3_id@@",
}
WORKBENCH_BASELINE = "@@CFG:codex.checkpoint_3_name@@"
DATA_INPUT_EXTENSIONS = {".txt", ".csv", ".tsv", ".xlsx", ".docx", ".pptx", ".pdf"}


def validate_task(task: dict) -> None:
    validate_windows_task(task, "Codex")
    for name in task.get("inputs") or []:
        if Path(name).suffix.lower() not in DATA_INPUT_EXTENSIONS:
            raise ValueError(f"Codex 自动信任工作区仅支持已核准的数据文件类型，无法使用输入文件：{name}")


def dispatch_binding(work: Path, request: dict, checkpoint_id: str) -> tuple[dict, str]:
    raw = (work / "dispatch-ready.json").read_bytes()
    ready = json.loads(raw)
    run_id = request["request_id"]
    workspace = rf"C:\Users\@@CFG:codex.user@@\Documents\{run_id}"
    binding = {
        "RunId": run_id, "VmId": VM_ID, "CheckpointId": checkpoint_id,
        "Workspace": workspace, "PromptSha256": request["prompt_sha256"],
        "Inputs": request["inputs"], "Outputs": request["outputs"],
        "VerifiedDraft": True, "SendEnabled": True,
    }
    if any(ready.get(key) != value for key, value in binding.items()):
        raise RuntimeError("The live Codex draft does not match the frozen request.")
    return binding, sha256_bytes(raw)


def release_once(work: Path, request: dict, checkpoint_id: str) -> None:
    binding, fingerprint = dispatch_binding(work, request, checkpoint_id)
    run_id = request["request_id"]
    expires = datetime.now(timezone.utc) + timedelta(seconds=45)
    register_attempt(LEDGER, run_id, "diagnostic")
    permit = issue_submission_permit(LEDGER, run_id, fingerprint, expires, kind="diagnostic")
    begin_submission(LEDGER, run_id, permit, fingerprint)
    atomic_write_json(work / "dispatch-release.json", {
        **binding, "PermitId": permit, "BindingSha256": fingerprint, "ExpiresAt": expires.isoformat(),
    })


def verify_recovery_admission(work: Path, request: dict, checkpoint_id: str) -> None:
    binding, fingerprint = dispatch_binding(work, request, checkpoint_id)
    release = json.loads((work / "dispatch-release.json").read_bytes())
    attempted = json.loads((work / "dispatch-attempted.json").read_bytes())
    if (request["request_id"] != work.name or
            any(release.get(key) != value for key, value in binding.items()) or
            release.get("BindingSha256") != fingerprint or
            attempted.get("RunId") != work.name or attempted.get("PermitId") != release.get("PermitId")):
        raise RuntimeError("The recovery files do not match the original Codex submission.")
    uri = LEDGER.resolve().as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True)) as connection:
        admission = connection.execute("""
            SELECT p.permit_id, p.binding_fingerprint
            FROM attempts a JOIN submissions s USING (attempt_id)
            JOIN submission_permits p USING (attempt_id)
            WHERE a.attempt_id = ? AND a.kind = 'diagnostic' AND a.closed_at IS NULL
              AND p.consumed_at IS NOT NULL
        """, (work.name,)).fetchone()
    if admission != (release.get("PermitId"), fingerprint):
        raise RuntimeError("There is no open, previously admitted Codex run to recover.")


def finish_run(work: Path, request: dict, report_path: Path, report: dict) -> int:
    if (report.get("ProductSubmissions") != 1 or
            not all(report.get(key) is True for key in ("Accepted", "TerminalObserved", "ArchiveComplete", "CleanRestore"))):
        return 1
    score = check_results(work / "results", request, report["Outputs"])
    atomic_write_json(work / "result-check.json", score)
    if score["verdict"] == "collection_incomplete":
        return 1
    receipts = work / "receipts"
    report_hash = sha256_bytes(report_path.read_bytes())
    for event in ("accepted", "terminated", "archived", "cleaned"):
        atomic_write_json(receipts / f"{event}.json", {
            "attempt_id": report["RunId"], "event": event, "host_report": str(report_path),
            "host_report_sha256": report_hash,
        })
    close_completed_attempt(LEDGER, report["RunId"], receipts, kind="diagnostic")
    atomic_write_json(work / "ledger-result.json", {"RunId": report["RunId"], "Closed": True})
    print(f"Task result: {score['verdict']}", flush=True)
    return 0 if score["verdict"] == "pass" and report.get("TerminalStatus") == "completed" else 2


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("probe", "prepare", "run", "recover", "status"))
    parser.add_argument("--task", type=Path, help="task.json (defaults to the shared copy-line task)")
    parser.add_argument("--request-id", help="unique run ID, codex- or wb- followed by 24 lowercase hex digits")
    parser.add_argument("--checkpoint", choices=CHECKPOINTS, help="baseline for run or prepare")
    parser.add_argument("--timeout", type=int, default=300, help="maximum seconds to observe a submitted turn")
    args = parser.parse_args()
    run_id = args.request_id or f"codex-{uuid4().hex[:24]}"
    if not re.fullmatch(r"(?:codex|wb)-[a-f0-9]{24}", run_id):
        parser.error("invalid Codex request ID")
    if not 10 <= args.timeout <= 600:
        parser.error("--timeout must be between 10 and 600 seconds")
    if args.action in ("recover", "status") and not args.request_id:
        parser.error(f"{args.action} requires --request-id")
    if args.checkpoint and args.action not in ("run", "prepare"):
        parser.error("--checkpoint applies only to run or prepare")
    if args.action == "status":
        for kind in ("diagnostics", "preflights"):
            work = CONTROL / kind / run_id
            if work.is_dir():
                print(work)
                for name in ("host-report.json", "recovery-report.json", "result-check.json", "ledger-result.json", "runner-error.json"):
                    if (work / name).is_file():
                        print((work / name).read_text(encoding="utf-8-sig"))
                return 0
        parser.error("request ID not found")
    recovering = args.action == "recover"
    work = CONTROL / ("diagnostics" if args.action in ("run", "recover") else "preflights") / run_id
    if recovering and not work.is_dir():
        parser.error("open Codex run directory not found")
    request = None
    manifest = (args.task or COPY_LINE).resolve()
    if args.action in ("run", "prepare"):
        task = load_manifest(manifest)
        validate_task(json.loads(manifest.read_bytes()))
        if any(not (manifest.parent / path).resolve().is_relative_to(manifest.parent) for path in task["inputs"]):
            parser.error("a task input points outside the task package")
    started = datetime.now(timezone.utc)
    if not recovering:
        work.mkdir(exist_ok=False)
    print(work, flush=True)
    if recovering:
        request = json.loads((work / "request.json").read_bytes())
    elif args.action != "probe":
        request, _ = freeze_request(work, run_id, manifest)
    released = recovering
    try:
        with acquire_windows_startup_lock():
            if recovering:
                original = json.loads((work / "host-report.json").read_bytes())
                checkpoint_id = original.get("CheckpointId")
                checkpoint_name = next((name for name, identifier in CHECKPOINTS.items()
                                        if identifier == checkpoint_id), None)
                if not checkpoint_name:
                    raise RuntimeError("The original Codex checkpoint is not registered.")
                verify_recovery_admission(work, request, checkpoint_id)
            else:
                require_no_open_attempt(LEDGER)
                checkpoint_name = args.checkpoint or "@@CFG:codex.checkpoint_1_name@@"
                checkpoint_id = CHECKPOINTS[checkpoint_name]
            report_path = work / ("recovery-report.json" if recovering else "host-report.json")
            if recovering and report_path.is_file():
                recovered = json.loads(report_path.read_bytes())
                if recovered.get("CleanRestore") is True and recovered.get("ArchiveComplete") is True:
                    return finish_run(work, request, report_path, recovered)
            log_path = work / ("recovery-host-output.txt" if recovering else "host-output.txt")
            command = [
                str(windows_powershell()), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                "-File", str(PACKAGE / "codex_host.ps1"), "-WorkDirectory", str(work),
                "-Mode", args.action, "-TurnSeconds", str(args.timeout),
                "-CheckpointName", checkpoint_name, "-CheckpointId", checkpoint_id,
            ]
            release_error = None
            with log_path.open("wb") as log:
                process = subprocess.Popen(host_command(command), stdin=subprocess.DEVNULL,
                                           stdout=log, stderr=subprocess.STDOUT,
                                           creationflags=subprocess.CREATE_NO_WINDOW)
                while process.poll() is None:
                    if args.action == "run" and not released and release_error is None and (work / "dispatch-ready.json").is_file():
                        try:
                            release_once(work, request, checkpoint_id)
                            released = True
                        except Exception as error:
                            release_error = error
                    time.sleep(1)
            if release_error:
                raise release_error
            if not report_path.is_file():
                if elevation_cancelled(log_path):
                    raise RuntimeError("Windows administrator permission was cancelled.")
                raise RuntimeError("Codex host process returned no report.")
            report = json.loads(report_path.read_bytes())
            print(f"{report['Verdict']}: {report.get('Error') or 'completed'}", flush=True)
            if args.action in ("run", "recover") and process.returncode == 0:
                return finish_run(work, request, report_path, report)
            return process.returncode
    except Exception as error:
        atomic_write_json(work / ("recovery-error.json" if recovering else "runner-error.json"), {
            "RunId": run_id, "Activity": "unknown_pending_native_evidence" if released else "interface_preflight",
            "CaseVersion": f"{request['task_id']} {request['task_version']}" if request else "Codex desktop probe v1",
            "ProductVersion": "see host report if available", "Model": "unknown", "Tools": "Python, SQLite, PowerShell",
            "Permissions": "host administrator", "Skills": "unknown", "StartedAt": started.isoformat(),
            "FinishedAt": datetime.now(timezone.utc).isoformat(), "EvidenceLevel": "E2",
            "Verdict": "blocked", "ReleasePublished": released, "Error": str(error),
        })
        print(str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
