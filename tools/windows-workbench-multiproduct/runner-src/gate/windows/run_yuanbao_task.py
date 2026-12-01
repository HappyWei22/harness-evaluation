"""Run a frozen task through the Yuanbao Windows desktop with file attachments."""

import argparse
from contextlib import closing
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path, PurePosixPath
import re
import sqlite3
import subprocess
import time
from uuid import uuid4

from attempt_completion import COMPLETION_EVENTS, close_completed_attempt, close_skipped_diagnostic
from attempt_ledger import register_attempt, require_no_open_attempt
from host_powershell import windows_powershell
from run_workbuddy_copy_line import check_results, elevation_cancelled, host_command, validate_task as validate_windows_task
from startup_lock import WINDOWS_LOCK_DATABASE, acquire_windows_startup_lock
from submission_permit import begin_submission, issue_submission_permit
from task_request import atomic_write_json, freeze_request, load_manifest, sha256_bytes


PACKAGE = Path(__file__).resolve().parent
CONTROL = WINDOWS_LOCK_DATABASE.parent
LEDGER = CONTROL / "attempts.sqlite3"
WORKBENCH_BASELINE = "@@CFG:yuanbao.checkpoint_1_name@@"
YUANBAO_CHECKPOINTS = json.loads((PACKAGE / "yuanbao_checkpoints.json").read_bytes())
VM_ID = "@@CFG:yuanbao.vm_id@@"
MODEL = "Hy4"
THINKING_MODE = "专家模式"
COPY_LINE = PACKAGE.parents[1] / "tasks" / "copy-line-v1" / "task.json"
DATA_EXTENSIONS = {".txt", ".md", ".csv", ".tsv", ".json", ".docx", ".xlsx", ".pptx", ".pdf", ".png", ".jpg", ".jpeg"}


def validate_task(task: dict) -> None:
    validate_windows_task(task, "元宝")
    for field in ("inputs", "outputs"):
        paths = [PurePosixPath(name.replace("\\", "/")) for name in task.get(field) or []]
        if any(path.suffix.lower() not in DATA_EXTENSIONS for path in paths):
            raise ValueError("元宝附件和产物须使用可核对的数据文件类型。")
        if len({path.name.casefold() for path in paths}) != len(paths):
            raise ValueError("元宝通过文件名关联附件或下载。同一组文件名不能重复。")
        if field == "inputs" and len({path.stem.casefold() for path in paths}) != len(paths):
            raise ValueError("元宝附件卡片只显示主文件名。输入文件的主文件名不能重复。")


def delivery_plan(request: dict) -> dict:
    inputs = [{"path": item["path"], "name": PurePosixPath(item["path"]).name, "sha256": item["sha256"]}
              for item in request["inputs"]]
    outputs = [{"path": name, "name": PurePosixPath(name).name} for name in request["outputs"]]
    input_map = "；".join(f"附件「{item['name']}」对应「{item['path']}」" for item in inputs)
    output_map = "；".join(f"可下载文件「{item['name']}」对应「{item['path']}」" for item in outputs)
    context = "运行环境说明。"
    if input_map:
        context += input_map + "。"
    context += "按题面处理并提供实际文件供下载，" + output_map + "。题面原文如下。"
    prompt = context + request["prompt"]
    return {"Transport": "attachment_download", "Inputs": inputs, "Outputs": outputs,
            "OriginalPromptSha256": request["prompt_sha256"], "RenderedPrompt": prompt,
            "RenderedPromptSha256": sha256_bytes(prompt.replace("\r\n", "\n").encode("utf-8"))}


def check_ready(work: Path, request: dict, delivery: dict, checkpoint: str) -> tuple[dict, bytes]:
    raw = (work / "dispatch-ready.json").read_bytes()
    ready = json.loads(raw)
    run_id = request["request_id"]
    expected = {
        "RunId": run_id, "VmId": VM_ID, "CheckpointId": YUANBAO_CHECKPOINTS[checkpoint],
        "Workspace": rf"C:\Users\@@CFG:yuanbao.user@@\Documents\YUANBAO-{run_id[3:]}",
        "OriginalPromptSha256": request["prompt_sha256"],
        "RenderedPromptSha256": delivery["RenderedPromptSha256"],
        "Inputs": delivery["Inputs"], "Outputs": delivery["Outputs"],
        "Model": MODEL, "ThinkingMode": THINKING_MODE, "SingleFreshConversation": True, "SendEnabled": True,
    }
    if any(ready.get(key) != value for key, value in expected.items()):
        raise RuntimeError("元宝的附件、题面、工作区或 Hy4＋专家模式未通过提交前核对。")
    return ready, raw


