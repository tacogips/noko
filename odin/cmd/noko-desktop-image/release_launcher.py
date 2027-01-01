"""Private comparison of supplied delivery observations."""

from dataclasses import dataclass
import json


@dataclass(frozen=True, slots=True)
class DeliveryExpected:
    version: str
    minimum_build_number: int
    build_number: int
    build_pin: str
    bundle_pin: str
    tree_digest: str


DeliveryResult = tuple[int, bytes, bytes]

_MAX_U64_TEXT = "18446744073709551615"
_MAX_U64 = 18446744073709551615
_HEX = "0123456789abcdef"


def _valid_identifiers(text, *, prerelease):
    for part in text.split("."):
        if not part or not all(char == "-" or char.isalnum() for char in part):
            return False
        if prerelease and part.isdecimal() and len(part) > 1 and part[0] == "0":
            return False
    return True


def _valid_version(version):
    if not (1 <= len(version) <= 128 and version.isascii()):
        return False
    base, plus, metadata = version.partition("+")
    core, dash, prerelease = base.partition("-")
    parts = core.split(".")
    return (
        len(parts) == 3
        and all(
            1 <= len(part) <= 9
            and part.isdecimal()
            and (len(part) == 1 or part[0] != "0")
            for part in parts
        )
        and (not dash or _valid_identifiers(prerelease, prerelease=True))
        and (not plus or _valid_identifiers(metadata, prerelease=False))
    )


def _valid_hex(text, width):
    return (
        len(text) == width
        and all(char in _HEX for char in text)
        and text != "0" * width
    )


def _valid_pin(pin):
    return (
        len(pin) == 97
        and pin[32] == ":"
        and _valid_hex(pin[:32], 32)
        and _valid_hex(pin[33:], 64)
    )


def _valid_expected(expected):
    if type(expected) is not DeliveryExpected:
        return False
    try:
        version = expected.version
        floor = expected.minimum_build_number
        number = expected.build_number
        build_pin = expected.build_pin
        bundle_pin = expected.bundle_pin
        tree = expected.tree_digest
    except AttributeError:
        return False
    return (
        type(floor) is int
        and type(number) is int
        and all(type(value) is str for value in (version, build_pin, bundle_pin, tree))
        and 1 <= floor <= number <= _MAX_U64
        and _valid_version(version)
        and _valid_pin(build_pin)
        and _valid_pin(bundle_pin)
        and _valid_hex(tree, 64)
    )


def _clean_result(result):
    if type(result) is not tuple or len(result) != 3:
        return False
    code, stdout, stderr = result
    return (
        type(code) is int and code == 0
        and type(stdout) is bytes and 2 <= len(stdout) <= 262144
        and type(stderr) is bytes and len(stderr) == 0
    )


def _unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError("duplicate delivery key")
        obj[key] = value
    return obj


def _json_integer(token):
    if token == "0":
        return 0
    if (
        not 1 <= len(token) <= len(_MAX_U64_TEXT)
        or token[0] not in "123456789"
        or not (token.isascii() and token.isdecimal())
        or (len(token) == len(_MAX_U64_TEXT) and token > _MAX_U64_TEXT)
    ):
        raise ValueError("invalid delivery integer")
    return int(token)


def _reject_number(_token):
    raise ValueError("invalid delivery number")


def _matches(actual, expected):
    if type(actual) is not type(expected):
        return False
    if type(expected) is dict:
        return actual.keys() == expected.keys() and all(
            _matches(actual[key], value) for key, value in expected.items()
        )
    return actual == expected


def _body_matches(stdout, expected, verb, phase, build_pin, bundle_pin, tree_digest):
    if not stdout.startswith(b"{") or not stdout.endswith(b"}\n"):
        return False
    if b"\r" in stdout or stdout.find(b"\n") != len(stdout) - 1:
        return False
    try:
        actual = json.loads(
            stdout[:-1].decode("utf-8", errors="strict"),
            object_pairs_hook=_unique_object,
            parse_int=_json_integer,
            parse_float=_reject_number,
            parse_constant=_reject_number,
        )
    except (ValueError, RecursionError):
        return False
    return _matches(actual, {
        "verb": verb,
        "status": "ok",
        "version": expected.version,
        "build_number": expected.build_number,
        "sequence": 0,
        "build_pin": build_pin,
        "bundle_pin": bundle_pin,
        "current": "",
        "previous": "",
        "state": "",
        "tree_digest": tree_digest,
        "phase": phase,
        "transaction": "",
        "review": "",
        "provisioning": "unprovisioned",
        "decision": "Allow",
        "primary": "None",
        "cleanup": "None",
        "passkeys_available": False,
        "recovery_required": False,
        "remaining": [],
        "changes": None,
        "plan": {"artifact": "", "entitlements": "", "cask": "", "actions": []},
    })


def delivery_outputs_match(
    expected: DeliveryExpected,
    *,
    build: DeliveryResult,
    stage: DeliveryResult,
    inspect: DeliveryResult,
) -> bool:
    """Compare the three observations to independent expectations for this call."""
    if not _valid_expected(expected) or not all(
        _clean_result(result) for result in (build, stage, inspect)
    ):
        return False
    return (
        _body_matches(build[1], expected, "build", "Committed", expected.build_pin, "", "")
        and _body_matches(
            stage[1], expected, "stage", "Committed",
            "", expected.bundle_pin, expected.tree_digest,
        )
        and _body_matches(
            inspect[1], expected, "inspect", "Unchanged",
            "", expected.bundle_pin, expected.tree_digest,
        )
    )
