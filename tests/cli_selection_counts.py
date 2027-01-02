"""Check the frozen CLI acceptance roster against one complete runner log."""
import re
import sys
from typing import Literal

import native_tests

GUIDES_ORIGINAL: tuple[str, ...] = (
    "guides.table_is_sorted_and_unique",
    "guides.every_body_has_the_form",
    "guides.bodies_name_no_machine_or_model",
    "guides.help_words_route",
    "guides.skill_is_exact",
    "guides.render_writes_front_matter",
    "guides.render_refuses_one_byte_short",
    "guides.root_lists_every_command_once_and_fits",
)
GUIDES_ADDED: tuple[str, ...] = ("guides.productivity_help_preserves_exact_families_and_suffixes",)
MAIN_SELECTED: tuple[str, ...] = (
    "main.guides_match_the_dispatch",
    "main.guides_name_every_registered_operation",
    "main.guide_branch_precedes_the_model_defaults",
    "main.model_help_selects_its_text",
    "main.model_help_names_every_route_and_source",
)
DOCS_ORIGINAL: tuple[str, ...] = (
    "connector_googledocs.routes",
    "connector_googledocs.arguments",
    "connector_googledocs.numbers",
    "connector_googledocs.unknown_commands",
    "connector_googledocs.family_matches_the_commands",
    "connector_googledocs.scan_values",
    "connector_googledocs.scan_finds_the_token",
    "connector_googledocs.reasons",
    "connector_googledocs.scan_without_memory",
    "connector_googledocs.scan_wipes_what_it_decodes",
    "connector_googledocs.messages",
    "connector_googledocs.provider_cursor_rules",
    "connector_googledocs.no_request_without_the_starting_cursor",
    "connector_googledocs.page_envelope_keeps_every_byte",
    "connector_googledocs.unsynced_download_is_named",
    "connector_googledocs.pages_build_each_url_once",
    "connector_googledocs.large_pages_are_held_once",
    "connector_googledocs.an_early_end_is_not_a_whole_upload",
    "connector_googledocs.write_routes",
    "connector_googledocs.write_arguments",
    "connector_googledocs.guards",
    "connector_googledocs.documents",
    "connector_googledocs.batch_requests",
    "connector_googledocs.a_document_is_walked_once",
    "connector_googledocs.upload_steps",
    "connector_googledocs.write_messages",
)
DOCS_ADDED: tuple[str, ...] = (
    "connector_googledocs.sheets_saved_rows_match_direct_and_registry",
    "connector_googledocs.sheets_saved_batch_formula_mode_and_receipt",
)
REGISTRY: tuple[str, ...] = (
    "connector_registry.shipped_table_is_valid",
    "connector_registry.bad_tables_grant_nothing",
)

ROSTERS = {
    "guides": (9, ((8, GUIDES_ORIGINAL), (1, GUIDES_ADDED))),
    "main": (5, ((5, MAIN_SELECTED),)),
    "googledocs": (28, ((26, DOCS_ORIGINAL), (2, DOCS_ADDED))),
    "registry": (2, ((2, REGISTRY),)),
}
ANSI = re.compile(r"\x1b\[[0-9;]*m")
TRANSITION = re.compile(
    r"\[INFO \] --- \[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\]"
    r" Test #([0-9]+) (\w+\.\w+) changed state to (\w+)\."
)


def plain_log(output: str) -> str:
    plain = ANSI.sub("", output).replace("\r\n", "\n")
    if not output.endswith("\n") or "\0" in plain or "\r" in plain:
        raise native_tests.Rejected("incomplete or malformed runner log")
    return plain


def check_transitions(
    names: tuple[str, ...], output: str, *, terminal: Literal["Successful", "Failed"] = "Successful",
) -> None:
    """Require a unique start and matching terminal ID for each name before the report."""
    expected = set(native_tests.selection(names))
    started: dict[str, str] = {}
    ids: set[str] = set()
    ended: set[str] = set()
    summary = False
    for line in plain_log(output).split("\n"):
        if line.startswith("Finished "):
            if summary or ended != expected:
                raise native_tests.Rejected("runner summary without exactly the expected transitions")
            summary = True
        if "Test #" not in line and "changed state to" not in line:
            continue
        match = TRANSITION.fullmatch(line)
        if summary or match is None:
            raise native_tests.Rejected(f"malformed or late runner transition: {line!r}")
        number, name, state = match.groups()
        number = number.lstrip("0") or "0"
        if name not in expected:
            raise native_tests.Rejected(f"unexpected runner name: {name}")
        if state == "Running" and name not in started and number not in ids:
            started[name] = number
            ids.add(number)
        elif state == terminal and started.get(name) == number and name not in ended:
            ended.add(name)
        else:
            raise native_tests.Rejected(f"unexpected runner transition: {line!r}")
    if not summary:
        raise native_tests.Rejected("missing runner summary")


def main(argv: list[str]) -> int:
    if (len(argv) != 3 or argv[0] not in ROSTERS
            or re.fullmatch(r"0|[1-9][0-9]*", argv[1]) is None
            or re.fullmatch(r"0|[1-9][0-9]{0,2}", argv[2]) is None or int(argv[2]) > 255):
        print("usage: cli_selection_counts.py KEY COUNT STATUS", file=sys.stderr)
        return 2
    key, count, status = argv
    total, groups = ROSTERS[key]
    try:
        if count != str(total):
            raise native_tests.Rejected(f"{key} count {count}, expected {total}")
        names = tuple(native_tests.selection(name for _, group in groups for name in group))
        if len(names) != total or any(len(group) != size for size, group in groups):
            raise native_tests.Rejected(f"invalid frozen group sizes for {key}")
        output = sys.stdin.buffer.read().decode("utf-8")
        plain = plain_log(output)
        native_tests.clean(names, int(status), plain)
        check_transitions(names, plain)
    except (OSError, UnicodeError, native_tests.Rejected) as error:
        diagnostic, _, _ = str(error).partition("\n")
        print(f"cli-selection-counts: {diagnostic}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