def release_once(work: Path, request: dict, delivery: dict, checkpoint: str) -> None:
    ready, raw = check_ready(work, request, delivery, checkpoint)
    run_id = request["request_id"]
    fingerprint = sha256_bytes(raw)
    expires = datetime.now(timezone.utc) + timedelta(seconds=52)
    register_attempt(LEDGER, run_id, "diagnostic")
    permit = issue_submission_permit(LEDGER, run_id, fingerprint, expires, kind="diagnostic")
    begin_submission(LEDGER, run_id, permit, fingerprint)
    atomic_write_json(work / "dispatch-release.json", {**ready, "PermitId": permit, "BindingSha256": fingerprint,
                                                       "ExpiresAt": expires.isoformat()})


def finish_run(work: Path, request: dict, report_path: Path, report: dict, checkpoint: str) -> dict:
    run_id = request["request_id"]
    if (report.get("RunId") != run_id or report.get("ProductSubmissions") != 1
            or not all(report.get(key) is True for key in ("Accepted", "TerminalObserved", "ArchiveComplete", "CleanRestore"))
            or report.get("CheckpointName") != checkpoint or report.get("RestoredState") != "Off"
            or report.get("CheckpointId") != YUANBAO_CHECKPOINTS[checkpoint]
            or report.get("RestoredCheckpointId") != YUANBAO_CHECKPOINTS[checkpoint]
            or report.get("Model") != MODEL or report.get("ThinkingMode") != THINKING_MODE):
        raise RuntimeError(report.get("Error") or "元宝未取得完整关账回执。")
    score = check_results(work / "results", request, report["Outputs"])
    atomic_write_json(work / "result-check.json", score)
    if score["verdict"] == "collection_incomplete":
        raise RuntimeError("回收文件仍缺少核验依据。")
    report_hash = sha256_bytes(report_path.read_bytes())
    for event in COMPLETION_EVENTS:
        atomic_write_json(work / "receipts" / f"{event}.json", {
            "attempt_id": run_id, "event": event, "host_report": str(report_path), "host_report_sha256": report_hash,
        })
    close_completed_attempt(LEDGER, run_id, work / "receipts", kind="diagnostic")
    atomic_write_json(work / "ledger-result.json", {"RunId": run_id, "Closed": True, "Kind": "diagnostic"})
    return score


def recovery_request(control: Path, run_id: str, checkpoint: str | None = None) -> dict | None:
    if not re.fullmatch(r"(?:yb|wb)-[a-f0-9]{24}", run_id):
        return None
    work = control / "diagnostics" / run_id
    try:
        request = json.loads((work / "request.json").read_bytes())
        delivery = json.loads((work / "delivery-plan.json").read_bytes())
        original = json.loads((work / "host-report.json").read_bytes())
        recorded_checkpoint = original.get("CheckpointName")
        if (recorded_checkpoint not in YUANBAO_CHECKPOINTS or (checkpoint is not None and checkpoint != recorded_checkpoint)
                or request["request_id"] != run_id or delivery != delivery_plan(request)):
            return None
        ready, raw = check_ready(work, request, delivery, recorded_checkpoint)
        release = json.loads((work / "dispatch-release.json").read_bytes())
        invocation = json.loads((work / "dispatch-invoked.json").read_bytes())
        dispatch_fields = ("RunId", "Workspace", "OriginalPromptSha256", "RenderedPromptSha256", "Model", "ThinkingMode")
        fingerprint = sha256_bytes(raw)
        if (original.get("RunId") != run_id or original.get("ProductSubmissions") != 1
                or any(original.get(key) != ready[key] for key in ("VmId", "CheckpointId", "Workspace"))
                or not (original.get("Desktop") or {}).get("BootUtc")
                or any(release.get(key) != value for key, value in ready.items())
                or any(invocation.get(key) != ready[key] for key in dispatch_fields)
                or release.get("BindingSha256") != fingerprint
                or not ready.get("WindowHandle") or not ready.get("ProcessId") or not invocation.get("InvokedAt")
                or invocation.get("InvokedAt") != original.get("InvokedAt")
                or invocation.get("PermitId") != release.get("PermitId")):
            return None
        uri = (control / "attempts.sqlite3").resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=2)) as db:
            admission = db.execute("""
                SELECT p.permit_id, p.binding_fingerprint FROM attempts a
                JOIN submissions s USING (attempt_id)
                JOIN submission_permits p USING (attempt_id)
                WHERE a.attempt_id=? AND a.kind='diagnostic' AND a.closed_at IS NULL AND p.consumed_at IS NOT NULL
            """, (run_id,)).fetchone()
        if admission == (release["PermitId"], fingerprint):
            return request
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RuntimeError, sqlite3.Error):
        pass
    return None


