"""Source inventories and exact runner verdicts for the GC gates."""
from collections.abc import Sequence
from pathlib import Path
import re


class Rejected(Exception):
    pass


# The reviewed floors are independent of discovery and runner output.
REQUIRED = {
    "pure": (
        "gcsweep.admission_refuses_every_difference",
        "gcsweep.automatic_attempt_boundary",
        "gcsweep.automatic_override_only_protects",
        "gcsweep.bad_accounting_fails",
        "gcsweep.commit_is_refused_after_the_identity_was_admitted",
        "gcsweep.commit_requires_mode_authority_exclusion_and_fresh_evidence",
        "gcsweep.families_protect_as_a_whole",
        "gcsweep.links_out_of_a_family_protect_both_sides",
        "gcsweep.log_selection_applies_age_or_cap_after_grace",
        "gcsweep.overflow_and_unsafe_inputs_never_claim_success",
        "gcsweep.policy_decoding_is_strict_and_replaces_whole_categories",
        "gcsweep.report_maps_store_and_target_states",
        "gcsweep.selection_is_oldest_first_and_bounded",
        "gcsweep.unverified_logs_are_protected_not_selected",
        "gcsweep.work_limits_and_ties_are_deterministic",
    ),
    "reader": (
        "gcsweep_local.automatic_config_read_fails_closed_on_allocation_and_unsafe_files",
        "gcsweep_local.generated_trees_list_only_aged_safe_entries",
        "gcsweep_local.injected_swaps_and_changes_make_the_category_unavailable",
        "gcsweep_local.logs_are_listed_without_following_links_or_changing_them",
        "gcsweep_local.unsafe_roots_links_and_modes_are_refused",
    ),
    "native": (
        "gcsweep_remove.a_change_after_planning_is_refused",
        "gcsweep_remove.a_crash_after_commit_is_finished_by_the_next_run",
        "gcsweep_remove.a_crash_before_commit_deletes_nothing",
        "gcsweep_remove.a_held_session_lock_keeps_the_family",
        "gcsweep_remove.a_retired_session_cannot_be_written_again",
        "gcsweep_remove.an_expired_family_is_deleted_and_nothing_else",
        "gcsweep_remove.an_interrupted_removal_outside_the_default_layout_is_finished",
        "gcsweep_remove.artifact_ownership_decides",
        "gcsweep_remove.artifact_removal_never_leaves_its_tree",
        "gcsweep_remove.automatic_record_refuses_substituted_lock_or_stamp",
        "gcsweep_remove.automatic_record_requires_its_lock_and_examined_predecessor",
        "gcsweep_remove.automatic_stamp_faults_leave_only_a_valid_previous_or_new_record",
        "gcsweep_remove.automatic_stop_rolls_back_or_leaves_committed_cleanup_pending",
        "gcsweep_remove.automatic_user_binding_finds_the_same_lock_without_runtime_configuration",
        "gcsweep_remove.every_protection_keeps_all_rows",
        "gcsweep_remove.independent_messages_are_retired_alone",
        "gcsweep_remove.internal_invocations_count_once_against_the_bound",
        "gcsweep_remove.logs_are_removed_only_when_unchanged",
        "gcsweep_remove.unknown_stores_are_refused",
    ),
    "reserved": (
        "main.service_reserved_keeps_the_gc_command",
        "main.service_serve_reserved_names_have_no_repeats",
    ),
}


STAMP = r" --- \[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] "
STATE = re.compile(r"\[INFO \]" + STAMP +
                   r"Test #(\d+) (\w+\.\w+) changed state to (Running|Successful|Failed)\.")
PREAMBLE = (
    r"Starting test runner with 1 thread\.",
    r"The random seed sent to every test is: \d+\. Set with -define:ODIN_TEST_RANDOM_SEED=n\.",
    r"Memory tracking is enabled\. Tests will log their memory usage if there's an issue\.",
    r"< Final Mem/ Total Mem> <  Peak Mem> \(#Free/Alloc\) :: \[package.test_name\]",
)
INFO = re.compile(r"\[INFO \]" + STAMP + "(" + "|".join(PREAMBLE) + ")")
ASSERTION = re.compile(r"\[ERROR\]" + STAMP + r"\[([\w.]+):(\d+):(\w+)\(\)\] (.+)")
FINISHED = re.compile(r"Finished (\d+) (test|tests) in (?:\d+(?:\.\d+)?(?:ns|µs|ms|s|m|h))+\. (.+)")


