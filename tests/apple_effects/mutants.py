"""Require the named forbidden behavior to kill each Apple effects mutant."""
import argparse
from functools import partial
from pathlib import Path
import sys

from check import (Case, HERE, READ_POLICY_CUTS, ROOT, absolute_private, cdhash, cross_consent,
                   notification_read_release, require, revoked, signed_fixture, suspended_cancel)


sys.path.append(str(ROOT / "scripts"))
import fault_controls  # noqa: E402

MUTANTS = {"apple_skip_final_grant": revoked, "apple_audio_call_grant": cross_consent}


def main():
    controls = {
        "apple_skip_final_grant": [("", revoked)],
        "apple_audio_call_grant": [("", cross_consent)],
        "apple_cleanup_resume": [("", suspended_cancel)],
        "apple_skip_read_release": [
            (f"-{operation}-{decision}", partial(notification_read_release, operation=operation, decision=decision))
            for operation in ("list", "settings") for decision in READ_POLICY_CUTS
        ],
    }
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("--consumer", action="store_true")
    parser.add_argument("--clean-host", type=Path)
    parser.add_argument("--only", choices=controls, action="append", help="run only the selected mutant control")
    args = parser.parse_args()
    faults = fault_controls.wanted("verify:apple-effects", fault_controls.defines(
        "APPLE_MUTANT", controls, "odin/connectors/apple"))
    if not faults:
        return
    folder = absolute_private(args.folder)
    package = HERE / "consumer" if args.consumer else ROOT / "odin/cmd/noko"
    if args.clean_host:
        clean = args.clean_host.resolve()
        clean_pin = cdhash(clean.parent / "NokoAppleNotifier.app", folder)
    else:
        clean, clean_pin = signed_fixture(folder / "clean", package)
    for name in args.only or controls:
        for suffix, case in controls[name]:
            case(Case(folder / (name + "-clean" + suffix), clean, clean_pin))
        host, pin = signed_fixture(folder / name, package, mutant=name)
        for suffix, case in controls[name]:
            try:
                case(Case(folder / (name + "-observed" + suffix), host, pin))
            except AssertionError as error:
                require(str(error).startswith(f"[{name}] "), f"wrong mutation failure: {error}")
                print(f"PASS observed {error}", flush=True)
            else:
                raise AssertionError(f"{name}{suffix} survived")


if __name__ == "__main__":
    main()
