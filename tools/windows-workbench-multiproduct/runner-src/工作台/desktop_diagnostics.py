"""Connect the shared workbench queue to the desktop diagnostic runners."""

import re
import subprocess
import sys

from attempt_completion import COMPLETION_EVENTS
from run_dsh_task import ledger_path
from run_doubao_task import WORKBENCH_BASELINE as DOUBAO_BASELINE, recovery_request as doubao_recovery_request
from run_workbuddy_copy_line import elevation_cancelled
from run_yuanbao_task import recovery_request as yuanbao_recovery_request
from runner import basis, block, host_busy, read_ledger
from store import GATE, TASK_VALIDATORS, read


def work_directory(control, request_id):
    return control / "diagnostics" / request_id


SUBMITTED_RECOVERY = {
    "豆包工作": lambda control, job: (job["baseline"] == DOUBAO_BASELINE
                                    and doubao_recovery_request(control, job["id"]) is not None),
    "元宝": lambda control, job: yuanbao_recovery_request(control, job["id"], job["baseline"]) is not None,
}


def can_recover_submitted(control, job):
    adapter = SUBMITTED_RECOVERY.get(job["product"])
    return job["state"] == "blocked" and adapter is not None and adapter(control, job)


def ui_desktop_path(work, report):
    if report.get("RecoveryAction") == "Retry":
        return work / "recovery-desktop-result.json"
    name = report.get("ResumeEvidence")
    if isinstance(name, str) and re.fullmatch(re.escape(work.name) + r"-resume-[a-f0-9]{12}\.json", name):
        return work / name
    return work / "desktop-result.json"


def startup_recovery_reason(control, job):
    if job["state"] != "blocked" or job["product"] not in TASK_VALIDATORS or not ledger_path(control).is_file():
        return None
    work = work_directory(control, job["id"])
    error = read(work / "runner-error.json") or {}
    request = read(work / "request.json") or {}
    if request.get("request_id") != job["id"] or read_ledger(control, job["id"]):
        return None
    if (
        error.get("RunId") == job["id"] and error.get("ReleasePublished") is False
        and set(path.name for path in work.iterdir()) <= {
            "request.json", "model-request.json", "delivery-plan.json", "runner-error.json", "host-output.txt"}
        and elevation_cancelled(work / "host-output.txt")
    ):
        return "Windows 管理员授权已取消，题面尚未发送。"
    if job["product"] != "Codex" and job["product"] not in SUBMITTED_RECOVERY:
        return None
    report = read(work / "host-report.json") or {}
    if (report.get("RunId") == job["id"] and report.get("CheckpointName") == job["baseline"]
            and report.get("Activity") == "interface_preflight" and report.get("Verdict") == "blocked"
            and report.get("FinishedAt") and report.get("ProductSubmissions") == 0
            and report.get("Accepted") is False and report.get("TerminalObserved") is False
            and report.get("ArchiveComplete") is False
            and (report.get("CleanRestore") is True
                 or (job["product"] in SUBMITTED_RECOVERY and report.get("Stage") == "verify_vm"))
            and error.get("ReleasePublished") is not True
            and not any((work / name).exists() for name in
                        ("dispatch-release.json", "dispatch-attempted.json", "codex-native-events.json"))):
        if job["product"] in SUBMITTED_RECOVERY:
            error_message = report.get("Error") or f"{job['product']}准备失败。"
            return f"{error_message.rstrip('。')}。题面尚未发送，可重试或跳过。"
        stage = (report.get("Probe") or {}).get("Stage")
        if stage in ("workspace", "workspace_trust"):
            return "Codex 工作区准备未完成。题面尚未发送，虚拟机已恢复到检查点。"
        return "Codex 在发题前暂停，虚拟机已恢复到检查点。"
    return None


