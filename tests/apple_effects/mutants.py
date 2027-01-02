"""Require the named forbidden attempt to kill each Apple effects mutant."""
import argparse
from pathlib import Path
import sys

from check import Case, HERE, ROOT, absolute_private, cdhash, cross_consent, require, revoked, signed_fixture


sys.path.append(str(ROOT / "scripts"))
import fault_controls  # noqa: E402

MUTANTS = {"apple_skip_final_grant": revoked, "apple_audio_call_grant": cross_consent}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("--consumer", action="store_true")
    parser.add_argument("--clean-host", type=Path)
    args = parser.parse_args()
    faults = fault_controls.wanted("verify:apple-effects", fault_controls.defines(
        "APPLE_MUTANT", MUTANTS, "odin/connectors/apple"))
    if not faults:
        return
    folder = absolute_private(args.folder)
    package = HERE / "consumer" if args.consumer else ROOT / "odin/cmd/noko"
    if args.clean_host:
        clean = args.clean_host.resolve()
        clean_pin = cdhash(clean.parent / "NokoAppleNotifier.app", folder)
    else:
        clean, clean_pin = signed_fixture(folder / "clean", package)
    for name, case in MUTANTS.items():
        case(Case(folder / (name + "-clean"), clean, clean_pin))
        host, pin = signed_fixture(folder / name, package, mutant=name)
        try:
            case(Case(folder / (name + "-observed"), host, pin))
        except AssertionError as error:
            require(str(error).startswith(f"[{name}] "), f"wrong mutation failure: {error}")
            print(f"PASS observed {error}", flush=True)
        else:
            raise AssertionError(f"{name} survived")


if __name__ == "__main__":
    main()
