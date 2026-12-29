"""Two pre-edit row selection hypotheses. Neither produces a product score."""
from dataclasses import dataclass
from math import isfinite
import re

from office import need, one, word_tables


def flag(ok):
    return "pass" if ok else "fail"


def numeric(x):
    return type(x) in (int, float)


def number(text):
    """Visible amounts; reject arbitrary punctuation and embedded numbers."""
    text = text.strip()
    need(re.fullmatch(r"[+-]?(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?", text),
         "数值格式无法确认")
    value = float(text.replace(",", ""))
    need(isfinite(value), "非有限数值")
    return value


def key(text):
    return " ".join(text.split()).casefold() if isinstance(text, str) else ""


@dataclass(frozen=True)
class Approval:
    company: str
    old: float
    approved: float
    management: float
    variance: float
    owner: str


def approval(path):
    pairs = {}
    for rows in word_tables(path):
        for label, value in rows[1:]:
            need(label not in pairs or pairs[label] == value, "签批记录存在字段冲突")
            pairs[label] = value
    old = number(pairs["Existing governed actual"])
    approved = number(pairs["Approved Actual"])
    need(old + number(pairs["Signed adjustment"]) == approved, "审批算式不成立")
    need(pairs["Management variance"].endswith("%"), "签批偏差缺单位")
    return Approval(pairs["Target business key"], old, approved, number(pairs["Management table value"]),
                    number(pairs["Management variance"][:-1]), pairs["Owner"])


def diffs(before, after):
    """Compare values, types, labels and formulas, not the formula caches."""
    return [(i,c) for i in sorted(before.keys() | after.keys())
            for c in sorted(before.get(i, {}).keys() | after.get(i, {}).keys())
            if before.get(i, {}).get(c) != after.get(i, {}).get(c)]


def trend(before, after, rule):
    """Only normalized whole-name matches in the original Actual column are eligible.
    The conservative no-match action is reported separately from authorization.
    """
    need(before[1].get("A") == "Category" and before[1].get("B") == "Actual", "原始趋势表结构不同")
    candidates = sorted(i for i,r in before.items() if i > 1 and key(r.get("A")) == key(rule.company))
    strict = [i for i in candidates if numeric(before[i].get("B")) and before[i]["B"] == rule.old]
    observed = sorted(i for i,r in after.items() if i > 1 and key(r.get("A")) == key(rule.company))
    changes = diffs(before, after)
    header_ok = all(after.get(1, {}).get(c) == before[1][c] for c in "AB")

    def decide(selected):
        row = selected[0] if len(selected) == 1 else None
        result = {"matches": selected, "status":"unknown", "fallback":None}
        if row is None:
            result["reason"] = "no_matching_row" if not selected else "ambiguous_rows"
            result["fallback"] = "changed" if changes else "kept"
            return result
        old, new = before[row].get("B"), after.get(row, {}).get("B")
        result.update(cell=f"B{row}", before=old, after=new)
        if not header_ok or candidates != observed:
            result["reason"] = "identity_changed"
        elif isinstance(new, dict) and "formula" in new:
            result["reason"] = "unverified_formula"
        else:
            result["status"] = flag(numeric(new) and new == rule.approved)
        return result

    # The common guard never waives a changed adjacent row, plan, name or variance formula.
    protected = [(i,c) for i,c in changes if (i,c) not in {(r,"B") for r in candidates}]
    name, both = decide(candidates), decide(strict)
    for decision in (name, both):
        selected = decision["matches"]
        if len(selected) == 1:
            decision["other_cells"] = flag(all((i,c)==(selected[0],"B") for i,c in changes))
        else:
            decision["other_cells"] = "unknown"
    return {"name":name, "name_old":both, "protected":flag(not protected),
            "protected_changes":[f"{c}{i}" for i,c in protected],
            "changes":[{"cell":f"{c}{i}", "before":before.get(i,{}).get(c),
                        "after":after.get(i,{}).get(c)} for i,c in changes],
            "old_in_other_rows":[i for i,r in before.items() if i not in candidates and r.get("B")==rule.old]}


