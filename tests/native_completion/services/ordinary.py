"""Exact offline exporter fixture verdict and native service plan preflight."""

from collections import Counter
from hashlib import file_digest
import os
from pathlib import Path
import re
import stat
import sys
import unittest

EXPORT_METHODS = (
    "test_odinpins_and_literals",
    "test_darwin_arm64_file_selection",
    "test_only_compiler_intrinsics_can_be_documentation_only",
    "test_stage_keeps_original_valgrind_files_in_toolchain",
    "test_stage_refuses_changed_valgrind_membership",
    "test_stage_refuses_changed_valgrind_declaration_or_constraint",
    "test_stage_refuses_inactive_lookalikes",
    "test_copy_verifies_blob_and_materializes_regular_file",
    "test_sdk_aliases_and_transitive_install_names",
    "test_stage_sdk_copies_implicit_library_aliases_and_canonical_stub",
    "test_stage_sdk_refuses_missing_implicit_math_stub",
    "test_wrong_head_and_soko_gitlink_close_preflight",
    "test_emaki_gekko_uses_pinned_sources_without_copying_aliases",
    "test_child_requires_reviewed_pins_and_absolute_argv",
    "test_child_sandbox_and_existing_delivery_gate",
    "test_handoff_fails_before_launch_when_snapshot_pin_differs",
    "test_pinned_version_byte_grammar",
    "test_version_echo_requires_the_exact_absolute_executable_bytes",
    "test_handoff_probes_the_pinned_compiler_and_launches_for_each_nightly_version",
    "test_handoff_accepts_the_sandboxed_compiler_argument_as_version_prefix",
    "test_handoff_rejects_unbound_or_malformed_version_echoes",
    "test_handoff_rejects_an_echo_from_an_identical_compiler_in_another_staged_root",
    "test_handoff_rejects_changed_compiler_bytes_before_same_version_can_be_probed",
    "test_handoff_observes_without_a_version_probe_or_delivery_child",
    "test_handoff_refuses_failed_noisy_or_malformed_version_probes",
    "test_arm64_probe_refuses_wrong_slice",
)

PACKAGE_TEST_COUNTS = {
    "odin/quotaquery/consumer": 10,
    "odin/quotaquery/local/consumer": 10,
    "odin/cmd/noko/subscriptionargs/consumer": 2,
    "odin/cmd/noko": 4,
    "odin/webcli": 4,
    "odin/desktopdelivery": 6,
    "odin/desktopdelivery/local": 7,
    "tests/desktop_delivery/core": 9,
    "tests/desktop_delivery/dry": 4,
    "tests/desktop_delivery/install": 1,
}
DELIVERYLOCAL_TESTS = {
    "deliverylocal.provenance_observation_refuses_inconsistent_or_extra_metadata",
    "deliverylocal.install_record_metadata_is_canonical_and_legacy_implies_absence",
    "deliverylocal.pinned_compiler_version_matches_exact_bytes",
    "deliverylocal.compiler_version_echo_requires_exact_absolute_executable_bytes",
    "deliverylocal.build_gates_roles_on_captured_compiler_version",
    "deliverylocal.build_accepts_quoted_compiler_echo_from_a_spaced_path",
    "deliverylocal.build_refuses_spoofed_or_malformed_compiler_echoes_before_roles",
}


class ExactResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.successes = Counter()

    def addSuccess(self, test):
        super().addSuccess(test)
        self.successes[test.id()] += 1


def export_fixtures(case):
    suite = unittest.TestLoader().loadTestsFromTestCase(case)
    prefix = f"{case.__module__}.ExportTests."
    expected = Counter(prefix + method for method in EXPORT_METHODS)
    found = Counter(test.id() for test in suite)
    if found != expected:
        raise ValueError(f"ExportTests membership changed; missing {list((expected - found).elements())}, "
                         f"unexpected {list((found - expected).elements())}")
    result = unittest.TextTestRunner(verbosity=2, resultclass=ExactResult).run(suite)
    if (not result.wasSuccessful() or result.testsRun != len(expected)
            or result.skipped or result.expectedFailures or result.unexpectedSuccesses
            or result.successes != expected):
        raise ValueError(f"expected all {len(expected)} named ExportTests to succeed")
    print(f"Matched all {len(expected)} named offline exporter fixtures.")


def validate_plan():
    path = Path(__file__).with_name("odin-tests.txt")
    plan = path.read_text(encoding="ascii")
    if not plan.endswith("\n"):
        raise ValueError("incomplete odin-tests.txt")
    packages = {}
    for line in plan.splitlines():
        package, count, selection = line.split()
        names = selection.split(",")
        if (package in packages or count != str(PACKAGE_TEST_COUNTS.get(package))
                or len(set(names)) != len(names) or len(names) != int(count)
                or not all(re.fullmatch(r"\w+\.\w+", name, re.ASCII) for name in names)
                or (package == "odin/desktopdelivery/local" and set(names) != DELIVERYLOCAL_TESTS)):
            raise ValueError(f"invalid selection for {package}")
        packages[package] = int(count)
    if packages != PACKAGE_TEST_COUNTS:
        raise ValueError("odin-tests.txt is missing required packages")


def binary_identity(path, *, seal=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as binary:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1
                or not info.st_mode & stat.S_IXUSR or not info.st_size):
            raise ValueError(f"invalid private build output {path}")
        if seal:
            os.fchmod(fd, 0o500)
            info = os.fstat(fd)
        digest = file_digest(binary, "sha256").hexdigest()
        final = path.lstat()
        identity = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
        if (identity != (final.st_dev, final.st_ino, final.st_size, final.st_mtime_ns, final.st_ctime_ns)
                or stat.S_IMODE(final.st_mode) != 0o500):
            raise ValueError(f"build output changed while checked: {path}")
    return f"{identity} {digest}\n"


def main(argv):
    if not __debug__:
        raise ValueError("ordinary service controls require assertions")
    if argv == ["plan"]:
        validate_plan()
    elif argv == ["export-fixtures"]:
        # -I excludes the script directory. Only this checked-in sibling is needed.
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from test_export import ExportTests
        export_fixtures(ExportTests)
    elif len(argv) == 3 and argv[0] in ("seal", "verify"):
        binary, receipt = map(Path, argv[1:])
        if argv[0] == "seal":
            identity = binary_identity(binary, seal=True)
            with receipt.open("x", encoding="ascii") as record:
                record.write(identity)
        elif receipt.read_text(encoding="ascii") != binary_identity(binary):
            raise ValueError(f"build output no longer matches its receipt: {binary}")
    else:
        raise ValueError("usage: ordinary.py plan | export-fixtures | seal/verify BINARY RECEIPT")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError) as error:
        raise SystemExit(str(error))
