"""Run one declared task on the dedicated WorkBuddy VM."""

import argparse
import base64
import ctypes
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import subprocess
import sys
import time
from unicodedata import category
from uuid import uuid4

from attempt_completion import close_completed_attempt
from attempt_ledger import register_attempt, require_no_open_attempt
from host_powershell import windows_powershell
from startup_lock import WINDOWS_LOCK_DATABASE, acquire_windows_startup_lock
from submission_permit import begin_submission, issue_submission_permit
from task_request import OFFICE_PARTS, atomic_write_json, freeze_request, load_manifest, sha256_bytes, sha256_file, verify_outputs


PACKAGE = Path(__file__).resolve().parent
CONTROL = WINDOWS_LOCK_DATABASE.parent
LEDGER = CONTROL / "attempts.sqlite3"
BASELINE = CONTROL / "preflights" / "@@CFG:workbuddy.baseline_directory@@"
TARGET_ID = "@@CFG:workbuddy.vm_id@@"
CHECKPOINT_ID = "@@CFG:workbuddy.checkpoint_1_id@@"
WORKBENCH_BASELINE = "@@CFG:workbuddy.checkpoint_1_name@@"
WORKBENCH_MODELS = {
    "deepseek-v4.1-flash": "DeepSeek-V4.1-Flash",
    "hy4": "Hy4",
    "hy4-flash": "Hy4 flash",
}
COPY_LINE = PACKAGE.parents[1] / "tasks" / "copy-line-v1" / "task.json"
TURN_SECONDS = 30 * 60
ELEVATION_CANCELLED = "WORKBUDDY_ELEVATION_CANCELLED"


def read_json(path: Path):
    return json.loads(path.read_bytes())


def model_key(label: str) -> str:
    name = label.removeprefix("Select model:")
    return "".join(c for c in name if not c.isspace() and category(c) != "Pd").casefold()


def validate_task(task: dict, product: str = "WorkBuddy") -> None:
    if (task.get("version") == "dsh-art04-footer-v2"
            or task.get("task_id") == "issue3-minimal"
            or "<评分文件路径>" in task["prompt"]
            or "{{WORKSPACE}}" in task["prompt"]):
        raise ValueError(f"该题依赖专用工作区或评分探针，{product} 通用入口暂不能执行。")
    names = []
    for field in ("inputs", "outputs"):
        for name in task.get(field) or []:
            parts = name.replace("\\", "/").split("/")
            if parts[0].casefold() == "task.json" or any(
                part in ("", ".", "..") or part.endswith((" ", "."))
                or re.search(r'[\x00-\x1f<>:"|?*]', part) or Path(part).is_reserved()
                for part in parts
            ):
                raise ValueError(f"题包路径须是安全的 Windows 工作区相对路径：{name!r}")
            names.append("/".join(parts).casefold())
    seen = set(names)
    if len(seen) != len(names) or any(
        name.rsplit("/", level)[0] in seen
        for name in names for level in range(1, name.count("/") + 1)
    ):
        raise ValueError("题包输入、输出路径存在重名或文件与目录冲突。")


