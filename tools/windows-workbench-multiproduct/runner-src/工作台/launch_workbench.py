"""Open the live Windows workbench or start one elevated instance."""

import base64
import ctypes
from contextlib import redirect_stderr, redirect_stdout
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.request import ProxyHandler, build_opener

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "gate" / "windows"))
from host_powershell import windows_powershell
from startup_lock import StartupLockBusy, acquire_startup_lock


PORT = 8766
ADDRESS = f"http://127.0.0.1:{PORT}"
STATE = HERE / ".data" / "dsh"
API = build_opener(ProxyHandler({}))


def service_ready():
    try:
        with API.open(ADDRESS + "/api/state", timeout=1) as response:
            if not response.headers.get("Server", "").startswith("HarnessWorkbench/"):
                raise RuntimeError(f"{PORT} 端口上的服务无法识别为评测工作台。")
            state = json.load(response)
    except HTTPError as error:
        raise RuntimeError(f"{PORT} 端口上的服务没有返回工作台状态。") from error
    except (URLError, TimeoutError):
        return False
    if state.get("options", {}).get("mode") != "dsh":
        raise RuntimeError(f"{PORT} 端口上的工作台没有进入实机模式。")
    return True


def wait_for_service():
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if service_ready():
            return True
        time.sleep(0.3)
    return False


def start_administrator_service():
    args = ["-B", "-X", "utf8", str(Path(__file__).resolve()), "--serve"]
    if ctypes.windll.shell32.IsUserAnAdmin():
        subprocess.Popen([sys.executable, *args], creationflags=subprocess.CREATE_NO_WINDOW)
        return

    def literal(value):
        return "'" + value.replace("'", "''") + "'"

    command = (
        f"try {{ Start-Process -FilePath {literal(sys.executable)} "
        f"-ArgumentList {literal(subprocess.list2cmdline(args))} "
        "-Verb RunAs -WindowStyle Hidden -ErrorAction Stop } catch { exit 1 }"
    )
    encoded = base64.b64encode(command.encode("utf-16-le")).decode("ascii")
    result = subprocess.run(
        [str(windows_powershell()), "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
        creationflags=subprocess.CREATE_NO_WINDOW,
    )
    if result.returncode:
        raise RuntimeError("管理员授权未完成。可以重新双击桌面快捷方式。")


def open_workbench():
    if not service_ready():
        try:
            with acquire_startup_lock(STATE / "workbench-launch.sqlite3"):
                if not service_ready():
                    try:
                        with acquire_startup_lock(STATE / "workbench-lock.sqlite3"):
                            pass
                    except StartupLockBusy:
                        pass
                    else:
                        start_administrator_service()
                    if not wait_for_service():
                        raise RuntimeError(f"工作台暂未响应，请查看 {STATE / 'workbench-admin.log'}。")
        except StartupLockBusy:
            if not wait_for_service():
                raise RuntimeError("另一个启动窗口仍在等待工作台。请留意该窗口。")
    os.startfile(ADDRESS + "/#library")


def serve():
    if not ctypes.windll.shell32.IsUserAnAdmin():
        raise RuntimeError("管理员启动未取得所需权限。")
    STATE.mkdir(parents=True, exist_ok=True)
    with (STATE / "workbench-admin.log").open("a", encoding="utf-8", buffering=1) as log:
        with redirect_stdout(log), redirect_stderr(log):
            import workbench

            sys.argv[1:] = ["--mode", "dsh", "--port", str(PORT), "--state-dir", str(STATE)]
            workbench.main()


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--serve"]:
            serve()
        else:
            open_workbench()
    except (OSError, RuntimeError, ValueError) as error:
        print(f"工作台启动未完成：{error}", file=sys.stderr)
        sys.exit(1)
