"""Bind the example or local configuration and delegate to the Windows runner."""

import argparse
from hashlib import sha256
import json
from pathlib import Path, PureWindowsPath
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import UUID


ROOT = Path(__file__).resolve().parent
GATE = Path("gate/windows")
ENTRIES = {
    "dsh": GATE / "run_dsh_task.py",
    "workbuddy": GATE / "run_workbuddy_copy_line.py",
    "codex": GATE / "run_codex_task.py",
    "doubao": GATE / "run_doubao_task.py",
    "yuanbao": GATE / "run_yuanbao_task.py",
    "workbench": Path("工作台/workbench.py"),
}
SLOT = re.compile(rb"@@CFG:([a-z0-9_.]+)@@")


def fields(raw, prefix=""):
    for key, value in raw.items():
        name = prefix + key
        if isinstance(value, dict):
            yield from fields(value, name + ".")
        else:
            yield name, value


def windows_path(value):
    path = PureWindowsPath(value)
    return (re.fullmatch(r"[A-Za-z]:\\[\w. -]+(?:\\[\w. -]+)*", value)
            and path.is_absolute() and ".." not in path.parts
            and all(part == part.strip() and not part.endswith(".") for part in path.parts[1:]))


def config_values(config):
    example = dict(fields(json.loads((ROOT / "配置.example.json").read_bytes())))
    flat = dict(fields(config))
    if flat.keys() != example.keys():
        raise ValueError("配置键应与配置示例一致。")
    if not isinstance(flat.pop("example"), bool):
        raise ValueError("example 应为布尔值。")
    values = {}
    ids = set()
    for key, value in flat.items():
        if not isinstance(value, str):
            raise ValueError(f"{key} 应为字符串。")
        if key.endswith("_id"):
            id_ = UUID(value)
            valid = value == str(id_) and id_.int != 0 and id_ not in ids
            ids.add(id_)
        elif key in ("control_root", "workbuddy.executable") or key.endswith("_path"):
            valid = windows_path(value)
        elif key == "dsh.share_drive":
            valid = re.fullmatch("[A-Z]:", value)
        elif key == "workbuddy.default_model":
            valid = value in ("deepseek-v4.1-flash", "hy4", "hy4-flash")
        else:
            valid = re.fullmatch("[A-Za-z0-9_][A-Za-z0-9_-]{0,79}", value)
        if not valid:
            raise ValueError(f"{key} 的格式有误或标识重复。")
        values[key] = value
    if len({v.casefold() for k, v in values.items() if k.endswith(".vm_name")}) != 5:
        raise ValueError("五款产品应绑定不同的测试虚拟机。")
    for product in ENTRIES:
        names = [value.casefold() for key, value in values.items()
                 if key.startswith(product + ".checkpoint_") and key.endswith("_name")]
        if len(names) != len(set(names)):
            raise ValueError(f"{product} 的检查点名称重复。")
    values["dsh.share_name"] = values["dsh.share_drive"][0] + "$"
    for product in ("codex", "doubao", "yuanbao"):
        values[product + ".disk_path"] += "\\"
    return values


def load_sources(values):
    groups = json.loads((ROOT / "运行器指纹.json").read_bytes())
    sources = {}
    for group in groups.values():
        for relative, fingerprint in group.items():
            path = Path(relative)
            if path.is_absolute() or ".." in path.parts:
                raise ValueError("源码清单含有无效路径。")
            data = (ROOT / "runner-src" / path).read_bytes()
            if sha256(data).hexdigest() != fingerprint["public_template_sha256"]:
                raise ValueError(f"源码指纹不匹配 {relative}")
            sources[path] = SLOT.sub(lambda match: values[match[1].decode()].encode("utf-8"), data)
    return sources


def write_sources(root, sources):
    for path, data in sources.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)


def runtime_tree(destination, sources):
    if destination.exists():
        if any(not (destination / path).is_file() or (destination / path).read_bytes() != data
               for path, data in sources.items()):
            raise ValueError("现有运行目录与本次配置或源码不一致，请使用对应配置或另建目录。")
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=destination.parent) as staging:
        tree = Path(staging) / "runner"
        write_sources(tree, sources)
        tree.rename(destination)


