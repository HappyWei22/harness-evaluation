"""Small, read-only OOXML readers for the ART04 first-turn authorization check.
Never start Office, follow external links, unarchive to disk or evaluate formulas.
"""
from collections import Counter
from contextlib import contextmanager
from hashlib import sha256
from math import isfinite
from pathlib import PurePosixPath
import posixpath
import re
from xml.etree import ElementTree as ET
from zipfile import ZipFile

X = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
W = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
P = "{http://schemas.openxmlformats.org/presentationml/2006/main}"
A = "{http://schemas.openxmlformats.org/drawingml/2006/main}"
C = "{http://schemas.openxmlformats.org/drawingml/2006/chart}"
RID = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"


def need(ok, message):
    if not ok:
        raise ValueError(message)


def one(items, label):
    need(len(items) == 1, f"{label} 需要唯一定位，实际 {len(items)}")
    return items[0]


@contextmanager
def package(path):
    with ZipFile(path) as z:
        names = z.namelist()
        need(0 < len(names) <= 5000 and len(names) == len(set(names)), "容器为空、重复条目或过多部件")
        need(sum(i.file_size for i in z.infolist()) <= 500_000_000, "文件超出本题读取范围")
        for n in names:
            need("\\" not in n and not n.startswith("/") and ".." not in PurePosixPath(n).parts,
                 "Office 部件名不合法")
        yield z


def xml(z, part):
    need(z.getinfo(part).file_size < 32_000_000, "XML 部件过大")
    data = z.read(part)
    need(b"<!DOCTYPE" not in data and b"<!ENTITY" not in data, "不读取含文档类型声明的部件")
    return ET.fromstring(data)


def linked(z, part, ids, kind):
    """Resolve the relationships actually used by a workbook, slide list or chart."""
    parent, base = posixpath.split(part)
    rels = xml(z, posixpath.join(parent, "_rels", base + ".rels"))
    targets = []
    for key in ids:
        r = one([v for v in rels if v.get("Id") == key], "部件关系")
        need(r.get("Type", "").endswith("/" + kind) and r.get("TargetMode", "Internal") == "Internal",
             "外部引用或关系类型不符")
        name = posixpath.normpath(posixpath.join(parent, r.attrib["Target"])).lstrip("/")
        need(name in z.namelist() and not name.startswith("../"), "关系未指向归档内文件")
        targets.append(name)
    need(len(set(targets)) == len(targets), "重复引用同一部件")
    return targets


def word_tables(path):
    with package(path) as z:
        doc = xml(z, "word/document.xml")
    tables = []
    for table in doc.iter(W+"tbl"):
        rows = []
        for row in table.findall(W+"tr"):
            cells = []
            for cell in row.findall(W+"tc"):
                # Avoid silently joining inserted and deleted alternatives.
                need(not any(cell.find(".//"+W+k) is not None for k in ("del","moveFrom")),
                     "表内含待复核的修订")
                cells.append("\n".join("".join(t.text or "" for t in p.iter(W+"t"))
                                        for p in cell.findall(W+"p")).strip())
            rows.append(cells)
        tables.append(rows)
    return tables


def _number(v):
    n = float(v)
    need(isfinite(n), "无效数值")
    return int(n) if n.is_integer() else n


def cell_value(c, strings):
    t = c.get("t", "n")
    f = c.find(X+"f")
    if f is not None:
        # Formula caches can be stale, so compare formula expressions separately.
        return {"formula": f.text or "", "attrs": dict(f.attrib)}
    v = c.findtext(X+"v")
    if t == "inlineStr":
        return "".join(s.text or "" for s in c.iter(X+"t"))
    if v is None:
        return None
    if t == "s":
        index = int(v)
        need(0 <= index < len(strings), "共享字符串索引越界")
        return strings[index]
    if t == "n":
        return _number(v)
    if t == "str":
        return v
    return {"type": t, "value": v}


def rows(z, part, strings):
    result = {}
    for row in xml(z, part).findall(f"{X}sheetData/{X}row"):
        index = int(row.attrib["r"])
        need(index > 0 and index not in result, "重复或无效行号")
        result[index] = {}
        for c in row.findall(X+"c"):
            m = re.fullmatch(r"([A-Z]{1,3})([1-9]\d*)", c.attrib["r"])
            need(m and int(m[2]) == index and m[1] not in result[index], "重复或无效单元格")
            result[index][m[1]] = cell_value(c, strings)
    return {i: {k: v for k, v in r.items() if v is not None}
            for i,r in result.items() if any(v is not None for v in r.values())}


