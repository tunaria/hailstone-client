import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("gen_opcodes", ROOT / "tools/gen_opcodes.py")
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)

CONF = b"OP_Unknown=0x0000\nOP_SendLoginInfo=0x7a09 # login\n# OP_Commented=0x1111\nOP_ApproveWorld=0x7499\n"


class GenOpcodesTests(unittest.TestCase):
    def test_header_names_the_source_and_the_table(self):
        text = gen.generate(CONF)
        self.assertIn(f"// Source: patch_RoF2.conf sha256 {gen.source_hash(CONF)} (3 rows).\n", text)
        rows = [("Unknown", 0), ("SendLoginInfo", 0x7A09), ("ApproveWorld", 0x7499)]
        rows += [(name, value) for name, value in gen.STOCK_ROF2_ADDITIONS]
        self.assertIn(f"// Table: sha256 {gen.table_hash(rows)} ", text)
        self.assertIn(f"// {len(rows)} opcodes; ", text)
        self.assertEqual(gen.check(text), [])
        self.assertEqual(gen.check(text, CONF), [])

    def test_crlf_conf_has_the_same_source_hash(self):
        self.assertEqual(gen.source_hash(CONF.replace(b"\n", b"\r\n")), gen.source_hash(CONF))
        self.assertEqual(gen.generate(CONF.replace(b"\n", b"\r\n")), gen.generate(CONF))

    def test_hand_edits_fail(self):
        text = gen.generate(CONF)
        self.assertTrue(gen.check(text.replace("HAILSTONE_OP(ApproveWorld, 0x7499)", "HAILSTONE_OP(ApproveWorld, 0x749a)")))
        self.assertTrue(gen.check(text.replace("HAILSTONE_OP(ApproveWorld, 0x7499)\n", "")))
        self.assertTrue(gen.check(text + "#define EXTRA 1\n"))
        self.assertTrue(gen.check("\n".join(l for l in text.split("\n") if not l.startswith("// Source:"))))

    def test_other_conf_fails(self):
        text = gen.generate(CONF)
        self.assertTrue(gen.check(text, CONF.replace(b"0x7499", b"0x7498")))

    def test_checked_in_table_matches_its_header(self):
        self.assertEqual(gen.check((ROOT / "src/net/opcodes_rof2.inc").read_text(encoding="ascii")), [])


if __name__ == "__main__":
    unittest.main()