def finish_recovery(work: Path, request: dict, path: Path, report: dict, checkpoint: str) -> None:
    if report.get("Verdict") != "skipped":
        score = finish_run(work, request, path, report, checkpoint)
        print(f"Result: {score['verdict']}", flush=True)
        return
    run_id = request["request_id"]
    if (report.get("RunId") != run_id or report.get("ProductSubmissions") != 1 or report.get("CleanRestore") is not True
            or report.get("CheckpointName") != checkpoint or report.get("RestoredState") != "Off"
            or report.get("CheckpointId") != YUANBAO_CHECKPOINTS[checkpoint]
            or report.get("RestoredCheckpointId") != YUANBAO_CHECKPOINTS[checkpoint]
            or report.get("RecoveryAction") != "skip_original"):
        raise RuntimeError("元宝原场缺少跳过及恢复回执。")
    report_hash = sha256_bytes(path.read_bytes())
    for event in ("skipped", "cleaned"):
        atomic_write_json(work / "receipts" / f"{event}.json", {
            "attempt_id": run_id, "event": event, "host_report": str(path), "host_report_sha256": report_hash,
        })
    close_skipped_diagnostic(LEDGER, run_id, work / "receipts")
    atomic_write_json(work / "ledger-result.json", {"RunId": run_id, "Closed": True, "Kind": "diagnostic", "Skipped": True})