def verdict(status, output, names, intended=None):
    want_failed = intended is not None
    if status != int(want_failed):
        raise Rejected("wrong test process exit")
    if not output.endswith("\n"):
        raise Rejected("incomplete capture")
    lines = output.splitlines()
    summaries = [(i, FINISHED.fullmatch(line)) for i, line in enumerate(lines) if line.startswith("Finished")]
    if len(summaries) != 1 or summaries[0][1] is None:
        raise Rejected("expected one canonical Finished record")
    end, summary = summaries[0]
    size = len(names)
    suffix = ("The test failed." if want_failed else
              "The test was successful." if size == 1 else "All tests were successful.")
    if (int(summary[1]), summary[2], summary[3]) != (size, "test" if size == 1 else "tests", suffix):
        raise Rejected("incorrect test summary")
    seen = set()
    ids = set()
    running = None
    diagnostics = []
    header = set()
    for line in lines[:end]:
        event = STATE.fullmatch(line)
        if event:
            ident, name, state = event.groups()
            if state == "Running":
                if running or name not in names or name in seen or ident in ids:
                    raise Rejected("unexpected running test")
                running = (ident, name)
                ids.add(ident)
            else:
                if running != (ident, name) or state != ("Failed" if want_failed else "Successful"):
                    raise Rejected("unexpected terminal test state")
                running = None
                seen.add(name)
            continue
        diagnostic = ASSERTION.fullmatch(line)
        if diagnostic and want_failed and running and diagnostic[3] == running[1].split(".")[1]:
            diagnostics.append((diagnostic[1], diagnostic[3], diagnostic[4]))
        elif line:
            info = INFO.fullmatch(line)
            if info is None or running or seen or info[1] in header:
                raise Rejected(f"unexpected runner output: {line}")
            header.add(info[1])
    if running or seen != set(names):
        raise Rejected("selected tests did not complete")
    tail = [line for line in lines[end+1:] if line]
    if want_failed:
        match = re.fullmatch(r" - (\w+\.\w+) +\t(.+)", tail[0]) if len(tail) == 1 else None
        if not match or match[1] != names[0] or match[2] not in [d[2] for d in diagnostics]:
            raise Rejected("incorrect failure list")
        if intended not in diagnostics:
            raise Rejected("missing intended assertion")
    elif tail:
        raise Rejected("extra output after successful verdict")


# Directory, declared package, and the membership-affecting define (if any).
PROFILES = {
    "pure": ("odin/gcsweep", "gcsweep", None),
    "reader": ("odin/gcsweep/local", "gcsweep_local", "GCSWEEP_FAULTS"),
    "native": ("odin/gcsweep/remove", "gcsweep_remove", "GCDELETE_FAULTS"),
    "reserved": ("odin/cmd/noko", "main", None),
}
RESERVED_FILE = "service_serve_test.odin"
IDENTIFIER = r"[^\W\d]\w*"
TOKEN = re.compile(
    r"""\s+|//[^\n]*|/\*|\*/|"(?:\\[^\n]|[^"\\\n])*"|'(?:\\[^\n]|[^'\\\n])*'|`[^`]*`|::|#\+|"""
    + IDENTIFIER + r"|\S"
)
OPEN = {"(": ")", "[": "]", "{": "}"}
COMMENT_BOUNDARY = re.compile(r"/\*|\*/")
TARGET_SUFFIXES = set("""
    darwin linux windows freebsd openbsd netbsd dragonfly haiku wasi js freestanding essense
    orca android ios serenity unix posix amd64 i386 arm32 arm64 wasm32 wasm64p32 riscv64
    ppc64 ppc64le loong64
""".split())


