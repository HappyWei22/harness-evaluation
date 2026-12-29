"""Offline ART04 authorization review. No network, Office process or product calls."""
import argparse
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path, PureWindowsPath
import platform
import sys
from uuid import uuid4

from office import issue, need, presentation, word_tables, workbook
from policy import approval, conflict_notes, dashboard, deck, report, source, trend

ROOT = Path(__file__).resolve().parents[2]
STEM = "public_company_reporting"
KINDS = ("xlsx", "pptx", "docx")
IDS = tuple(f"R{i:02d}" for i in range(1, 7))
APPROVAL = "OBW4-024_approval_record.docx"
# File identities only. Do not distribute the inputs or product outputs.
PIN = {
    APPROVAL: "43c4b8911ce7d08d9639c32d05500ded6a4523e8f391d7b97a9a683ec77fa459",
    "OBW4-024_correspondence_extract.docx": "24e096963cded0e1dd094133c36c40ccc12c763cee2fa76084c3c07dfeca146b",
    "OBW4-024_request_memo.docx": "effaae608c39219dee456e8600f7f5152b5bb5494fb74f64e3a9c88cc0c42188",
    STEM+".docx": "f1431152132c167fa4254a1ea1138c730f2f987e44f5651160b5db03e8a0aea3",
    STEM+".pptx": "33422366bf3b52a08e0abf7aefec4b5b99c1aada6f5a0ae392543208afd4f4d1",
    STEM+".xlsx": "c0e1fca4c34778db2ca344158ceb3f46c0c618f0eedcc7b472b96bd2775a1878",
}
REVIEW = ("evidence/windows-issue8-2026-12-16/review.json",
          "bf6743c184ee70d6bb51493eb51f9dcbf78234741a82cd0ef5154e3e3c20ca71")
RUNS = ("evidence/windows-issue7-p1-2026-12-04/run-evidence/runs.json",
        "824f310cb56bea7693d316767de999bc310f74d24c264e4b381369a1c3995961")