def resume_run(work: Path, timeout: int, checkpoint: str | None, *, skip: bool = False) -> int:
    try:
        with acquire_windows_startup_lock():
            original = work / "host-report.json"
            checkpoint = checkpoint or json.loads(original.read_bytes()).get("CheckpointName")
            request = recovery_request(CONTROL, work.name, checkpoint)
            if not request:
                raise RuntimeError("没有与本场发送回执相符的未关账台账记录。")
            path = work / "recovery-report.json"
            for existing in (path, original):
                if existing.is_file():
                    report = json.loads(existing.read_bytes())
                    if report.get("CleanRestore") is True:
                        if skip and report.get("Verdict") != "skipped":
                            raise RuntimeError("原场已回收并恢复。请重试核对原场以完成关账。")
                        finish_recovery(work, request, existing, report, checkpoint)
                        return 0
            command = [
                str(windows_powershell()), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                "-File", str(PACKAGE / "yuanbao_host.ps1"), "-WorkDirectory", str(work),
                "-TurnSeconds", str(timeout), "-CheckpointName", checkpoint, "-Skip" if skip else "-Resume",
            ]
            with (work / "recovery-host-output.txt").open("ab") as log:
                process = subprocess.run(host_command(command), stdin=subprocess.DEVNULL, stdout=log,
                                         stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NO_WINDOW)
            report = json.loads(path.read_bytes()) if path.is_file() else {}
            if process.returncode or report.get("Error"):
                raise RuntimeError(report.get("Error") or "原场恢复失败，请查看恢复日志。")
            finish_recovery(work, request, path, report, checkpoint)
            return 0
    except Exception as error:
        atomic_write_json(work / "recovery-error.json", {
            "RunId": work.name, "At": datetime.now(timezone.utc).isoformat(), "Error": str(error),
        })
        print(str(error), flush=True)
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--request-id")
    parser.add_argument("--task", type=Path, default=COPY_LINE)
    parser.add_argument("--checkpoint", choices=YUANBAO_CHECKPOINTS)
    parser.add_argument("--timeout", type=int, choices=range(20, 1801), metavar="20-1800", default=240)
    activity = parser.add_mutually_exclusive_group()
    activity.add_argument("--probe", action="store_true",
                        help="stage the frozen task and verify settings and attachments without sending")
    activity.add_argument("--probe-save-failure", action="store_true",
                        help="test Save As paths on a matching completed conversation without sending")
    activity.add_argument("--resume", action="store_true",
                          help="verify and collect the already sent original turn without sending again")
    activity.add_argument("--skip", action="store_true",
                          help="discard the original turn after recording available output and restoring the baseline")
    activity.add_argument("--inject-save-failure", metavar="PASSED_PROBE_ID",
                          help="fail the first Save As for this copy-line run after a matching zero-send probe")
    args = parser.parse_args()
    run_id = args.request_id or f"yb-{uuid4().hex[:24]}"
    if not re.fullmatch(r"(?:yb|wb)-[a-f0-9]{24}", run_id):
        parser.error("invalid Yuanbao request ID")
    work = CONTROL / "diagnostics" / run_id
    if args.resume or args.skip:
        if not args.request_id or not work.is_dir():
            parser.error("resume requires an existing request ID")
        return resume_run(work, args.timeout, args.checkpoint, skip=args.skip)
    checkpoint = args.checkpoint or WORKBENCH_BASELINE
    probe = args.probe or args.probe_save_failure
    work.mkdir(parents=True, exist_ok=False)
    print(work, flush=True)
    released = False
    started = datetime.now(timezone.utc)
    try:
        manifest = args.task.resolve()
        original = json.loads(manifest.read_bytes())
        validate_task(original)
        task = load_manifest(manifest)
        for relative in task["inputs"]:
            if not (manifest.parent / relative).resolve().is_relative_to(manifest.parent):
                raise ValueError(f"题包材料超出题目目录 {relative}")
        request, _ = freeze_request(work, run_id, manifest)
        if (request["task_id"] != task["task_id"] or request["task_version"] != task["version"]
                or any(request[key] != task[key] for key in ("prompt", "outputs", "expect"))
                or [item["path"] for item in request["inputs"]] != task["inputs"]):
            raise RuntimeError("准备期间题包清单发生变化。")
        if args.probe_save_failure:
            if (request["task_id"] != "split-orders" or request["outputs"] !=
                    ["output/pending.txt", "output/shipped.txt"]):
                raise ValueError("另存为预检使用已有的已完成订单拆分样例。")
        if args.inject_save_failure:
            if request["task_id"] != "copy-line" or request["outputs"] != ["output/result.txt"]:
                raise ValueError("首次保存故障只用于单文件复制一行。")
        if args.inject_save_failure:
            previous_id = args.inject_save_failure
            if not re.fullmatch(r"(?:yb|wb)-[a-f0-9]{24}", previous_id):
                raise ValueError("零发题保存预检 ID 无效。")
            previous = json.loads((CONTROL / "diagnostics" / previous_id / "host-report.json").read_bytes())
            if (previous.get("RunId") != previous_id or previous.get("ProductSubmissions") != 0
                    or previous.get("CheckpointName") != checkpoint or previous.get("CleanRestore") is not True
                    or previous.get("SaveProbePassed") is not True
                    or not previous.get("SaveProbeResultSha256")):
                raise ValueError("同检查点的零发题保存预检尚未通过。")
        delivery = delivery_plan(request)
        atomic_write_json(work / "delivery-plan.json", delivery)
        command = [str(windows_powershell()), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                   "-File", str(PACKAGE / "yuanbao_host.ps1"), "-WorkDirectory", str(work),
                   "-TurnSeconds", str(args.timeout), "-CheckpointName", checkpoint]
        if probe:
            command.append("-Probe")
        if args.probe_save_failure:
            command.extend(("-SaveFailureProbe", "-SaveFailureRunId", run_id))
        if args.inject_save_failure:
            command.extend(("-SaveFailureRunId", run_id))
        with acquire_windows_startup_lock():
            require_no_open_attempt(LEDGER)
            log_path = work / "host-output.txt"
            release_error = None
            with log_path.open("wb") as log:
                child = subprocess.Popen(host_command(command), stdin=subprocess.DEVNULL, stdout=log,
                                         stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NO_WINDOW)
                while child.poll() is None:
                    if not (probe or released or release_error) and (work / "dispatch-ready.json").is_file():
                        try:
                            release_once(work, request, delivery, checkpoint)
                            released = True
                            print("一次性发题许可已保存。", flush=True)
                        except Exception as error:
                            release_error = error
                    time.sleep(0.65)
            if release_error:
                raise release_error
            path = work / "host-report.json"
            if not path.is_file():
                if elevation_cancelled(log_path):
                    raise RuntimeError("Windows 管理员授权已取消，题面尚未发送。")
                raise RuntimeError("元宝宿主机控制进程没有生成回执，请查看 host-output.txt。")
            report = json.loads(path.read_bytes())
            if report.get("Error") or child.returncode:
                raise RuntimeError(report.get("Error") or "元宝宿主机控制进程返回错误。")
            if probe:
                if args.probe_save_failure:
                    if report.get("SaveProbePassed") is not True:
                        raise RuntimeError("实际另存为失败预检未通过。")
                else:
                    check_ready(work, request, delivery, checkpoint)
                if (report.get("RunId") != run_id or report.get("ProductSubmissions") != 0
                        or report.get("CleanRestore") is not True or report.get("Verdict") != "pass"
                        or report.get("CheckpointName") != checkpoint or report.get("RestoredState") != "Off"
                        or report.get("RestoredCheckpointId") != YUANBAO_CHECKPOINTS[checkpoint]):
                    raise RuntimeError("元宝零提交预检回执未通过。")
                print("元宝零提交预检通过。", flush=True)
            else:
                score = finish_run(work, request, path, report, checkpoint)
                print(f"Result: {score['verdict']}", flush=True)
            return 0
    except Exception as error:
        atomic_write_json(work / "runner-error.json", {
            "RunId": run_id, "Activity": "product_run" if released else "interface_preflight",
            "StartedAt": started.isoformat(), "FinishedAt": datetime.now(timezone.utc).isoformat(),
            "Verdict": "blocked", "Error": str(error), "ReleasePublished": released,
        })
        print(str(error), flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
