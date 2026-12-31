"""Exercise the shipped social CLI against exact pre-integration command output."""
import hashlib
import json
from pathlib import Path
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "socialnative"))
from discovery import CLI, check_discovery, check_workflow, load_inventory  # noqa: E402


class Frozen:
    def __init__(self):
        # Four responses are identical to fixtures from the earlier service gate.
        # Pin their digests independently to the bytes captured from 105cbf63.
        shared = json.loads((HERE.parent / "services/8d5ef35f.json").read_bytes())
        responses = {tuple(r["argv"]): r["stdout"] for r in shared["responses"]}
        fixture = json.loads((HERE / "105cbf63.json").read_bytes())
        assert fixture["revision"] == "105cbf6375cb5d95984d3375bf573dd811905d43"
        self.pending = {}
        for r in fixture["responses"]:
            argv = tuple(r["argv"])
            data = (r["stdout"] if "stdout" in r else responses[argv]).encode()
            assert data and hashlib.sha256(data).hexdigest() == r["sha256"], argv
            assert argv not in self.pending, argv
            self.pending[argv] = data
        assert len(self.pending) == 5

    def call(self, *argv):
        return self.pending.pop(argv)


def main(binary, manifest):
    inventory = load_inventory(manifest)
    baseline = Frozen()
    with tempfile.TemporaryDirectory(prefix="social-frozen-") as scratch:
        home = Path(scratch).resolve()
        check_discovery(CLI(binary, home), inventory, baseline)
        assert not baseline.pending, list(baseline.pending)
        check_workflow(binary, home)
    print("Checked 5 frozen responses and all 8 native social families offline.")


if __name__ == "__main__":
    main(*(Path(arg).resolve(strict=True) for arg in sys.argv[1:]))