def _tokens(path, source):
    """Keep token boundaries and source lines while treating literals as opaque."""
    tokens = []
    line = 1
    at = 0
    while at < len(source):
        match = TOKEN.match(source, at)
        word = match[0]
        at = match.end()
        if word == "/*":
            start = at
            depth = 1
            while depth:
                boundary = COMMENT_BOUNDARY.search(source, at)
                if boundary is None:
                    raise Rejected(f"{path}:{line}: unterminated block comment")
                at = boundary.end()
                depth += 1 if boundary[0] == "/*" else -1
            line += source.count("\n", start, at)
            continue
        if word == "*/":
            raise Rejected(f"{path}:{line}: unmatched block comment closer")
        if word.startswith("//") or word.isspace():
            line += word.count("\n")
            continue
        if word[0] in "\"'`":
            if len(word) == 1:
                raise Rejected(f"{path}:{line}: unterminated literal")
            line += word.count("\n")
            word = "<literal>"
        tokens.append((word, line))
    return tokens


def _pairs(path, words, lines):
    stack = []
    pairs = {}
    for at, word in enumerate(words):
        if word in OPEN:
            stack.append(at)
        elif word in OPEN.values():
            if not stack or OPEN[words[stack[-1]]] != word:
                raise Rejected(f"{path}:{lines[at]}: unbalanced delimiters")
            pairs[stack.pop()] = at
    if stack:
        raise Rejected(f"{path}:{lines[stack[-1]]}: unbalanced delimiters")
    return pairs


def _check_selectors(path, words, lines, header, *, test):
    stem = path.stem.removesuffix("_test")
    parts = stem.split("_")
    suffix = parts[-1]
    if (path.name.startswith((".", "_")) or suffix in TARGET_SUFFIXES - {"darwin"}
            or (suffix == "darwin" and len(parts) > 1 and parts[-2] in TARGET_SUFFIXES)):
        raise Rejected(f"{path}: unsupported file target selector")
    tags = set()
    for at, word in enumerate(words):
        if word != "#+":
            continue
        end = at + 1
        while end < len(words) and lines[end] == lines[at]:
            end += 1
        tag = tuple(words[at + 1:end])
        if at >= header or tag in tags or tag not in (("test",), ("build", "darwin")):
            raise Rejected(f"{path}:{lines[at]}: unsupported file tag or build selector")
        tags.add(tag)
    if test and ("test",) not in tags:
        raise Rejected(f"{path}:{lines[header]}: missing #+test")
    if not test and ("test",) in tags:
        raise Rejected(f"{path}:{lines[header]}: unsupported FAULTS binding file selector")


def _starts_statement(words, lines, at):
    before = words[at - 1]
    return before in ("{", "}", ";") or (
        lines[at - 1] < lines[at]
        and before not in ("do", "else")
        and (before in (")", "]", "<literal>") or re.fullmatch(r"\w+", before) is not None)
    )


