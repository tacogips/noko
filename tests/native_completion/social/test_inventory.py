"""Check the independent social inventory and its exact Meta alias refusals."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
INVENTORY = (HERE / "inventory.json").relative_to(ROOT).as_posix()
META = "meta-marketing"

# Literal selector spellings and authority names from the pinned Rust
# deleter and catalog. Joining the command words would give the wrong IDs.
DELETE_ALIASES = (
    ("ads.campaigns.delete", "ads.campaign.delete"),
    ("ads.ad-sets.delete", "ads.adset.delete"),
    ("ads.ads.delete", "ads.ad.delete"),
    ("ads.ad-creatives.delete", "ads.adcreative.delete"),
    ("graph.delete", "generic.delete"),
)
META_OTHER_OPERATIONS = (
    "ads.ad-accounts.list", "ads.ad-accounts.get",
    "ads.campaigns.list", "ads.campaigns.get", "ads.ad-sets.list", "ads.ad-sets.get",
    "ads.ads.list", "ads.ads.get", "ads.ad-creatives.list", "ads.ad-creatives.get",
    "ads.insights.read", "graph.get", "graph.collect",
    "ads.campaign.create", "ads.campaign.update", "ads.adset.create", "ads.adset.update",
    "ads.ad.create", "ads.ad.update", "ads.adcreative.create", "ads.adcreative.update",
    "generic.write", "graph.post", "plan.apply", "plan.reconcile",
)
COUNTS = {
    "google-analytics": (251, 45),
    "google-marketing": (42, 2),
    "instagram": (54, 0),
    META: (30, 0),
    "thread": (37, 0),
    "tiktok-business": (9, 0),
    "x": (65, 5),
    "youtube": (11, 0),
}


class InventoryTests(unittest.TestCase):
    def test_meta_inventory_uses_only_canonical_delete_ids(self):
        inventory = json.loads((ROOT / INVENTORY).read_bytes())
        self.assertEqual(tuple(inventory), tuple(COUNTS))
        for family, (executable, schema_only) in COUNTS.items():
            with self.subTest(family=family):
                entry = inventory[family]
                self.assertEqual(set(entry), {"executable", "schemaOnly"})
                self.assertEqual(len(entry["executable"]), executable)
                self.assertEqual(len(entry["schemaOnly"]), schema_only)
                for names in entry.values():
                    self.assertEqual(names, sorted(set(names)))
                self.assertTrue(set(entry["executable"]).isdisjoint(entry["schemaOnly"]))
        canonical = [name for _, name in DELETE_ALIASES]
        self.assertEqual(inventory[META]["executable"], sorted([*META_OTHER_OPERATIONS, *canonical]))
        for alias, _ in DELETE_ALIASES:
            with self.subTest(alias=alias):
                self.assertNotIn(alias, inventory[META]["executable"])
                self.assertNotIn(alias, inventory[META]["schemaOnly"])

    def test_coverage_refuses_each_equal_count_delete_alias_substitution(self):
        matrix = json.loads((HERE / "matrix.json").read_bytes())
        original = (ROOT / INVENTORY).read_bytes()
        with TemporaryDirectory(prefix="social-inventory-") as directory:
            work = Path(directory)
            for name in matrix["sha256"]:
                target = work / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / name, target)

            evidence = work / "evidence"
            evidence.mkdir()
            (evidence / "planned-cases").write_text("frozen-discovery\n", encoding="utf-8")
            (evidence / "dispatch.tsv").write_text("frozen-discovery\tfrozen-discovery\n", encoding="utf-8")
            (evidence / "planned-selections.tsv").touch()
            command = [sys.executable, "-IB", str(HERE / "coverage.py"),
                       "plan", str(evidence), "none", "frozen-discovery"]

            def invoke():
                return subprocess.run(command, cwd=work, env={"LC_ALL": "C"},
                                      stdin=subprocess.DEVNULL, capture_output=True,
                                      text=True, timeout=15, check=False)

            baseline = invoke()
            self.assertEqual((baseline.returncode, baseline.stdout, baseline.stderr), (0, "", ""))
            for alias, canonical in DELETE_ALIASES:
                with self.subTest(alias=alias, canonical=canonical):
                    mutated = json.loads(original)
                    names = mutated[META]["executable"]
                    names[names.index(canonical)] = alias
                    names.sort()
                    self.assertEqual(len(names), 30)
                    self.assertEqual(len(set(names)), 30)
                    (work / INVENTORY).write_text(json.dumps(mutated, indent=2) + "\n", encoding="utf-8")
                    result = invoke()
                    self.assertEqual((result.returncode, result.stdout, result.stderr),
                                     (1, "", f"Social coverage: social control input differs: {INVENTORY}\n"))


if __name__ == "__main__":
    unittest.main()
