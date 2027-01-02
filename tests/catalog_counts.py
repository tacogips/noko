"""Check a full native catalog run from stdin.

usage: catalog_counts.py {modelcatalog|configtoml}
"""

import sys
from pathlib import Path

import native_tests
from runhost_native import source_names

ROOT = Path(__file__).resolve().parents[1]

# Keep the reviewed tests required even if a declaration disappears from source.
REQUIRED = {
    "modelcatalog": (
        "anonymous_catalog_is_exactly_the_declared_defaults",
        "four_layers_follow_the_historical_precedence_in_every_order",
        "one_layer_keeps_the_greatest_serialized_bytes",
        "efforts_survive_for_three_backends_only",
        "order_is_canonical_before_wire_renaming",
        "filter_selects_one_driver_and_show_takes_the_first_row",
        "filter_refusals_are_distinct",
        "rendering_has_fixed_bytes_for_show_text_and_empty_lists",
        "every_allocation_failure_is_reported_and_leaks_nothing",
        "candidate_and_effort_bounds_are_checked_first",
        "pricing_pins_the_instance_declaration_and_the_listing",
    ),
    "configtoml": (
        "locator_prefers_xdg_and_fails_closed",
        "catalog_url_policy_matches_history",
        "toml_reader_is_strict_and_keeps_values",
        "document_validation_names_the_failure",
        "admission_reads_only_private_single_files",
        "force_never_replaces_a_link_or_its_target",
        "set_edits_one_key_and_validates_before_writing",
        "media_apple_local_requires_both_flags_and_exact_pins",
    ),
}


def catalog_names(package, discovered):
    names = native_tests.selection(discovered)
    missing = sorted({f"{package}.{name}" for name in REQUIRED[package]} - set(names))
    if missing:
        raise native_tests.Rejected(f"required tests missing from the sources: {missing}")
    return names


def require_rejection(label, check, *args):
    try:
        check(*args)
    except native_tests.Rejected:
        return
    raise native_tests.Rejected(f"control accepted {label}")


def successful_report(names):
    lines = [f"Test #{index} {name} changed state to Successful." for index, name in enumerate(names)]
    return "\n".join([*lines, f"Finished {len(names)} tests in 1ms. All tests were successful.", ""])


def controls(package, names):
    native_tests.clean_controls(names)
    report = successful_report(names)
    repeated = report.splitlines()[0]
    foreign = f"Test #{len(names)} catalog_control.extra changed state to Successful."
    unknown = 'No test found for the name: "catalog_control.extra"'
    for label, line in (
        ("a repeated terminal state", repeated),
        ("an extra foreign success", foreign),
        ("an unknown-name diagnostic", unknown),
    ):
        require_rejection(label, native_tests.clean, names, 0, f"{line}\n{report}")

    required = f"{package}.{REQUIRED[package][0]}"
    fresh = max(names, key=len) + "_control"
    substituted = [fresh if name == required else name for name in names]
    require_rejection("a substituted required declaration", catalog_names, package, substituted)
    require_rejection("a repeated declaration", catalog_names, package, [*names, required])

    expanded = catalog_names(package, [*names, fresh])
    native_tests.clean(expanded, 0, successful_report([*names, fresh]))
    require_rejection("a run missing the added declaration", native_tests.clean, expanded, 0, report)


def main(argv):
    if len(argv) != 1 or argv[0] not in REQUIRED:
        print(__doc__, file=sys.stderr)
        return 2
    package = argv[0]
    directory = ROOT / "odin" / package
    try:
        names = catalog_names(package, source_names(sorted(directory.glob("*.odin")), package))
        controls(package, names)
        native_tests.clean(names, 0, sys.stdin.read())
    except (native_tests.Rejected, OSError, UnicodeError) as error:
        print(f"catalog-counts {package}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
