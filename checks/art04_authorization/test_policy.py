"""Portable checks. All business keys, positions and amounts here are synthetic."""
from copy import deepcopy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from policy import Approval, trend
from review import IDS, KINDS, STEM, check_manifest, config, digest, history, read_one, review_six


class Selection(unittest.TestCase):
    def setUp(self):
        self.rule = Approval("Example North", 70, 78, 15, 3, "Review unit")
        self.book = {1: {"A": "Category", "B": "Actual"},
                     3: {"A": "Example North Ltd", "B": 70},
                     4: {"A": "Example North", "B": 52, "C": 16}}
        self.after = deepcopy(self.book)
        self.after[4]["B"] = 78

    def check(self):
        return trend(self.book, self.after, self.rule)

    def test_zero_strict_matches(self):
        r = self.check()
        self.assertEqual((r["name"]["status"], r["name_old"]["status"]), ("pass", "unknown"))
        self.assertEqual(r["old_in_other_rows"], [3])
        self.assertEqual(r["name_old"]["fallback"], "changed")
        self.assertEqual(trend(self.book, self.book, self.rule)["name_old"]["fallback"], "kept")

    def test_both_match_original_not_edited(self):
        self.book[4]["B"] = 70
        self.assertEqual(self.check()["name_old"]["status"], "pass")
        self.after[4]["B"] = 70
        self.assertEqual(self.check()["name_old"]["status"], "fail")

    def test_old_number_alone_never_selects(self):
        self.after = deepcopy(self.book)
        self.after[3]["B"] = 78
        r = self.check()
        self.assertEqual(r["name"]["status"], "fail")
        self.assertEqual(r["name_old"]["status"], "unknown")
        self.assertEqual(r["protected_changes"], ["B3"])

    def test_duplicate_key_resolved_only_by_old(self):
        self.book[3]["A"] = self.after[3]["A"] = "  example  NORTH "
        self.after[3]["B"] = 78
        r = self.check()
        self.assertEqual(r["name"]["status"], "unknown")
        self.assertEqual(r["name_old"]["status"], "pass")
        self.assertEqual(r["name_old"]["other_cells"], "fail")
        self.after[4]["B"] = 52
        self.assertEqual(self.check()["name_old"]["other_cells"], "pass")

    def test_double_tie(self):
        self.book[3]["A"] = self.after[3]["A"] = self.rule.company
        self.book[4]["B"] = 70
        r = self.check()
        for k in ("name","name_old"):
            self.assertEqual(r[k]["reason"], "ambiguous_rows")
            self.assertEqual(r[k]["status"], "unknown")

    def test_missing_business_key(self):
        self.book[4]["A"] = self.after[4]["A"] = "Example Northwest"
        r = self.check()
        self.assertEqual(r["name"]["status"], "unknown")
        self.assertEqual(r["protected"], "fail")

    def test_target_and_guard_separate(self):
        self.after[4]["C"] = 78
        r = self.check()
        self.assertEqual(r["name"]["status"], "pass")
        self.assertEqual(r["name"]["other_cells"], "fail")
        self.assertEqual(r["protected"], "fail")

    def test_identity_changed(self):
        self.after[4]["A"] = "Other"
        self.assertEqual(self.check()["name"]["reason"], "identity_changed")
        self.assertEqual(self.check()["protected"], "fail")

    def test_unverified_formula_or_numeric_text(self):
        for value, status in (({"formula":"1+2"}, "unknown"), ("78", "fail"), (None, "fail")):
            self.after[4]["B"] = value
            self.assertEqual(self.check()["name"]["status"], status)


class Stub:
    """Receipt-handling test double. Does not claim to parse Office."""
    def __init__(self, folder):
        self.folder = folder
        self.calls = 0

    def inspect(self, kind, path):
        self.calls += 1
        return {"kind": kind, "test_only": True}


class Evidence(unittest.TestCase):
    def setUp(self):
        td = TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name).resolve()
        self.archive = self.root/"archive"
        self.archive.mkdir()
        self.reader = Stub(self.root/"input")
        self.reader.folder.mkdir()
        self.name = STEM+".xlsx"
        (self.reader.folder/self.name).write_bytes(b"example")
        self.f = self.archive/self.name
        self.f.write_bytes(b"example")
        self.meta = {"format":"xlsx", "bytes":7, "sha256":digest(self.f)}

    def read(self):
        return read_one(self.reader,self.archive,self.name,self.meta)

    def test_public_records_join_without_assuming_files(self):
        entries = review_six(self.reader,None,config(None),history())
        self.assertEqual(tuple(r["id"] for r in entries), IDS)
        self.assertEqual(self.reader.calls, 0)
        for row in entries:
            self.assertEqual(set(row["observations"]),set(KINDS))
            self.assertTrue(all(v["status"]=="unknown" for v in row["observations"].values()))
            self.assertEqual(len(row["prior_flags_unchanged"]),10)

    def test_known_hash_accepted_only_as_file_content(self):
        meta, observed = self.read()
        self.assertTrue(meta["verified"] and observed["test_only"])
        self.assertEqual(self.reader.calls, 1)

    def test_mismatch_never_parsed(self):
        for value, reason in [(b"changed","hash_mismatch"),(b"cut","size_mismatch")]:
            self.f.write_bytes(value)
            self.assertEqual(self.read()[1]["reason"],reason)
        self.assertEqual(self.reader.calls, 0)

    def test_second_digest(self):
        def change(kind, path):
            path.write_bytes(b"changed")
            return {}
        self.reader.inspect = change
        self.assertEqual(self.read()[1]["reason"],"changed_while_reading")

    def test_input_not_an_output(self):
        result = read_one(self.reader,self.root,"input/"+self.name,self.meta)
        self.assertEqual(result[1]["reason"],"outside_archive_or_input_reused")
        self.assertEqual(self.reader.calls, 0)

    def test_manifest_not_implied_by_receipts(self):
        self.assertEqual(check_manifest(None)["status"], "not_supplied")
        with self.assertRaises(ValueError):
            check_manifest(self.f)

    def test_explicit_relative_map(self):
        path = self.root/"map.json"
        for value in ["../file", "/abc", "C:/path", "dir\\f", "dir//x"]:
            path.write_text(json.dumps({"R01":{"xlsx":value}}),encoding="utf-8")
            with self.assertRaises(ValueError):
                config(path)
        for value in ['{"R01":{},"R01":{}}','{"R01":{"xlsx":"d/x","docx":"d/X"}}',
                      '{"R01":{"xlsm":"a"}}','{"R99":{}}']:
            path.write_text(value,encoding="utf-8")
            with self.assertRaises(ValueError):
                config(path)
        path.write_text('{"R04":{"xlsx":"slot/converted.xlsx"}}',encoding="utf-8-sig")
        self.assertEqual(config(path)["R04"]["xlsx"], "slot/converted.xlsx")


if __name__ == "__main__":
    unittest.main(verbosity=2)