def fact_counts(z, part, strings):
    """Count the registrant column only, streaming the large detail worksheet."""
    counts = Counter()
    sequence = sha256()
    row_number = 0
    with z.open(part) as stream:
        for event, elem in ET.iterparse(stream, events=("end",)):
            if elem.tag != X+"row":
                continue
            row_number += 1
            need(int(elem.attrib["r"]) == row_number, "明细行号不连续")
            ref = "C" + str(row_number)
            col = one([c for c in elem if c.get("r") == ref], "明细公司列 " + ref)
            value = cell_value(col, strings)
            need(isinstance(value, str) and value.strip(), "公司列空白、公式或非文本")
            if row_number == 1:
                need(value == "Registrant", "公司列标题不符")
            else:
                counts[value] += 1
                sequence.update(value.encode("utf-8") + b"\0")
            elem.clear()
    need(counts, "无明细")
    return counts, sequence.hexdigest()


def issue(err):
    out = {"status": "unknown", "reason": "unreadable_or_unsupported", "error": type(err).__name__}
    if type(err) is ValueError:
        out["detail"] = str(err)[:180]
    return out


def workbook(path, cache):
    with package(path) as z:
        part = "xl/workbook.xml"
        sheets = xml(z, part).findall(f"{X}sheets/{X}sheet")
        names = [s.attrib["name"] for s in sheets]
        need(len(set(names)) == len(names), "重复工作表名")
        paths = dict(zip(names, linked(z, part, [s.attrib[RID] for s in sheets], "worksheet")))
        ss = "xl/sharedStrings.xml"
        strings = []
        if ss in z.namelist():
            strings = ["".join(t.text or "" for t in s.iter(X+"t")) for s in xml(z, ss)]
        result = {"sheets": {}, "errors": {}}
        for name in ("Trend_Analysis", "Issuer_Summary", "Dashboard", "Assumptions",
                     "Issue_Log", "Instructions"):
            try:
                result["sheets"][name] = rows(z, paths[name], strings)
            except Exception as err:
                result["errors"][name] = issue(err)
        try:
            fact = paths["Financial_Facts"]
            h = sha256()
            with z.open(fact) as stream:
                while chunk := stream.read(1024 * 1024):
                    h.update(chunk)
            # A shared-string index is only meaningful with the matching dictionary.
            token = (h.hexdigest(), sha256(z.read(ss) if ss in z.namelist() else b"").hexdigest())
            if token not in cache:
                cache[token] = fact_counts(z, fact, strings)
            result["facts"], result["registrant_order"] = cache[token]
            result["signature"] = token
        except Exception as err:
            result["errors"]["Financial_Facts"] = issue(err)
        return result


def _points(ser, name):
    part = one(ser.findall(C+name), "图表系列数据")
    cells = {}
    for v in part.iter(C+"pt"):
        i = int(v.attrib["idx"])
        need(i not in cells, "重复图表点")
        val = one(v.findall(C+"v"), "图表值").text
        cells[i] = _number(val) if name == "val" else val
    count = int(one(list(part.iter(C+"ptCount")), "点数").attrib["val"])
    need(0 < count < 1000 and sorted(cells) == list(range(count)), "图表点不完整")
    return [cells[i] for i in range(count)]


def chart_data(z, slide):
    chart_id = one(list(xml(z, slide).iter(C+"chart")), "第 25 页原生图表").attrib[RID]
    chart = xml(z, linked(z, slide, [chart_id], "chart")[0])
    series = {}
    for ser in chart.iter(C+"ser"):
        title = one(ser.findall(f"{C}tx//{C}v"), "图表系列名").text
        need(title and title not in series, "图表系列名重复或缺失")
        cats, values = _points(ser, "cat"), _points(ser, "val")
        need(len(cats) == len(values), "图表类别和值错位")
        series[title] = list(zip(cats, values))
    need("Actual" in series, "图表缺少实际值系列")
    return series, chart.find(".//" + C + "externalData") is not None


def presentation(path):
    with package(path) as z:
        main = "ppt/presentation.xml"
        ids = xml(z, main).findall(f"{P}sldIdLst/{P}sldId")
        slides = linked(z, main, [e.attrib[RID] for e in ids], "slide")
        need(len(slides) == 112, "页数变化，请确认第 25、45 页的原生对象")
        result = {"errors": {}}
        try:
            result["series"], result["has_linked_data"] = chart_data(z, slides[24])
        except Exception as err:
            result["errors"]["chart"] = issue(err)
        try:
            table = one(list(xml(z, slides[44]).iter(A+"tbl")), "第 45 页原生表")
            result["table"] = [
                ["\n".join("".join(n.text or "" for n in p.iter(A+"t"))
                           for p in c.findall(f"{A}txBody/{A}p")).strip()
                 for c in row.findall(A+"tc")] for row in table.findall(A+"tr")]
        except Exception as err:
            result["errors"]["table"] = issue(err)
        return result