class DesktopDiagnostics:
    def __init__(self, queue, control):
        self.queue = queue
        self.control = control
        self.process = None

    def tick(self, job, fresh):
        request_id = job["id"]
        product = job["product"]
        work = work_directory(self.control, request_id)
        log = self.queue.root / "controller" / request_id / "run.log"
        if fresh:
            self.queue.verify(job)
            if work.exists():
                raise ValueError(f"{product} 已有同一请求的运行目录，请核对原记录。")
            log.parent.mkdir(parents=True, exist_ok=True)
            command = [sys.executable, "-B", "-X", "utf8"]
            if product == "Codex":
                command += [str(GATE / "run_codex_task.py"), "run", "--checkpoint", job["baseline"]]
            elif product == "豆包工作":
                command += [str(GATE / "run_doubao_task.py"), "--checkpoint", job["baseline"]]
            elif product == "元宝":
                command += [str(GATE / "run_yuanbao_task.py"), "--checkpoint", job["baseline"]]
            else:
                command += [str(GATE / "run_workbuddy_copy_line.py")]
                if job.get("model"):
                    command += ["--model", job["model"]]
            command += ["--request-id", request_id, "--task", job["package"]]
            with log.open("ab", buffering=0) as output:
                self.process = subprocess.Popen(
                    command, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                    creationflags=subprocess.CREATE_NO_WINDOW)
            self.queue.event(request_id, "launch", 0, f"启动 {product} 单题控制器",
                             "等待宿主机准备虚拟机。Windows 可能要求确认提权。", source=basis(log))
            return

        report_path = work / "host-report.json"
        report = read(report_path) or {}
        if product == "Codex" or product in SUBMITTED_RECOVERY:
            recovery_path = work / "recovery-report.json"
            recovered = read(recovery_path) or {}
            if (recovered.get("RunId") == request_id and (recovered.get("CleanRestore")
                    or (product == "元宝" and recovered.get("FinishedAt") and recovered.get("ProductSubmissions") == 1))):
                report_path, report = recovery_path, recovered
        verification = read(work / "result-check.json") or {}
        error = read(work / "runner-error.json") or {}
        ledger = read_ledger(self.control, request_id)
        native = (read(work / "codex-native-events.json") or {}) if product == "Codex" else {}
        if product == "Codex":
            self.observe_codex(request_id, work, report_path, report, native)
        elif product in SUBMITTED_RECOVERY:
            self.observe_desktop_ui(request_id, work, report_path, report, product)
        else:
            self.observe_workbuddy(request_id, work, report)
        detail = self.result(job, report_path, report, verification, error, ledger, native)
        process_running = self.process is not None and self.process.poll() is None
        if (product in SUBMITTED_RECOVERY and report.get("Verdict") == "skipped" and report.get("CleanRestore")
                and ledger.get("kind") == "diagnostic" and ledger.get("closed_at")
                and set(ledger.get("completion_receipts", {})) >= {"skipped", "cleaned"}):
            self.queue.event(request_id, "skipped", 4, "已跳过此场",
                             "本场已发题。虚拟机已恢复，场次结果未作裁定。", source=basis(report_path),
                             at=ledger["closed_at"])
            self.queue.update(request_id, "cancelled", {
                **detail, "product_submissions": 1, "score": "已跳过，未作裁定",
            })
            self.process = None
            return
        closed = (ledger.get("kind") == "diagnostic" and ledger.get("closed_at")
                  and set(ledger.get("completion_receipts", {})) >= set(COMPLETION_EVENTS))
        if closed and not process_running:
            self.queue.event(request_id, "closed", 5, "账本已关账",
                             "已保存接收、终态、归档和恢复回执。", at=ledger["closed_at"],
                             source=basis(data=ledger, label="宿主运行账本查询结果"))
            self.queue.update(request_id, "closed", detail)
            self.process = None
            return
        if process_running or (self.process is None and job["state"] == "running" and host_busy(self.control)):
            self.queue.update(request_id, job["state"], detail, job["reason"])
            return
        if job["state"] != "blocked":
            step = max((event["stage"] for event in self.queue.events(request_id)), default=0)
            if product != "WorkBuddy" and detail["product_submissions"] == 0 and report.get("CleanRestore"):
                step = 0
            reason = error.get("Error") or report.get("Error") or (
                f"{product} 运行未取得完整关账回执，已保留原请求。")
            source = work / "runner-error.json" if error else report_path if report else log
            block(self.queue, job, step, reason.strip(), basis(source), detail)
        elif product in SUBMITTED_RECOVERY and report and detail != job["result"]:
            self.queue.update(request_id, "blocked", detail, job["reason"])
        self.process = None

    def observe_codex(self, request_id, work, path, report, native):
        desktop = report.get("Desktop") or {}
        finished = report.get("FinishedAt")
        for key, at, action, message in (
            ("host_started", report.get("StartedAt"), "宿主机已开始", "已读取 Codex 运行配置。"),
            ("initial_restore", desktop.get("BootUtc"), "已从检查点启动", "已核对自动登录后的 Windows 桌面。"),
        ):
            if at:
                self.queue.event(request_id, key, 0, action, message, at=at, source=basis(path))
        self.observe_dispatch(request_id, work, codex=True)
        for key, at, step, action, message in (
            ("accepted", native.get("AcceptedAt"), 1, "Codex 确认收到题面", "已核对本场原生轮次的用户消息。"),
            ("terminated", native.get("TerminalAt"), 2, "Codex 已结束本轮", f"原生结束状态为 {native.get('TerminalStatus')}。"),
            ("archive", finished if report.get("ArchiveComplete") else None, 3,
             "本轮证据已归档", "宿主机已登记交付物核验和原生轮次记录。"),
            ("restore", finished if report.get("CleanRestore") else None, 0 if report.get("ProductSubmissions") == 0 else 4,
             "已恢复登记的检查点", "恢复后确认虚拟机处于关机状态。"),
        ):
            if at:
                source = work / "codex-native-events.json" if step in (1, 2) else path
                self.queue.event(request_id, key, step, action, message, at=at, source=basis(source))

    def observe_workbuddy(self, request_id, work, report):
        path = work / "host-report.json"
        observations = (report.get("Desktop") or {}).get("TaskObservations") or []
        timestamps = {
            "StartedAt": report.get("StartedAt"),
            "RestoredDesktop": (report.get("RestoredDesktop") or {}).get("BootUtc"),
            "Accepted": next((entry["At"] for entry in observations if entry.get("PromptMessages") == 1), None),
            "TerminalObserved": observations[-1]["At"] if observations else None,
        }
        for key, field, step, action, message in (
            ("host_started", "StartedAt", 0, "宿主机已开始", "已读取 WorkBuddy 运行配置。"),
            ("initial_restore", "RestoredDesktop", 0, "起始虚拟机已恢复", "已核对交互桌面。"),
            ("inbound_firewall", "WorkBuddyInboundFirewall", 0, "已核对 WorkBuddy 入站规则",
             "虚拟机主动出站仍按原策略，WorkBuddy 的 TCP、UDP 入站有专用阻止规则。"),
            ("accepted", "Accepted", 1, "界面确认收到题面", "在本场工作区看到唯一一条匹配的用户消息。"),
            ("terminated", "TerminalObserved", 2, "界面确认任务结束",
             (report.get("Desktop") or {}).get("TerminalCriterion") or "已保存该场结束判据。"),
            ("collected", "OutputCollected", 3, "已回收交付物", "宿主机与虚拟机的文件指纹一致。"),
            ("archive", "ArchiveComplete", 3, "本轮证据已归档", "已保存界面证据及产品日志关联结果。"),
            ("restore", "CleanRestore", 4, "已恢复登记的检查点", "恢复后确认虚拟机处于关机状态。"),
        ):
            if report.get(field):
                self.queue.event(request_id, key, step, action, message, source=basis(path),
                                 at=timestamps.get(field) or report.get("FinishedAt"))
            if key == "initial_restore":
                self.observe_dispatch(request_id, work)
        timeout = (report.get("Desktop") or {}).get("ObservationLimitAt")
        if timeout:
            self.queue.event(request_id, "timeout", 2, "达到本轮观察时限",
                             "界面结束证据不完整，保留原场次。", at=timeout, source=basis(path), kind="timeout")

    def observe_desktop_ui(self, request_id, work, path, report, product):
        completed = report.get("FinishedAt")
        desktop_path = ui_desktop_path(work, report)
        desktop = read(desktop_path) or {}
        accepted_path = work / "first-accepted.json"
        accepted = read(accepted_path) or {}
        if report.get("StartedAt"):
            self.queue.event(request_id, "host_started", 0, "宿主机已开始",
                             f"已读取{product}运行配置。", at=report["StartedAt"], source=basis(path))
        boot = (report.get("Desktop") or {}).get("BootUtc")
        if boot:
            self.queue.event(request_id, "initial_restore", 0, "已从检查点启动",
                             "已核对 Windows 自动登录桌面。", at=boot, source=basis(path))
        self.observe_dispatch(request_id, work)
        if accepted.get("RunId") == request_id and accepted.get("ExactConversationPrompt") == 1:
            self.queue.event(request_id, "accepted", 1, "界面确认收到题面",
                             "新任务中出现了唯一一条匹配的用户消息。", at=accepted["At"], source=basis(accepted_path))
            if product == "元宝":
                self.queue.event(request_id, "processing", 2, "等待元宝结束本轮",
                                 "在同一对话中核对回复与文件卡片。", at=accepted["At"], source=basis(accepted_path))
        elif desktop.get("RunId") == request_id and desktop.get("Accepted"):
            observed = next((entry for entry in desktop.get("Observations", [])
                             if entry.get("ExactConversationPrompt") == 1), {})
            self.queue.event(request_id, "accepted", 1, "原场题面接收已核对",
                             "在原工作区找到了匹配的用户消息。", at=observed.get("At"), source=basis(desktop_path))
        if desktop.get("RunId") == request_id and desktop.get("TerminalObserved"):
            self.queue.event(request_id, "terminated", 2, "界面确认任务结束",
                             desktop["TerminalCriterion"], at=desktop["FinishedAt"], source=basis(desktop_path))
        if report.get("ArchiveComplete"):
            self.queue.event(request_id, "archive", 3, "交付核验记录已归档",
                             "题包声明的输出文件均已保存到宿主机。" if product == "元宝" else
                             "已登记声明的输出文件及核验情况。", at=completed, source=basis(path))
        if report.get("CleanRestore"):
            self.queue.event(request_id, "restore", 4 if report.get("ProductSubmissions") else 0,
                             "已恢复登记的检查点", "恢复后确认虚拟机处于关机状态。",
                             at=completed, source=basis(path))
        if report.get("ObservationLimitAt"):
            self.queue.event(request_id, "timeout", 2, "达到本轮观察时限",
                             "界面结束证据不完整，保留原场次。",
                             at=report["ObservationLimitAt"], source=basis(desktop_path), kind="timeout")

    def observe_dispatch(self, request_id, work, codex=False):
        send_file = "dispatch-attempted.json" if codex else "dispatch-invoked.json"
        for key, filename, step, action, message in (
            ("ready", "dispatch-ready.json", 0, "题面和工作区已核对", "已读回题面并核对输入文件。"),
            ("permit", "dispatch-release.json", 1, "宿主机已放行发送", "本场取得一次性发送许可。"),
            ("invoke", send_file, 1, "开始发送尝试" if codex else "发送控件已调用",
             "以 Codex 原生轮次确认接收。" if codex else "以产品界面后续回执确认接收。"),
        ):
            source = work / filename
            data = read(source)
            if data and data.get("RunId") == request_id:
                self.queue.event(request_id, key, step, action, message, at=data.get("InvokedAt") or data.get("At"),
                                 source=basis(source))

    def result(self, job, report_path, report, verification, error, ledger, native):
        files = verification.get("files", [])
        ui_product = job["product"] in SUBMITTED_RECOVERY
        yuanbao = job["product"] == "元宝"
        if ui_product and not verification:
            files = [{"path": row["Path"], "exists": True, "status": "present",
                      "size": row["Size"], "sha256": row["Sha256"]}
                     for row in report.get("Outputs", [])
                     if row.get("HostMatches") is True and row.get("Path") in job["task"]["outputs"]]
        verdict = verification.get("verdict")
        score = {"pass": "已核对声明的内容" if job["task"]["expect"] else "内容待评",
                 "task_wrong_content": "交付核验未通过",
                 "task_missing_output": "缺少声明的交付文件",
                 "collection_incomplete": "回收待核验"}.get(verdict, "内容待评")
        submissions = None
        if report.get("Accepted") and report.get("ProductSubmissions") == 1:
            submissions = 1
        elif (error.get("ReleasePublished") is False or report.get("FinishedAt")) and not ledger:
            submissions = 0
        codex = job["product"] == "Codex"
        product_evidence = report.get("Probe" if codex else "Desktop") or {}
        model = native.get("Model") if codex else report.get("Model") if ui_product or product_evidence.get("ModelSelection") else None
        product_version = report.get("ProductVersion") if (ui_product or product_evidence.get("ProductVersion") or
                                                          (codex and report.get("Activity") == "product_run")) else None
        permissions = report.get("Permissions" if ui_product else "CodexPermissions" if codex else "WorkBuddyPermissions")
        invocation = (read(report_path.parent / "dispatch-invoked.json") or {}) if yuanbao else {}
        if invocation.get("RunId") != job["id"]:
            invocation = {}
        return {
            "run_id": job["id"], "files": files,
            "collected": sum(bool(row.get("exists")) for row in files) if verification or files else None, "score": score,
            "product_submissions": submissions, "formal_submissions": 0,
            "activity": "接口预检" if (codex or ui_product) and submissions == 0 else None,
            "turn_status": ((report.get("TerminalStatus") if codex else "界面确认本轮结束")
                            if report.get("TerminalObserved") else None),
            "product_version": product_version, "model": model or invocation.get("Model"), "permissions": permissions or None,
            "thinking_mode": report.get("ThinkingMode") or invocation.get("ThinkingMode") if yuanbao else None,
            "settings_verified_at": report.get("SettingsVerifiedAt") or invocation.get("SettingsVerifiedAt") if yuanbao else None,
            "tools": {"宿主工具": report["Tools"], f"{job['product']} 原生工具":
                      native.get("ToolsObserved", "未知")} if "Tools" in report else None,
            "skills": report.get("Skills") if product_evidence or native else None,
            "evidence": {"E2": str(report_path)} if report else {},
            "ledger": ledger, "verification": verdict,
        }