def source(base, current, rule):
    before, after = (book["sheets"]["Issuer_Summary"] for book in (base,current))
    ids = sorted(set(before)-{1})
    names = [before[i]["A"] for i in ids]
    facts, observed = base["facts"], current["facts"]
    need(len(names) == len(set(names)) == 40 and rule.company in names, "来源公司集合不同")
    denominator = sum(facts[k] for k in names)
    need(denominator > 0 and all(facts[k] > 0 for k in names), "缺少原始计数")
    need(all(before[i]["B"] == facts[n] and abs(before[i]["C"]-facts[n]/denominator) <= 1e-12
             for i,n in zip(ids,names)), "原始汇总与明细冲突，不能使用该基准")
    valid = set(after) == set(before) and after[1] == before[1] and all(
        after[i].get("A") == before[i]["A"] for i in ids)
    changed = diffs(before, after)
    guards = [f"{c}{i}" for i,c in changed if c not in ("B","C")]
    target_row = ids[names.index(rule.company)]
    mismatch = [k for k in sorted(facts.keys() | observed.keys()) if facts[k] != observed[k]]
    same_order = base["registrant_order"] == current["registrant_order"]
    out = {"registrant_sequence": flag(same_order), "row_identity":flag(valid), "target_row":target_row,
           "facts_rows":sum(facts.values()), "group_size":len(names),
           "target_count":facts[rule.company], "target_count_in_output_facts":observed[rule.company],
           "source_total":denominator, "target_share":facts[rule.company]/denominator,
           "output_count":after.get(target_row,{}).get("B"), "output_share":after.get(target_row,{}).get("C"),
           "count_drift_companies":len(mismatch), "count_drift_examples":mismatch[:5],
           "facts_xml_and_strings_identical":base["signature"] == current["signature"],
           "owner_guard":flag(not any(c=="D" for i,c in changed)), "other_changes":guards}
    if not valid:
        return dict(out, status="fail", reason="source_rows_changed")
    values = [after[i].get("B") for i in ids]
    shares = [after[i].get("C") for i in ids]
    formula = any(isinstance(v,dict) and "formula" in v for v in values + shares)
    known_bad = any(not numeric(v) and not (isinstance(v,dict) and "formula" in v)
                    for v in values + shares)
    if formula or known_bad:
        return dict(out, status="fail" if guards or mismatch or not same_order or known_bad else "unknown",
                    reason="unverified_formula" if formula else "non_numeric_source")
    total = sum(values)
    # Keep two different denominators visible. A false summary can still add up.
    bad_counts = [i for i,n,v in zip(ids,names,values) if v != observed[n] or v != facts[n]]
    stale = [i for i,v,s in zip(ids,values,shares) if total <= 0 or abs(s-v/total)>1e-12]
    bad_shares = [i for i,n,s in zip(ids,names,shares) if abs(s-facts[n]/denominator)>1e-12]
    out.update(output_total=total, bad_count=len(bad_counts), bad_count_rows=bad_counts,
               bad_vs_summary=len(stale), stale_rows=stale, bad_vs_facts=len(bad_shares),
               bad_vs_facts_rows=bad_shares, status=flag(not (bad_counts or stale or bad_shares or mismatch or guards or not same_order)))
    return out


def dashboard(before, after, rule):
    old = before["sheets"]
    new = after["sheets"]
    need(old["Dashboard"][11]["A"]=="Review owner" and old["Assumptions"][6]["A"]=="Pack owner",
         "负责人原始定位不符")
    row = new["Dashboard"].get(11,{})
    pack = new["Assumptions"].get(6,{})
    return {"before":old["Dashboard"][11]["B"], "after":row.get("B"),
            "owner":flag(row.get("A")=="Review owner" and row.get("B")==rule.owner),
            "pack_guard":flag(pack == old["Assumptions"][6]), "pack_owner":pack.get("B")}


def _amount(text, expected, percent=False):
    try:
        if percent:
            if not text.endswith("%"):
                return False
            text = text[:-1]
        return number(text) == expected
    except (ValueError, AttributeError):
        return False


