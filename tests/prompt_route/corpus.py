"""The byte corpus of the whole-route replay and its independent wire sizes.

The sizes come from the turns oracle (tests/prompt_turns/check.py), never from
production. route.qnt repeats them as F_* constants and the replay binary
repeats the texts. check.py requires all three to agree.

    python -IB tests/prompt_route/corpus.py
"""
import importlib.util
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "prompt_turns_oracle", Path(__file__).resolve().parents[1] / "prompt_turns" / "check.py")
oracle = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(oracle)

PARENT_CANARY = "canary-p7q"
REPLACEMENT_CANARY = "canary-r3z"
PARENT = PARENT_CANARY + ' say "hi" back\\slash\nnext\ttab\rcr \b\f\x01 é 日本 \U0001F600 ' + "x" * 60
PLAIN_PARENT = "plain parent " + "z" * 80
GOOD = REPLACEMENT_CANARY + 'short "r" \\ \n\t\b\f\x01 é \U0001F600'
SMALL = "ok"
OTHER = "no"
# Fewer raw bytes than PARENT, more encoded bytes: every byte costs six.
GROWN = "\x01" * 40
HANDOVER = {"overflow": oracle.OVERFLOW_LINE, "refusal": oracle.REFUSAL_LINE}


def equal_to_parent(rejection):
    """A replacement whose assembled frame has exactly the parent frame size."""
    line = HANDOVER[rejection]
    return "y" * (oracle.size(PARENT) - oracle.size(line))


def texts():
    """Index to text, in the order of the replay binary."""
    return {
        1: PARENT, 2: PLAIN_PARENT, 3: GOOD, 4: SMALL, 5: GROWN,
        6: equal_to_parent("refusal"), 7: equal_to_parent("overflow"), 8: OTHER,
    }


def constants():
    """The F_* constants that route.qnt must carry."""
    out = {"F_P0": oracle.size(PARENT), "F_P1": oracle.size(PLAIN_PARENT)}
    for name, text in (("GOOD", GOOD), ("SMALL", SMALL), ("GROWN", GROWN), ("OTHER", OTHER)):
        out[f"F_{name}"] = oracle.size(text)
        out[f"F_O_{name}"] = oracle.size(oracle.OVERFLOW_LINE + text)
        out[f"F_R_{name}"] = oracle.size(oracle.REFUSAL_LINE + text)
    out["F_R_EQUAL"] = oracle.size(oracle.REFUSAL_LINE + equal_to_parent("refusal"))
    out["F_O_EQUAL"] = oracle.size(oracle.OVERFLOW_LINE + equal_to_parent("overflow"))
    out["RAW_P0"] = len(PARENT.encode())
    out["RAW_GROWN"] = len(GROWN.encode())
    return out


if __name__ == "__main__":
    for key, value in constants().items():
        print(key, value)