def host_command(command):
    if ctypes.windll.shell32.IsUserAnAdmin():
        return command

    def literal(text):
        return "'" + text.replace("'", "''") + "'"

    script = (
        f"try {{ $run = Start-Process -FilePath {literal(command[0])} "
        f"-ArgumentList {literal(subprocess.list2cmdline(command[1:]))} "
        "-Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop } "
        "catch { $cause = $_.Exception; "
        "while ($cause -and $cause -isnot [System.ComponentModel.Win32Exception]) { $cause = $cause.InnerException }; "
        f"if ($cause -and $cause.NativeErrorCode -eq 1223) {{ [Console]::Error.WriteLine('{ELEVATION_CANCELLED}') }}; "
        "[Console]::Error.WriteLine('Start-Process: ' + $_.Exception.Message); exit 1 }; exit $run.ExitCode"
    )
    encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    return [command[0], "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded]


def elevation_cancelled(log: Path) -> bool:
    if not log.is_file():
        return False
    with log.open("rb") as stream:
        raw = stream.read(128 * 1024)
    if ELEVATION_CANCELLED.encode("ascii") in raw:
        return True
    return any("Start-Process" in text and any(message in text for message in (
        "操作已被用户取消", "The operation was canceled by the user", "The operation was cancelled by the user",
    )) for text in (raw.decode(encoding, errors="replace") for encoding in ("utf-8", "utf-16le", "cp936")))


def check_results(results: Path, request: dict, receipts: list[dict]) -> dict:
    outputs = request["outputs"]
    expected = request["expect"]
    scored = [path for path in outputs if path in expected or Path(path).suffix.lower() in OFFICE_PARTS]
    report = verify_outputs(results, {**request, "outputs": scored})
    entries = {item["path"]: item for item in report["files"]}
    saved = {item["Path"]: item for item in receipts}
    if len(receipts) != len(outputs) or set(saved) != set(outputs):
        raise RuntimeError("The output receipts do not cover exactly the declared files")
    for path in outputs:
        receipt = saved.get(path, {})
        if receipt.get("Missing") is True:
            if (results / path).exists():
                raise RuntimeError(f"The host received a file for an output reported missing: {path}")
            entries[path] = {"path": path, "status": "missing", "exists": False}
            if path not in report["missing"]:
                report["missing"].append(path)
            continue
        host_file = results / path
        if not receipt.get("HostMatches") or not host_file.is_file():
            raise RuntimeError(f"The collected output is missing its matching file receipt: {path}")
        host_hash = entries.get(path, {}).get("sha256") or sha256_file(host_file)
        if host_hash != receipt.get("Sha256"):
            raise RuntimeError(f"The collected output changed after its file receipt: {path}")
        if path not in entries:
            entries[path] = {"path": path, "status": "present", "exists": True,
                             "size": receipt["Size"], "sha256": receipt["Sha256"]}
    report["files"] = [entries[path] for path in outputs]
    if report["missing"] and report["verdict"] != "collection_incomplete":
        report["verdict"] = "task_missing_output"
    return report


def release_once(work: Path, request: dict, requested_model: str | None):
    ready = read_json(work / "dispatch-ready.json")
    attempt = request["request_id"]
    expected_workspace = rf"C:\Users\@@CFG:workbuddy.user@@\Documents\WB-UI-{attempt[-8:]}"
    if (
        ready["RunId"] != attempt
        or ready["VmId"] != TARGET_ID
        or ready["CheckpointId"] != CHECKPOINT_ID
        or ready["Workspace"] != expected_workspace
        or ready["PromptSha256"].lower() != request["prompt_sha256"]
        or ready["InputFiles"] != [{"Path": f["path"], "Sha256": f["sha256"]} for f in request["inputs"]]
        or ready["AbsentOutputs"] != request["outputs"]
        or not ready["GuestIsolationVerified"]
        or ready.get("WorkBuddyInboundFirewallVerified") is not True
        or not ready["SendEnabled"]
        or (
            requested_model and (
                len(ready["Model"]) != 1 or model_key(ready["Model"][0]) != model_key(requested_model)
            )
        )
    ):
        raise RuntimeError("The live WorkBuddy scene does not match the frozen task")
    fingerprint = sha256_bytes((work / "dispatch-ready.json").read_bytes())
    register_attempt(LEDGER, attempt, "diagnostic")
    permit = issue_submission_permit(
        LEDGER, attempt, fingerprint, datetime.now(timezone.utc) + timedelta(seconds=45), kind="diagnostic",
    )
    begin_submission(LEDGER, attempt, permit, fingerprint)
    atomic_write_json(work / "dispatch-release.json", {
        "RunId": attempt, "PermitId": permit, "PromptSha256": request["prompt_sha256"],
        "Workspace": expected_workspace, "At": datetime.now(timezone.utc).isoformat(),
    })


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--request-id")
    parser.add_argument("--task", type=Path)
    parser.add_argument("--model", choices=WORKBENCH_MODELS)
    args = parser.parse_args()
    if (args.request_id is None) != (args.task is None):
        parser.error("--request-id and --task must be supplied together")
    if args.request_id is not None and not re.fullmatch(r"wb-[a-f0-9]{24}", args.request_id):
        parser.error("invalid workbench request ID")
    started = datetime.now(timezone.utc)
    run_id = args.request_id or f"DIAG-WORKBUDDY-COPY-LINE-{started:%Y%m%dT%H%M%S}-{uuid4().hex[:8]}"
    work = CONTROL / "diagnostics" / run_id
    work.mkdir()
    manifest = args.task or COPY_LINE
    command = [
        str(windows_powershell()), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
        "-File", str(PACKAGE / "run_workbuddy_copy_line.ps1"),
        "-WorkDirectory", str(work), "-ProvisionDirectory", str(BASELINE),
        "-TargetId", TARGET_ID, "-CheckpointId", CHECKPOINT_ID, "-TurnSeconds", str(TURN_SECONDS),
    ]
    released = False
    case_version = "unknown"
    startup_error = None
    try:
        manifest = manifest.resolve()
        task = load_manifest(manifest)
        case_version = f"{task['task_id']} {task['version']}"
        validate_task(read_json(manifest))
        for name in task["inputs"]:
            source = manifest.parent / name
            if not source.resolve().is_relative_to(manifest.parent):
                raise ValueError(f"题包输入超出题目目录：{name}")
        request, _ = freeze_request(work, run_id, manifest)
        if (request["task_id"] != task["task_id"] or request["task_version"] != task["version"]
                or any(request[field] != task[field] for field in ("prompt", "outputs", "expect"))
                or [f["path"] for f in request["inputs"]] != task["inputs"]):
            raise RuntimeError("The WorkBuddy task changed during preparation")
        with acquire_windows_startup_lock():
            require_no_open_attempt(LEDGER)
            requested_model = (WORKBENCH_MODELS[args.model] if args.model else
                               read_json(BASELINE / "workbuddy-runtime.json").get("RequestedModel"))
            if requested_model:
                atomic_write_json(work / "model-request.json", {
                    "RequestedModel": requested_model, "Source": "workbench" if args.model else "baseline",
                })
                command += ["-RequestedModel", requested_model]
            with (work / "host-output.txt").open("wb") as log:
                process = subprocess.Popen(host_command(command), stdin=subprocess.DEVNULL,
                                           stdout=log, stderr=subprocess.STDOUT,
                                           creationflags=subprocess.CREATE_NO_WINDOW)
                release_error = None
                while process.poll() is None:
                    if not released and not release_error and (work / "dispatch-ready.json").is_file():
                        try:
                            release_once(work, request, requested_model)
                            released = True
                        except Exception as error:
                            release_error = error
                    time.sleep(1)
            if release_error:
                raise release_error
            report_path = work / "host-report.json"
            if not report_path.is_file():
                if elevation_cancelled(work / "host-output.txt"):
                    startup_error = "elevation_cancelled"
                    raise RuntimeError("Windows 管理员授权已取消，题面尚未发送。")
                raise RuntimeError(f"WorkBuddy host process exited without a report (exit code {process.returncode}). "
                                   "See host-output.txt for the startup or elevation error.")
            host = read_json(report_path)
            if host.get("ArchiveComplete"):
                score = check_results(work / "results", request, host["Outputs"])
                atomic_write_json(work / "result-check.json", score)
            if (process.returncode == 0 and host.get("ProductSubmissions") == 1
                    and all(host.get(key) for key in ("Accepted", "TerminalObserved", "ArchiveComplete", "CleanRestore"))):
                receipts = work / "receipts"
                for event in ("accepted", "terminated", "archived", "cleaned"):
                    atomic_write_json(receipts / f"{event}.json", {
                        "attempt_id": run_id, "event": event,
                        "host_report": str(report_path),
                        "host_report_sha256": sha256_bytes(report_path.read_bytes()),
                    })
                close_completed_attempt(LEDGER, run_id, receipts, kind="diagnostic")
                atomic_write_json(work / "ledger-result.json", {"RunId": run_id, "Closed": True, "Kind": "diagnostic"})
            return process.returncode
    except Exception as error:
        atomic_write_json(work / "runner-error.json", {
            "RunId": run_id, "Activity": "interface_preflight" if not released else "product_run",
            "CaseVersion": case_version,
            "ProductVersion": "see host report if available",
            "Model": "unknown", "Tools": "Python, SQLite, PowerShell", "Permissions": "host administrator",
            "Skills": "unknown", "StartedAt": started.isoformat(),
            "FinishedAt": datetime.now(timezone.utc).isoformat(), "EvidenceLevel": "E2",
            "Verdict": "blocked", "Error": str(error), "ReleasePublished": released,
            "StartupError": startup_error,
        })
        return 1


if __name__ == "__main__":
    sys.exit(main())