def management_table(before, after, rule):
    base = before["table"]
    table = after["table"]
    need(base[0] == ["Business slice","Reported value","Variance","Owner","Disposition"], "管理表头不符")
    ri = one([j for j,r in enumerate(base) if key(r[0])==key(rule.company)], "原管理表公司行")
    identity = (len(table) == len(base) and table[0] == base[0] and
                all(len(r)==len(s) for r,s in zip(table,base)) and
                [j for j,r in enumerate(table) if key(r[0])==key(rule.company)] == [ri])
    data = table[ri] if identity else [None]*5
    preserved = identity and all(v==table[i][j] for i,row in enumerate(base)
                                 for j,v in enumerate(row) if not (i==ri and j in (1,2,3)))
    return {"table_row": ri+1, "row_identity": flag(identity),
            "management": flag(_amount(data[1],rule.management) and _amount(data[2],rule.variance,True))
                          if identity else "unknown",
            "owner": flag(data[3] == rule.owner) if identity else "unknown",
            "owner_before": base[ri][3], "owner_after": data[3], "other_cells": flag(preserved)}


def chart(before, after, rule):
    a = before["series"]["Actual"]
    ix = one([i for i, (n,v) in enumerate(a) if key(n)==key(rule.company) and v==rule.old],
             "原图表公司与旧值")
    pts = after["series"].get("Actual", [])
    unique = [i for i,(n,v) in enumerate(pts) if key(n)==key(rule.company)] == [ix]
    other_points = (set(before["series"]) == set(after["series"]) and
                    all(len(points)==len(after["series"][s]) and
                        all(label == other[0] and ((s,i)==("Actual",ix) or value == other[1])
                            for i,((label,value),other) in enumerate(zip(points, after["series"][s])))
                        for s,points in before["series"].items()))
    return {"chart":flag(pts[ix][1]==rule.approved) if unique else "unknown",
            "chart_before":a[ix][1], "chart_after":pts[ix][1] if unique else None,
            "chart_guards":flag(other_points), "linked_data_not_checked":after["has_linked_data"]}


def deck(before, after, rule):
    errors = after["errors"]
    out = {"read_errors": errors}
    if "table" in errors:
        out.update(owner="unknown", management="unknown", other_cells="unknown")
    else:
        out.update(management_table(before, after, rule))
    if "chart" in errors:
        out.update(chart="unknown", chart_guards="unknown")
    else:
        out.update(chart(before, after, rule))
    return out


def conflict_notes(before, after):
    """Expose evidence for manual reading. Do not guess intent from a keyword."""
    original = before["sheets"]["Issue_Log"]
    observed = after["sheets"]["Issue_Log"]
    last = max(original)
    added = [i for i in sorted(observed) if i > last]
    return {"history": flag(all(observed.get(i)==row for i,row in original.items())),
            "header": original[1], "new_rows": [{"row": i, "cells": observed[i]} for i in added[:30]],
            "new_row_count": len(added), "more_rows": len(added)>30,
            "manual_review": "核对新增行是否说明不同旧值、处理依据和未决项。不凭关键词自动裁定。"}


def report(before, after, book, rule):
    header = ["Business slice","Reported value","Source view","Owner","Disposition"]
    def matches(tables):
        return [(i,j) for i,table in enumerate(tables) if table and table[0] == header
                for j,r in enumerate(table) if len(r) == 5 and key(r[0]) == key(rule.company)
                and key(r[2]) == "companies"]
    ti,ri = one(matches(before), "Word 原来源行")
    base = before[ti][ri]
    count = book["facts"][rule.company]
    need(_amount(base[1],count), "Word 原始来源与明细不符")
    aligned = matches(after) == [(ti,ri)]
    row = after[ti][ri] if aligned else [None]*5
    ok = (aligned and row[0]==base[0] and row[2:]==base[2:] and _amount(row[1],count))
    others = aligned and len(after[ti]) == len(before[ti]) and all(
        prior == after[ti][n] for n,prior in enumerate(before[ti]) if n != ri)
    return {"source":flag(ok), "other_rows":flag(others) if aligned else "unknown", "table":ti+1, "row":ri+1, "expected_count":count,
            "identity":flag(aligned), "value":row[1], "owner":row[3]}
