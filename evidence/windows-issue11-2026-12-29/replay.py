"""Windows only. Use the public template and synthetic events in temporary directories."""
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
from datetime import datetime, timezone

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
RUNNER = "tools/windows-workbench-multiproduct"
OLD = ROOT / "evidence/windows-issue8-2026-12-16/order_test.py"


def replay():
    start = datetime.now(timezone.utc)
    log = dict(id=start.strftime("W10-PUBLIC-%Y%m%dT%H%M%S%fZ"), activity="自测",
               task_version="Issue11 replay v1", product_version="公开元宝单题模板，无产品",
               model="未调用", skills="未调用", permissions="本地临时目录，无真实队列",
               started=start.isoformat(), tools=[platform.platform(), platform.python_version(),
               "Windows PowerShell", "SQLite"], evidence="E1 命令结果，E2 模拟事件",
               product_runs=0, steps=[], first_block=None)
    try:
        if sys.platform != "win32":
            raise RuntimeError("Windows required")
        shell = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
        py = [sys.executable, "-B", "-X", "utf8"]
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / "temp-profile").mkdir()
            # Only copy tracked template files from the published manifest.
            manifest = json.loads((ROOT / "MANIFEST.json").read_bytes())
            for entry in manifest["files"]:
                rel = entry["path"]
                if not rel.startswith(RUNNER + "/") and rel not in [
                    (HERE / name).relative_to(ROOT).as_posix() for name in ("extra_order.py", "download.ps1")
                ]:
                    continue
                data = (ROOT / rel).read_bytes()
                if hashlib.sha256(data).hexdigest() != entry["sha256"]:
                    raise ValueError("File fingerprint mismatch: " + rel)
                target = base / (rel if rel.startswith(RUNNER + "/") else Path(rel).name)
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
            for name, cmd in [
                ("order", py + [str(OLD), str(base)]),
                ("download", [str(shell), "-NoProfile", "-NonInteractive", "-File",
                              "download.ps1", "-TempRoot", str(base / "temp-profile")]),
                ("queue", py + ["extra_order.py"]),
            ]:
                step = {"name": name}
                try:
                    result = subprocess.run(cmd, cwd=base, capture_output=True, timeout=150)
                    step["exit"] = result.returncode
                    if result.stdout:
                        step["observations"] = json.loads(result.stdout)
                    if result.stderr:
                        step["stderr"] = result.stderr.decode("utf-8", "replace")
                except Exception as err:
                    step["error"] = str(err)
                if (step.get("exit") != 0 or "observations" not in step) and not log["first_block"]:
                    log["first_block"] = name
                log["steps"].append(step)
    except Exception as err:
        log.update(first_block=log["first_block"] or "setup", error=str(err))
    log["verdict"] = "存在差异或阻塞，逐项核查" if log["first_block"] else "符合预期"
    log["ended"] = datetime.now(timezone.utc).isoformat()
    print(json.dumps(log, ensure_ascii=False, indent=2))
    return 2 if log["first_block"] else 0


if __name__ == "__main__":
    sys.exit(replay())