def check_entries(tree, state):
    for entry in ENTRIES.values():
        subprocess.run([sys.executable, "-B", "-X", "utf8", str(tree / entry), "--help"],
                       check=True, stdout=subprocess.DEVNULL)
    # Read the real workbench registry in a separate process, without starting a server.
    script = """
import json
import sys
sys.path.insert(0, sys.argv[1])
from store import PRODUCTS
from run_dsh_task import control_root, DSH_CHECKPOINTS
from run_workbuddy_copy_line import TARGET_ID, CHECKPOINT_ID, BASELINE
from run_codex_task import VM_ID as codex_id, CHECKPOINTS
from run_doubao_task import VM_ID as doubao_id, CHECKPOINT_ID as doubao_checkpoint
from run_yuanbao_task import VM_ID as yuanbao_id, YUANBAO_CHECKPOINTS
from run_dsh_task import VM_ID as dsh_id
print(json.dumps({"control_root": str(control_root()), "products": PRODUCTS,
  "dsh_id": dsh_id, "dsh_checkpoints": DSH_CHECKPOINTS, "doubao_checkpoint": doubao_checkpoint,
  "workbuddy_id": TARGET_ID, "workbuddy_checkpoint_id": CHECKPOINT_ID,
  "workbuddy_baseline_dir": BASELINE.name, "codex_id": codex_id, "codex_checkpoints": CHECKPOINTS,
  "doubao_id": doubao_id, "yuanbao_id": yuanbao_id, "yuanbao_checkpoints": YUANBAO_CHECKPOINTS},
  ensure_ascii=False))
"""
    output = subprocess.check_output(
        [sys.executable, "-B", "-X", "utf8", "-c", script, str(tree / "工作台")], encoding="utf-8")
    actual = json.loads(output)
    expected = {key + "_id": state[key + ".vm_id"] for key in ENTRIES if key != "workbench"}
    expected.update(control_root=state["control_root"], workbuddy_checkpoint_id=state["workbuddy.checkpoint_1_id"],
                    workbuddy_baseline_dir=state["workbuddy.baseline_directory"],
                    doubao_checkpoint=state["doubao.checkpoint_1_id"],
                    dsh_checkpoints={f"v{i+1}": [state[f"dsh.checkpoint_{i}_name"], state[f"dsh.checkpoint_{i}_id"]]
                                     for i in (1, 2)})
    for product, count in (("codex", 3), ("yuanbao", 2)):
        expected[product + "_checkpoints"] = {
            state[f"{product}.checkpoint_{i}_name"]: state[f"{product}.checkpoint_{i}_id"]
            for i in range(1, count + 1)
        }
    if any(actual[key] != value for key, value in expected.items()) or len(actual["products"]) != 5:
        raise ValueError("真实入口读回的配置与示例不一致。")
    print(output, end="")


def init_host(values, tree):
    sys.path.insert(0, str(tree / GATE))
    from attempt_completion import initialize_completion_table
    from attempt_ledger import initialize_attempt_ledger
    from run_workbuddy_copy_line import WORKBENCH_MODELS
    from startup_lock import acquire_windows_startup_lock
    from submission_permit import initialize_submission_tables

    control = Path(values["control_root"])
    (control / "diagnostics").mkdir(parents=True, exist_ok=True)
    ledger = control / "attempts.sqlite3"
    with acquire_windows_startup_lock():
        if not ledger.exists():
            initialize_attempt_ledger(ledger)
        initialize_submission_tables(ledger)
        initialize_completion_table(ledger)
    directory = control / "preflights" / values["workbuddy.baseline_directory"]
    directory.mkdir(parents=True, exist_ok=True)
    runtime = {
        "Product": "WorkBuddy",
        "VmId": values["workbuddy.vm_id"],
        "CheckpointId": values["workbuddy.checkpoint_1_id"],
        "Executable": values["workbuddy.executable"],
        "AccessibilityArgument": "--force-renderer-accessibility=complete --enable-features=UiaProvider",
        "RequestedModel": WORKBENCH_MODELS[values["workbuddy.default_model"]],
    }
    target = directory / "workbuddy-runtime.json"
    try:
        with target.open("x", encoding="utf-8") as handle:
            json.dump(runtime, handle, indent=2)
    except FileExistsError:
        if any(json.loads(target.read_bytes()).get(key) != value for key, value in runtime.items()):
            raise ValueError("已存在不同的 WorkBuddy 运行配置，请核对后换用匹配的基线目录。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--runtime-dir", type=Path)
    parser.add_argument("entry", choices=("check", "init", *ENTRIES))
    parser.add_argument("args", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        config = json.loads(args.config.read_bytes())
        values = config_values(config)
        sources = load_sources(values)
        if args.entry == "check":
            with TemporaryDirectory() as directory:
                tree = Path(directory)
                write_sources(tree, sources)
                check_entries(tree, values)
            return 0
        if config["example"]:
            raise ValueError("示例配置仅用于 check。填入实际虚拟机配置后设置 example 为 false。")
        if sys.platform != "win32" or not args.runtime_dir:
            raise ValueError("实机入口需要 Windows 和 --runtime-dir。")
        destination = args.runtime_dir.resolve()
        runtime_tree(destination, sources)
        if args.entry == "init":
            init_host(values, destination)
            return 0
        return subprocess.call([sys.executable, "-B", "-X", "utf8", str(destination / ENTRIES[args.entry]), *args.args])
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"启动失败 {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