def _declarations(path, source, package, fault_key):
    tokens = _tokens(path, source)
    words = [word for word, _ in tokens]
    lines = [line for _, line in tokens]
    headers = [at for at, word in enumerate(words) if word == "package"]
    if len(headers) != 1:
        line = lines[headers[-1]] if headers else 1
        raise Rejected(f"{path}:{line}: missing or ambiguous package header")
    header = headers[0]
    if words[header + 1:header + 2] != [package] or lines[header] != lines[header + 1]:
        raise Rejected(f"{path}:{lines[header]}: expected package {package}")
    # Only header directives can precede the package declaration.
    for at in range(header):
        if words[at] != "#+" and (at == 0 or lines[at] != lines[at - 1]):
            raise Rejected(f"{path}:{lines[at]}: ambiguous package header")
    if ((header and lines[header - 1] == lines[header])
            or (header + 2 < len(words) and lines[header + 2] == lines[header])):
        raise Rejected(f"{path}:{lines[header]}: ambiguous package header")

    pairs = _pairs(path, words, lines)
    scopes = []
    attributes = set()
    declarations = []
    bindings = []
    for at, word in enumerate(words):
        if word in OPEN:
            scopes.append(at)
        elif word in OPEN.values():
            scopes.pop()
        elif word == "@":
            if words[at + 1:at + 2] != ["("]:
                raise Rejected(f"{path}:{lines[at]}: unsupported attribute")
            end = pairs[at + 1]
            attributes.add(end)
            if "test" not in words[at + 2:end]:
                continue
            where = f"{path}:{lines[at]}"
            if end != at + 3 or at - 1 in attributes or words[end + 1:end + 2] == ["@"]:
                raise Rejected(f"{where}: unsupported or stacked test attribute")
            if scopes:
                block = scopes[0]
                if (len(scopes) != 1 or not fault_key or block < 3
                        or words[block - 2:block + 1] != ["when", "FAULTS", "{"]
                        or not _starts_statement(words, lines, block - 2)
                        or words[pairs[block] + 1:pairs[block] + 2] == ["else"]):
                    raise Rejected(f"{where}: unsupported test scope")
            if at <= header or not _starts_statement(words, lines, at):
                raise Rejected(f"{where}: unsupported test scope")
            name = words[end + 1:end + 2]
            if (not name or not re.fullmatch(IDENTIFIER, name[0])
                    or words[end + 2:end + 13] != ["::", "proc", "(", "t", ":", "^", "testing", ".", "T", ")", "{"]):
                raise Rejected(f"{where}: expected a test procedure after @(test)")
            declarations.append((f"{package}.{name[0]}", where))
        elif fault_key and word == "FAULTS" and words[at + 1:at + 2] == ["::"]:
            binding = ["FAULTS", "::", "#", "config", "(", fault_key, ",", "false", ")"]
            after = at + len(binding)
            if (scopes or at <= header or at - 1 in attributes or not _starts_statement(words, lines, at)
                    or words[at:after] != binding
                    or (after < len(words) and lines[after] == lines[after - 1])):
                raise Rejected(f"{path}:{lines[at]}: expected FAULTS :: #config({fault_key}, false)")
            bindings.append(f"{path}:{lines[at]}")

    if declarations or bindings:
        _check_selectors(path, words, lines, header, test=bool(declarations))
    if bindings and declarations:
        raise Rejected(f"{bindings[0]}: unsupported FAULTS binding file selector")
    return declarations, bindings


def discover(root, profile, defines, *, required=REQUIRED, sources=None):
    """Freeze the Darwin test inventory from direct sources or an in-memory copy."""
    directory, package, fault_key = PROFILES[profile]
    if profile not in required:
        raise Rejected(f"{package}: missing required test names")
    minimum = required[profile]
    if (not isinstance(minimum, Sequence) or isinstance(minimum, (str, bytes)) or not minimum
            or any(not isinstance(name, str) or not re.fullmatch(rf"{package}\.{IDENTIFIER}", name)
                   for name in minimum)):
        raise Rejected(f"{package}: invalid required test names")
    if len(set(minimum)) != len(minimum):
        raise Rejected(f"{package}: repeated required test names")
    expected_defines = (f"-define:{fault_key}=true",) if fault_key else ()
    if tuple(defines) != expected_defines:
        raise Rejected(f"{package}: expected membership defines {expected_defines}, got {defines}")

    directory = root / directory
    try:
        if sources is None:
            paths = [directory / RESERVED_FILE] if profile == "reserved" else sorted(
                path for path in directory.iterdir() if path.suffix == ".odin" and not path.is_dir()
            )
            sources = {path.name: path.read_text(encoding="utf-8") for path in paths}
    except (OSError, UnicodeError) as error:
        raise Rejected(f"{directory}: cannot read Odin sources: {error}") from error

    seen = {}
    bindings = []
    for filename, source in sorted(sources.items()):
        path = directory / filename
        if path.parent != directory or path.suffix != ".odin":
            continue
        if profile == "reserved" and filename != RESERVED_FILE:
            continue
        declarations, found_bindings = _declarations(path, source, package, fault_key)
        bindings.extend(found_bindings)
        for name, where in declarations:
            if name in seen:
                raise Rejected(f"{where}: duplicate test declaration {name} (first at {seen[name]})")
            seen[name] = where

    if fault_key and len(bindings) != 1:
        raise Rejected(f"{directory}: expected one FAULTS binding, found {bindings}")
    if not seen:
        raise Rejected(f"{directory}: empty test inventory")
    missing = sorted(set(minimum) - seen.keys())
    if missing:
        raise Rejected(f"{directory}: missing required test names: {missing}")
    return tuple(minimum) if profile == "reserved" else tuple(sorted(seen))