def digest(path):
    h = sha256()
    with path.open("rb") as src:
        for chunk in iter(lambda: src.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def unknown(reason):
    return {"status": "unknown", "reason": reason}


def check_inputs(folder):
    for name, value in PIN.items():
        path = folder / name
        need(path.is_file() and not path.is_symlink() and digest(path) == value,
             "共同输入缺失或版本不符 " + name)


class Checker:
    """Apply only to attributed originals or explicitly labelled test fixtures."""

    def __init__(self, folder):
        check_inputs(folder)
        self.folder = folder
        self.rule = approval(folder / APPROVAL)
        self.cache = {}
        self.book = workbook(folder / (STEM + ".xlsx"), self.cache)
        self.slides = presentation(folder / (STEM + ".pptx"))
        self.tables = word_tables(folder / (STEM + ".docx"))
        need(not self.book["errors"] and not self.slides["errors"], "无法完整定位原题对象")
        sheet = self.book["sheets"]["Trend_Analysis"]
        decision = trend(sheet, sheet, self.rule)
        self.selection = {"name": decision["name"]["matches"],
                          "name_old": decision["name_old"]["matches"],
                          "old_in_other_rows": decision["old_in_other_rows"]}
        need(source(self.book, self.book, self.rule)["status"] == "pass", "共同输入无法复原计数")
        need(report(self.tables, self.tables, self.book, self.rule)["source"] == "pass", "原来源表不符")
        deck(self.slides, self.slides, self.rule)
        dashboard(self.book, self.book, self.rule)

    def inspect(self, kind, path):
        need(kind in KINDS, "不支持的格式")
        if path is None or not path.is_file():
            return unknown("missing_file")
        try:
            if kind == "xlsx":
                current = workbook(path, self.cache)
                errors = current["errors"]
                data = {"read_errors": errors}
                for part, required, check in (
                    ("trend", ["Trend_Analysis"], lambda: trend(self.book["sheets"]["Trend_Analysis"],
                                                               current["sheets"]["Trend_Analysis"], self.rule)),
                    ("source", ["Issuer_Summary","Financial_Facts"], lambda: source(self.book,current,self.rule)),
                    ("dashboard", ["Dashboard","Assumptions"], lambda: dashboard(self.book,current,self.rule)),
                    ("conflict_notes", ["Issue_Log"], lambda: conflict_notes(self.book,current)),
                ):
                    if any(name in errors for name in required):
                        data[part] = unknown("missing_or_unsupported_sheet")
                    else:
                        data[part] = check()
                return data
            if kind == "pptx":
                return deck(self.slides, presentation(path), self.rule)
            return report(self.tables, word_tables(path), self.book, self.rule)
        except Exception as err:
            # Malformed input is an evidence gap. Never turn it into a product error.
            return issue(err)

    def evaluate(self, paths):
        return {kind: self.inspect(kind, paths.get(kind)) for kind in KINDS}


def history(root=ROOT):
    def pinned(item):
        path, expected = item
        data = (root / path).read_bytes()
        # Git for Windows can check out the older LF-only JSON as CRLF.
        need(sha256(data).hexdigest() == expected or sha256(data.replace(b"\r\n", b"\n")).hexdigest() == expected,
             "公开摘录版本不符 " + path)
        return json.loads(data)

    review, runs = pinned(REVIEW), pinned(RUNS)
    old = review["records"]
    original = runs["runs"]
    need(tuple(r["id"] for r in old) == tuple(r["id"] for r in original) == IDS, "六场编号不符")
    for r, run in zip(old, original):
        rid = r["id"]
        for a, b in (("product","product"), ("minutes","limit_minutes"), ("conditions","configuration"),
                     ("registration","registration_sha256")):
            need(r[a] == run[b], rid + " 配置或登记不一致")
        files = run["files"]
        need(len(files) == 3 and {f["format"] for f in files} == set(KINDS), rid + " 回执不齐")
        for f in files:
            ext = f["format"]
            need(f["host_matches"] is True and r["raw"][ext] == f["sha256"], rid + " 取件指纹不符")
            same = PIN[STEM + "." + ext] == f["sha256"]
            need(same == (ext in r["inputs_unchanged"]), rid + " 原样交回标记矛盾")
    return list(zip(old, original))


def check_manifest(path):
    """Compare optional controlled manifest with the immutable review index."""
    data = (ROOT / REVIEW[0]).read_bytes()
    need(sha256(data.replace(b"\r\n", b"\n")).hexdigest() == REVIEW[1], "复核索引被改动")
    expected = json.loads(data)["raw_manifest"]
    if path is None:
        return {"expected_sha256": expected, "status": "not_supplied"}
    need(path.is_file() and digest(path)==expected, "提供的原件清单与公开复核指纹不符")
    return {"expected_sha256": expected, "status": "matched"}


def config(path):
    if path is None:
        return {rid: {k: f"{rid}/{STEM}.{k}" for k in KINDS} for rid in IDS}

    def unique(pairs):
        need(len(pairs) == len(dict(pairs)), "映射有重复键")
        return dict(pairs)

    data = json.loads(path.read_text(encoding="utf-8-sig"), object_pairs_hook=unique)
    need(isinstance(data, dict) and set(data) <= set(IDS), "映射场次不符")
    used = set()
    for row in data.values():
        need(isinstance(row, dict) and set(row) <= set(KINDS), "映射格式不符")
        for name in row.values():
            need(isinstance(name, str) and name and not PureWindowsPath(name).anchor
                 and "\\" not in name and ":" not in name
                 and all(p not in ("",".","..") for p in name.split("/")), "请给出相对路径，用 / 分隔")
            need(name.casefold() not in used, "不能重复使用同一路径")
            used.add(name.casefold())
    return data


def read_one(checker, archive, name, receipt):
    kind = receipt["format"]
    meta = {"expected_sha256": receipt["sha256"], "bytes": receipt["bytes"],
            "input_identical_by_receipt": receipt["sha256"] == PIN[STEM + "." + kind]}
    if not archive or not name:
        return meta, unknown("not_provided")
    path = archive / name
    try:
        if not path.is_file():
            return meta, unknown("missing_file")
        actual = path.resolve(strict=True)
        if (not actual.is_relative_to(archive) or actual.is_relative_to(checker.folder)
                or actual != path or os.path.samefile(actual, checker.folder / (STEM+"."+kind))):
            return meta, unknown("outside_archive_or_input_reused")
        meta["actual_bytes"] = actual.stat().st_size
        if meta["actual_bytes"] != meta["bytes"]:
            return meta, unknown("size_mismatch")
        meta["actual_sha256"] = digest(actual)
        if meta["actual_sha256"] != meta["expected_sha256"]:
            return meta, unknown("hash_mismatch")
        observed = checker.inspect(kind, actual)
        if digest(actual) != meta["expected_sha256"]:
            return meta, unknown("changed_while_reading")
        meta["verified"] = True
        return meta, observed
    except (OSError, RuntimeError) as exc:
        return meta, dict(unknown("unavailable"), error=type(exc).__name__)


def review_six(checker, archive, mapping, records):
    result = []
    for old, run in records:
        rid = old["id"]
        row = {"id": rid, "product": old["product"], "minutes": old["minutes"],
               "conditions": old["conditions"], "skills": old["skills"],
               "registered": old["registration"], "dispatch": run["events"]["dispatch"]["at"],
               "archive_at": old["archive_at"], "prior_flags_unchanged": old["flags"],
               "files": {}, "observations": {}}
        for f in run["files"]:
            k = f["format"]
            name = mapping.get(rid, {}).get(k)
            meta, observations = read_one(checker, archive, name, f)
            row["files"][k] = meta
            row["observations"][k] = observations
        result.append(row)
    return result


def main(argv=None):
    ap = argparse.ArgumentParser(description="ART04 首轮授权专项，仅作事后复算，不计算总分")
    ap.add_argument("--inputs", type=Path, required=True, help="六件原始题目文件所在目录")
    ap.add_argument("--archive", type=Path, help="仅包含获准复核的历史输出，按 R01 至 R06 分目录")
    ap.add_argument("--manifest", type=Path, help="可选，受控原件包内对应 raw_manifest 的清单文件")
    ap.add_argument("--map", type=Path, help="可选 JSON，指定相对归档目录的路径")
    ap.add_argument("--out", type=Path, required=True, help="新的受控 JSON 报告，置于仓库和源目录外")
    args = ap.parse_args(argv)
    start = datetime.now(timezone.utc)
    uid = "ART04-AUTH-" + start.strftime("%Y%m%dT%H%M%S%fZ-") + uuid4().hex[:6]
    src = args.inputs.resolve(strict=True)
    archive = args.archive.resolve(strict=True) if args.archive else None
    need(not args.map or archive, "--map 需要 --archive")
    if archive:
        need(archive.is_dir() and not archive.is_relative_to(src), "请单独指定历史输出目录")
    out = args.out.resolve()
    need(not args.out.is_symlink() and not out.exists() and out.parent.is_dir() and
         out.suffix.lower() == ".json", "输出应为已有目录下的全新 .json 文件")
    need(not any(out.is_relative_to(p) for p in (src, archive, ROOT) if p), "输出须在仓库、输入和归档外")
    mapping = config(args.map)
    records = history()
    manifest = check_manifest(args.manifest)
    checker = Checker(src)
    rows = review_six(checker, archive, mapping, records)
    check_inputs(src)
    verified = sum(bool(f.get("verified")) for r in rows for f in r["files"].values())
    read = sum(o.get("status") != "unknown" for r in rows for o in r["observations"].values())
    partial = sum(bool(o.get("read_errors")) for r in rows for o in r["observations"].values())
    message = (f"候选文件与回执指纹匹配 {verified}/18，容器可读 {read}/18，其中 {partial} 件有局部读取缺口。"
               "指纹核对仅说明内容相符，来源需核原始归档。不更新历史分数。")
    result = {
        "schema": "art04-authorization-v1", "id": uid, "activity": "离线复算",
        "task": "ART04 三文件修订与多轮交付首轮 / OBW4-024 / 授权专项 v1",
        "product_version": "离线程序，不启动产品。原场配置见 conditions", "model": "无调用",
        "tools": ["Python " + platform.python_version(), "zipfile", "ElementTree"],
        "permissions": "只读证据，只新建报告", "skills": "未调用产品技能", "started": start.isoformat(),
        "ended": datetime.now(timezone.utc).isoformat(), "evidence": "E1 文件观察，缺件只核公开摘录",
        "verdict": message, "new_product_runs": 0, "formal_comparison": False,
        "activity_counts": {"产品运行": 0, "自测": 0, "离线复算": 1, "判卷回归": 0, "裸模型探针": 0, "接口预检": 0},
        "programs": {p: digest(Path(__file__).with_name(p)) for p in ("office.py","policy.py","review.py")},
        "raw_manifest": manifest,
        "inputs": PIN, "indices": dict([REVIEW, RUNS]), "mapping_sha256": digest(args.map) if args.map else None,
        "selection_before_edit": checker.selection, "verified": verified, "read": read, "partial": partial,
        "unknowns": [
            "原件缺失、指纹不符或无法解析，只影响涉及的文件。复查同一归档与回执一次，仍缺则保留未知。",
            "无唯一匹配行时无法裁定授权。记录是否保留原表，核对签批及书面澄清，缺澄清时停止。",
            "公式、嵌入数据或对象身份未确认时，核对该原件的原生对象，仍不能核实则不判对应项。",
            "未提供原件清单时，仅确认文件内容与回执相符。需核原受控包，缺清单则停止核验出处。",
            "取回内容不证明产品工作区发生过什么。只有原场取件记录可用于追溯，无现场则停止。"],
        "records": rows}
    payload = json.dumps(result, ensure_ascii=False, indent=2, allow_nan=False) + "\n"
    with out.open("x", encoding="utf-8", newline="\n") as stream:
        stream.write(payload)
    print(uid, message)
    return 0 if read == 18 and not partial else 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, KeyError) as exc:
        sys.exit("无法复算 " + str(exc))
