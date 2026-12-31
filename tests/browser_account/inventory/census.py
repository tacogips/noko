"""Offline comparison of the reviewed synthetic inventories.

The coordinate and offer transcriptions come from join-plan.md and
census-plan.md. Blob digests establish literal preservation only.
The incomplete independent comparison cannot publish an Open result.
"""

from collections import Counter
from collections.abc import Mapping
from dataclasses import dataclass, fields, is_dataclass, replace
import hashlib
import json
import re


@dataclass(frozen=True, slots=True)
class Version:
    path: str
    revision: str


@dataclass(frozen=True, slots=True)
class Site:
    version: Version
    path: str


@dataclass(frozen=True, slots=True)
class _TimingToken:
    ascii: bytes


@dataclass(frozen=True, slots=True)
class _Timing:
    site: Site
    token: _TimingToken


@dataclass(frozen=True, slots=True)
class _Directed:
    tree: dict
    history: tuple[_Timing, ...]


@dataclass(frozen=True, slots=True)
class _Layout:
    tree: dict
    history: tuple[_Timing, ...]


@dataclass(frozen=True, slots=True)
class _Count:
    value: int


@dataclass(frozen=True, slots=True)
class _BaselineOpen:
    pass


_Dispatch = tuple[tuple[str, _Count | _BaselineOpen], ...]


@dataclass(frozen=True, slots=True)
class Span:
    version: Version
    first: int
    last: int


@dataclass(frozen=True, slots=True)
class Use:
    root: str
    path: tuple[str, ...]


@dataclass(frozen=True, slots=True)
class Invalid:
    rule: str
    family: str | None = None
    census: int | None = None
    use: Use | None = None
    position: int | None = None
    field: str | None = None


@dataclass(frozen=True, slots=True)
class Case:
    id: str
    census: int
    join: str | int


@dataclass(frozen=True, slots=True)
class Local:
    case: Case
    position: int
    occurrence: int
    actor: str
    cut: str
    pointer: Site


@dataclass(frozen=True, slots=True)
class GapAt:
    use: Use
    at: Site
    position: int | None
    kind: str
    obligation: str
    clause: Span
    related: tuple[Site, ...] = ()


@dataclass(frozen=True, slots=True)
class Offer:
    use: Use
    local: Local
    cut_ref: Site
    arrival: int
    release: int
    input: Site
    fault: Site
    offered: str
    expectation: Site
    tuple_site: Site
    obligations: tuple[GapAt, ...]


@dataclass(frozen=True, slots=True)
class Segment:
    use: Use
    case: Case
    parent: str | None
    setup: tuple[Site, ...]
    before: Site
    steps: tuple[Offer, ...]
    after: Site
    cleanup: tuple[Site, ...]
    followup: tuple[Site, ...]
    deficits: tuple[Site, ...]
    gaps: tuple[GapAt, ...]


@dataclass(frozen=True, slots=True)
class World:
    root: Case
    segments: tuple[Segment, ...]


@dataclass(frozen=True, slots=True)
class Chronology:
    use: Use
    authority: Span
    previous_after: Site
    next_before: Site
    next_after: Site


class _Mismatch(Exception):
    def __init__(self, diagnostic):
        self.diagnostic = diagnostic


def _need(condition, rule, family=None, census=None, *, use=None, position=None, field=None):
    if not condition:
        raise _Mismatch(Invalid(rule, family, census, use, position, field))


def _same(actual, expected):
    if type(actual) is not type(expected):
        return False
    if type(expected) is list:
        return len(actual) == len(expected) and all(map(_same, actual, expected))
    if type(expected) is dict:
        return actual.keys() == expected.keys() and all(
            _same(actual[key], value) for key, value in expected.items()
        )
    return actual == expected


def _object(pairs):
    obj = {}
    for key, value in pairs:
        _need(key not in obj, "duplicateKey")
        obj[key] = value
    return obj


def _invalid_number(_):
    raise _Mismatch(Invalid("number"))


def _integer(text):
    _need(text != "-0" and len(text) <= 20, "number")
    value = int(text)
    _need(-(1 << 63) <= value < 1 << 64, "number")
    return value


def _decode(raw):
    return _decode_object(raw, _invalid_number)


def _decode_object(raw, parse_float):
    _need(not raw.startswith(b"\xef\xbb\xbf"), "encoding")
    try:
        value = json.loads(raw.decode("utf-8"), object_pairs_hook=_object,
                           parse_float=parse_float, parse_constant=_invalid_number,
                           parse_int=_integer)
    except (UnicodeError, ValueError, RecursionError):
        raise _Mismatch(Invalid("encoding")) from None
    _need(type(value) is dict, "object")
    return value


_INVENTORY = "tests/browser_account/inventory/"
_ASSEMBLY = "a3743d4264d65d1bdaa0aceb4a611fb6aadc4845"
_JOIN_PLAN = "7c352aa5bfba89abb93ad3da3be8ca7808ece2ed"
_FIRST_LEDGER = "356139ad0b34d6d576c69df296697aaa40feac07"
_DESIGN = "9c8f5f00006f7e464a7f445791f8ed70de4cbead"
_MODEL_CONTRACT = "20ef07e9ccac74de82dfcdc6e65d9644f60dfafc"
_EXTERNAL = "5d98f8db15e485a00d0f931cb54e6be8167022d0"
_DIRECTED = "1ec4e094a202a0b5905b5387f5df1088056732b1"
_MODELS = "67743bcffc47b660cb89defb8fb480fa2938030e"
_CASES = Version(_INVENTORY + "cases.json", _ASSEMBLY)
_JOINS = Version(_INVENTORY + "joins.json", _FIRST_LEDGER)
_PLAN = Version(_INVENTORY + "join-plan.md", _JOIN_PLAN)
_CENSUS_PLAN = Version(_INVENTORY + "census-plan.md", _DESIGN)
_CENSUS_ADDENDUM = Version(_CENSUS_PLAN.path, "bd99f896c446eb87dfe5f7af5c7b122e8dfb5367")
_ADVERSARIAL = Version(_INVENTORY + "adversarial.json", _DIRECTED)
_MODEL_LAYOUT = Version(_INVENTORY + "models.json", "754fd57cd8c028a9769308f3c1349f7dd767082f")

# Ordered separately from the ledger candidate. Digests are literal
# preservation pins. Accurate line bounds alone do not establish authority.
_M = "docs/migration/browser-ceremony-models.md"
_SSN = "docs/migration/browser-account-session.md"
_R = "tests/browser_account/proofs/binding/remaining.md"
_M_HASH = "3052fed65939c39aa8a612f9c4a3ffb7f1d2c0153c24f7be7ccbfbc9fea1fdfa"
_SSN_HASH = "30e5e3c53073290479468a824ac088fb637aa04808f46cba8db4c7cb2c10a375"
_R_HASH = "27736f2943e117d5d513c7c75c426d69a8edb847c7579c8258e2810c27b6bc74"
_SOURCE_PINS = (
    (_PLAN, 31888, "3e27e3c9d9bb8a8a5bceb92e07692325b1e11d523f0c3895aa0e5708f9f15647"),
    (Version(_INVENTORY + "external-cases.md", _EXTERNAL), 32209, "4b350bed30cfc85a0702f3e06b1250246d6c8a852f8b91d92a171bf47aec6a10"),
    (Version(_INVENTORY + "cases-assembly.md", _ASSEMBLY), 3436, "1b3b8b84693af7f299cac398872f39d4a50ea753c3c0d4057a82ca70a9375479"),
    (_CASES, 62323604, "0f7cace884c548e18e74a52c4079fe81e35804973211cabc7a93ef8d6241fde7"),
    (Version(_INVENTORY + "ceremony-coverage.md", _ASSEMBLY), 4231, "203b39d44bd9db7be34fc62e14c4973af90e2746d8606875bcdcb0b93ea9b4bd"),
    (Version(_INVENTORY + "head-coverage.md", _ASSEMBLY), 6542, "cb55a5e6abbcf2cb3e7a1e20a1446d189245784ea4090dcb9fc19c7aadd05575"),
    (Version(_INVENTORY + "publication-coverage.md", _ASSEMBLY), 7904, "2a612ef19ce41ac610afbc330bc6167641b4ec3f9352d64ab26a7ceafadbedcd"),
    (Version(_INVENTORY + "custody-coverage.md", _ASSEMBLY), 6816, "a336ceb948927f1c09655660e2063a3f81b964cef69eb38c8218d1a315d20e73"),
    (Version(_INVENTORY + "installed-coverage.md", _ASSEMBLY), 6167, "48968c7f511492f30c0fc68be14bd1b7e0764c163f6766433019af522b73aed1"),
    (Version(_M, _MODEL_CONTRACT), 53827, _M_HASH),
    (Version(_SSN, _MODEL_CONTRACT), 54568, _SSN_HASH),
    (Version(_R, "28a7aa87208671009ec8409b1861b78dec0a3087"), 17358, "b1cd1ab9301415521874738aa7950541cb0c3e6b336f66740c7ef2ff0d22e5d9"),
    (Version(_R, _MODEL_CONTRACT), 16231, _R_HASH),
    (Version("docs/migration/noko-legacy-web-auth-accounts.md", _MODEL_CONTRACT), 23071, "57224e067388fe51e9066f41d6bbd283d221b555a5ea2c648492231bbbf95e84"),
    (Version(_M, "134dd9db8a4475312fec6e4c3741eff6343e95bf"), 53827, _M_HASH),
    (Version(_R, "89e3cfd090c715e60a495d0e67a61cd11593f548"), 16231, _R_HASH),
    (Version(_SSN, "d0667b12f6e8c1de6444e03f3dbf3f9f9fbb42b5"), 54568, _SSN_HASH),
    (Version(_M, _EXTERNAL), 53827, _M_HASH),
    (Version(_R, _EXTERNAL), 16231, _R_HASH),
    (Version(_SSN, _EXTERNAL), 54568, _SSN_HASH),
    (_MODEL_LAYOUT, 230146, "8c314c0c385a1b0d509c0b98573f8e8dc61be13cf4fbcc3f5d75585ffa386f89"),
    (_ADVERSARIAL, 863949, "077845d3cf7d7b6182115d3f67b7957b4c9d99947131b7250973c15da405a0b2"),
    (Version(_INVENTORY + "selector-witnesses.md", _DIRECTED), 16648, "ec8a9eb3b9ff55f2f1db89a796bd60a3d06e8ddbf002483112789b43ffa5b18b"),
    (Version(_INVENTORY + "view-witnesses.md", _DIRECTED), 15650, "71591a4b705168fd09f7cb698d218777c626b7576202300cb6d7ee73b29c489e"),
    (Version(_INVENTORY + "binding-witnesses.md", "f8675518f2bc272bb87e70d775973a7c18b7901f"), 23300, "75d8ecb89977cfbf40871ed872ed4cbc72ee9eaa4beb7e9d3c2a9604fbe8bebb"),
    (Version(_INVENTORY + "handoff-witnesses.md", _DIRECTED), 14095, "a8f8e3ed511e58120bebb4b8596f345b33532b5ca2d65b0409272aedc9f907ad"),
    (Version(_INVENTORY + "publication-witnesses.md", _DIRECTED), 15230, "edbb1aa05e9228c91bac58257887ef171fc8bc5288479db6bf05774fdc4aff95"),
    (Version("odin/localweb/account_selector.qnt", _MODELS), 53743, "11fade1551c2ab6374012b7998bc028163be8891bab80c459960ec6a851a2846"),
    (Version("odin/localweb/account_predicates.qnt", _MODELS), 919, "8c1a2f894dc0a32a9a78c837d702b9060af1fec292398e6e6b76f3d12c33f6fa"),
    (Version("odin/localweb/account_view.qnt", _MODELS), 32121, "e4240a53e26c8d516836bfb44d4955f010dd9564888673a37594dea6ac503809"),
    (Version("odin/webauth/account_binding.qnt", _MODELS), 69356, "6cb7a4d89a15a09b356968b693e62fc6e24b0e3999e49d83f5497206d51ebba9"),
    (Version("odin/webauth/account_handoff.qnt", _MODELS), 34528, "54b49834601884d388c5662c7d697e8d6d8e5151b342c7fb40f638f841677378"),
    (Version("odin/webauth/account_publication.qnt", _MODELS), 47760, "dcd7071918bbb04eb4ef79cbbb087bf20ffcc662d88aae16caeb1479ba4538bc"),
)
_PINS = _SOURCE_PINS + (
    (_JOINS, 92909, "ac05ad07ab09698ba138bc39db330a97387930eff76329b9bacffc37c5a02c05"),
    (_CENSUS_ADDENDUM, 41306, "19d9fec206943c861d1582c51176ac65ab8b13551871adb134a4f1b702676db0"),
)

# Historical timing sites from the reviewed addendum. String path components
# name object members, while integer components name array positions.
_DIRECTED_REFUTATIONS = (
    (("B", "pairs"), ("historicalRefutation", "seconds"), (
        "repeatCeremony 3.36 doubleRedeem 2.975 equalDeadline 2.862 "
        "equalInvitation 2.792 changedSubject 2.805 staleCount 2.75 "
        "cookieReentry 2.724 registerLogin 2.731 reuseSlot 2.713 "
        "wrapSlot 2.729 evictLive 2.728 reviveLogout 3.383"
    )),
    (("S", "pairs"), ("historicalRefutation", "seconds"), (
        "numericAlias 2.467 unelected 2.393 foreignOrigin 2.475 "
        "fetchBypass 2.406 ambiguousCookie 2.417 deviceNull 2.414 "
        "readFallback 2.423 lostRestore 2.655"
    )),
    (("V", "pairs"), ("historicalRefutation", "elapsedSeconds"), (
        "skipScrub 2.574 autoPrompt 2.367 badLists 2.365 "
        "missingHandle 2.204 omitTicket 2.141 lateSuccess 1.985 "
        "retainRevoked 1.972 partialRender 2.003 statusAdopt 1.977"
    )),
    (("H", "observations", "refutations"), ("elapsedSeconds",), (
        "afterReturn 2.114 staleGeneration 2.446 doubleLoan 2.169 "
        "prematureClose 2.19 earlyFree 2.683 skipLogout 2.215"
    )),
    (("P", "mutations"), ("historicalRefutation", "elapsedSeconds"), (
        "invertLocks 2.806 skipFence 2.451 staleImage 2.451 "
        "retiredSend 3.09 resumeRevoked 2.5 pendingLoss 2.352 "
        "resetAge 2.365 earlyNext 2.324 failedRelease 2.313 "
        "orphanAbort 2.316 wrongDelete 2.355"
    )),
)
_DIRECTED_STEPS = (
    ("B", "1.806 3.136 1.852 2.279 - 10.092", "180.885"),
    ("S", "1.457 2.412 1.574 1.819 - 6.85", "98.321"),
    ("V", "1.355 2.086 1.485 1.667 - 4.545", "34.623"),
    ("H", "1.52 2.042 1.313 1.485 1.528 6.236", "38.483"),
    ("P", "1.574 2.692 1.571 1.872 - 4.894", "111.673"),
)
_LAYOUT_TIMINGS = {("models", 2, "historicalReferences", "verificationElapsedSeconds"): b"180.885"}


def _directed_timing_sites():
    expected = {}
    for prefix, suffix, text in _DIRECTED_REFUTATIONS:
        words = text.split()
        for name, token in zip(words[::2], words[1::2], strict=True):
            expected[(*prefix, name, *suffix)] = token.encode("ascii")
    steps = "check nominal disabled mutant prefix sim".split()
    for model, tokens, last in _DIRECTED_STEPS:
        for step, token in zip(steps, tokens.split(), strict=True):
            if token != "-":
                expected[model, "observations", "steps", step, "elapsedSeconds"] = token.encode("ascii")
        parent, member = (
            ("historicalVeil", "duration") if model == "P" else ("originalVeil", "elapsedSeconds")
        )
        expected[model, "observations", parent, member] = last.encode("ascii")
    _need(len(expected) == 77, "number")
    return expected


def _decode_timing(raw, version, expected):
    tree = _decode_object(raw, lambda text: _TimingToken(text.encode("ascii")))
    history = []

    def walk(node, path):
        if type(node) is _TimingToken:
            _need(expected.get(path) == node.ascii, "number")
            pointer = "".join("/" + str(part).replace("~", "~0").replace("/", "~1") for part in path)
            history.append(_Timing(Site(version, pointer), node))
        elif type(node) is dict:
            for key, child in node.items():
                walk(child, (*path, key))
        elif type(node) is list:
            for index, child in enumerate(node):
                walk(child, (*path, index))

    walk(tree, ())
    # The JSON decoder rejects duplicate keys and each typed path is visited once.
    _need(len(history) == len(expected), "number")
    return tree, tuple(history)


def _decode_directed(raw):
    tree, history = _decode_timing(raw, _ADVERSARIAL, _directed_timing_sites())
    veil = _pointer(tree, "/P/observations/historicalVeil")
    _need(type(veil) is dict and _same(veil.get("seconds"), 180), "number")
    return _Directed(tree, history)


def _decode_layout(raw):
    tree, history = _decode_timing(raw, _MODEL_LAYOUT, _LAYOUT_TIMINGS)
    models = tree["models"]
    model = models[2]
    references = model["historicalReferences"]
    # The matched typed path already requires the array and enclosing objects.
    _need(_same(model.get("key"), "B")
          and "recordedStateCount" in references and references["recordedStateCount"] is None
          and _same(references.get("recordedExit"), 1)
          and _same(references.get("recordedVerdict"), "no verdict"), "layoutHistory")
    return _Layout(tree, history)


# Assembly section order, row counts, authoring revisions and hashes.
_FAMILIES = (
    ("ceremony_matrix", 1476, "ddd2e549d47040a7c18e8c47094105449eae0114",
     "2e6a2c9f6bea8bc7da67933f2915eb8cccc2365359b6f9c449ac620185e20222",
     "40063112c087a55a9afa3a50380257c4df4939533e8063214d899a7966e504fe"),
    ("custody_matrix", 4331, "e226f0d55dd8c0e38c703385c6ef8cc8bd861881",
     "0c1c51ac00c05b09644a1beacddc1d3eb02a219f19eafa55904c7ef9afe4dc08",
     "43aa0a47d1a3566b5d2f21c705893db744a66b9a5f2dccd6187007a0a618e4b1"),
    ("head_matrix", 4462, "c3de3c9babfaa2dd1116a2885e5f1883edfca371",
     "a92d9f85218c2e7ec388ba0f305df6565577b51a9e7f9c5c7f544f1ef2bdbea5",
     "e167a1026623a013b91040d16d932f39a51706d013163417fc8f34e5bfd4d9ca"),
    ("installed_matrix", 850, "751431dc2a343c3a1b1400f2315e6ba6b330dbd5",
     "e8014433381bb93eb78c800b95ea498573f2b532d2cc855b17575bce810d58a5",
     "f861fdc633969320fb10811f60df3d069398ed04b334125d8e64cfa379ef3d7d"),
    ("publication_matrix", 49094, "e18038b6832cc309344467714d667e224fc96f71",
     "190724c87de6ffe89f525878850709ed173a4382e2944173acae4f67de18a935",
     "d72daa9f661b6c6dafa4d056f365060b0271f632f90161b4d0df90f02e88d39e"),
)
_CEREMONY, _CUSTODY, _HEAD, _INSTALLED, _PUBLICATION = (row[0] for row in _FAMILIES)
_CASE_COLUMNS = "id refs fixture setup route factors steps before after cleanup followup links".split()
_STEP_COLUMNS = (
    "actor cut arrivalOrdinal releaseOrdinal inputRef faultLabel faultOccurrence offered expectationRef"
).split()
_ENCODER = json.JSONEncoder(ensure_ascii=True, sort_keys=True, separators=(",", ":"),
                            allow_nan=False)
_ATOM = re.compile(r"[A-Za-z0-9_]+")
_INDEX = re.compile(r"0|[1-9][0-9]{0,9}")
_REVISION = re.compile(r"[0-9a-f]{40}")
_SHA256 = re.compile(r"[0-9a-f]{64}")


def _validate_pin_format():
    for position, (version, _, digest) in enumerate(_PINS):
        _need(type(version.revision) is str and _REVISION.fullmatch(version.revision),
              "pinFormat", position=position, field="revision")
        _need(type(digest) is str and _SHA256.fullmatch(digest),
              "pinFormat", position=position, field="sha256")
    for family, _, revision, section_digest, ids_digest in _FAMILIES:
        _need(type(revision) is str and _REVISION.fullmatch(revision),
              "pinFormat", family, field="revision")
        for field, digest in (("sectionSha256", section_digest), ("orderedIdsSha256", ids_digest)):
            _need(type(digest) is str and _SHA256.fullmatch(digest), "pinFormat", family, field=field)
    _need(type(_CENSUS_PLAN.revision) is str and _REVISION.fullmatch(_CENSUS_PLAN.revision),
          "pinFormat", field="censusPlanRevision")


def _read_pins(blobs):
    _need(isinstance(blobs, Mapping), "blobMap")
    _validate_pin_format()
    _need(len(blobs) == len(_PINS), "blobMembership")
    raw = {}
    digests = {}
    for position, (version, size, digest) in enumerate(_PINS):
        _need(version in blobs, "missingBlob", position=position)
        data = blobs[version]
        _need(type(data) is bytes and len(data) == size, "blobSize", position=position)
        # A path can refer to identical bytes at distinct reviewed revisions.
        previous = digests.get(digest)
        if previous is None:
            _need(hashlib.sha256(data).hexdigest() == digest, "blobDigest", position=position)
            digests[digest] = data
        else:
            _need(data == previous, "blobDigest", position=position)
        raw[version] = data
    return raw


class _Canonical:
    def __init__(self, raw):
        self.raw = raw
        self.offset = 0

    def take(self, fragment):
        end = self.offset + len(fragment)
        _need(self.raw.startswith(fragment, self.offset), "canonicalBytes")
        self.offset = end

    def finish(self):
        self.take(b"\n")
        _need(self.offset == len(self.raw), "canonicalBytes")


def _canonical_cases(value, raw):
    _need(tuple(value) == tuple(spec[0] for spec in _FAMILIES), "families")
    comparison = _Canonical(raw)
    comparison.take(b"{")
    for position, (family, _, _, digest, _) in enumerate(_FAMILIES):
        if position:
            comparison.take(b",")
        start = (_ENCODER.encode(family) + ":").encode("ascii")
        section_hash = hashlib.sha256(b"{" + start)
        comparison.take(start)
        for piece in _ENCODER.iterencode(value[family]):
            fragment = piece.encode("ascii")
            comparison.take(fragment)
            section_hash.update(fragment)
        section_hash.update(b"}\n")
        _need(section_hash.hexdigest() == digest, "sectionDigest", family)
    comparison.take(b"}")
    comparison.finish()


def _canonical_ledger(value, raw):
    comparison = _Canonical(raw)
    for piece in _ENCODER.iterencode(value):
        comparison.take(piece.encode("ascii"))
    comparison.finish()


def _at(rows, index, rule, family=None, census=None, *, field=None, use=None):
    _need(type(rows) is list and type(index) is int and 0 <= index < len(rows),
          rule, family, census, field=field, use=use)
    return rows[index]


def _pointer(root, pointer):
    """Resolve one RFC6901 pointer after selecting the pinned source."""
    _need(type(pointer) is str and (pointer == "" or pointer.startswith("/")), "pointer")
    if pointer == "":
        return root
    for token in pointer[1:].split("/"):
        _need(re.search(r"~(?![01])", token) is None, "pointerEscape")
        key = token.replace("~1", "/").replace("~0", "~")
        if type(root) is list:
            _need(_INDEX.fullmatch(key) is not None, "pointerIndex")
            root = _at(root, int(key), "pointerIndex")
        else:
            _need(type(root) is dict and key in root, "pointerKey")
            root = root[key]
    return root


def _publication_rows(section):
    shards = section["cases"]
    joins = section["joins"]
    tables = section["tables"]
    axes = section["axes"]
    index = []
    link_ids = set()
    _need(type(joins) is list and len(joins) == 49094, "publicationLinks", _PUBLICATION)
    for route, events in shards.items():
        for event, rows in events.items():
            if event in axes["operationPlans"]:
                _need(route in axes["operationPlans"][event], "publicationShard", _PUBLICATION)
                steps = tables["operationSteps"]
                expectations = tables["operationExpectations"]
            else:
                if event in axes["events"]:
                    allowed = route in axes["events"][event][1]
                elif event.startswith("absence-"):
                    allowed = route in ("signedOut", "logoutAck") and event in (
                        "absence-clean", "absence-deadlineEqual", "absence-ownerLoss",
                        "absence-releaseFailure",
                    )
                else:
                    allowed = route in _ROUTE and re.fullmatch(
                        r"receipt-(?:cancelled|delayed|lost|truncated|validated)-(?:clean|releaseFailure)",
                        event,
                    ) is not None
                _need(allowed, "publicationShard", _PUBLICATION)
                steps = tables["steps"]
                expectations = section["expectations"]
            for physical, row in enumerate(rows):
                _need(type(row) is list and len(row) == len(_CASE_COLUMNS),
                      "rowColumns", _PUBLICATION, physical)
                case_id = row[0]
                _need(type(case_id) is str, "rowId", _PUBLICATION, physical)
                prefix, *encoded = case_id.split("/")
                _need(prefix == _PUBLICATION and len(encoded) >= 3
                      and all(_ATOM.fullmatch(atom) for atom in encoded),
                      "publicationCoordinate", _PUBLICATION, physical)
                coord = tuple(atom.replace("_", "-") for atom in encoded)
                _need(coord[:2] == (route, event), "publicationShard", _PUBLICATION, physical)
                link = row[11]
                record = _at(joins, link, "publicationLink", _PUBLICATION, physical)
                _need(link not in link_ids and _same(record["setupRef"], row[3])
                      and _same(record["stepRef"], row[6]), "publicationLink",
                      _PUBLICATION, physical)
                link_ids.add(link)
                step = _at(steps, row[6], "publicationSteps", _PUBLICATION, physical)
                _at(expectations, step[-1], "publicationExpectation", _PUBLICATION, physical)
                _need(len(index) < 49094, "rowCount", _PUBLICATION, physical)
                index.append((coord, row, route, event, physical))
    _need(len(link_ids) == 49094, "publicationLinks", _PUBLICATION)
    index.sort(key=lambda item: item[0])
    return index


def _parent_census(cases):
    """Walk every materialized row before selecting the joined ceremony rows."""
    _need(tuple(cases) == tuple(spec[0] for spec in _FAMILIES), "families")
    ceremony, custody, head, installed, publication = (cases[spec[0]] for spec in _FAMILIES)
    publication_index = _publication_rows(publication)
    layouts = (
        (ceremony["cases"], ceremony["tables"]["caseColumns"], "orderedIds"),
        (custody["cases"], custody["columns"]["cases"], "orderedIds"),
        (head["cases"]["rows"], head["cases"]["columns"], "ordered_ids"),
        (installed["cases"], installed["columns"]["case"], "orderedIDs"),
        ([item[1] for item in publication_index], publication["caseColumns"], "orderedIds"),
    )
    seen = set()
    for (family, size, _, _, digest), (rows, columns, coverage_key) in zip(_FAMILIES, layouts):
        _need(_same(columns, _CASE_COLUMNS), "caseColumns", family)
        _need(type(rows) is list and len(rows) == size, "rowCount", family)
        coverage = cases[family]["coverage"][coverage_key]
        _need(type(coverage) is list and len(coverage) == size, "coverageCount", family)
        ids_hash = hashlib.sha256()
        for census, row in enumerate(rows):
            _need(type(row) is list and len(row) == len(_CASE_COLUMNS), "rowColumns", family, census)
            case_id = row[0]
            _need(type(case_id) is str and case_id.isascii() and case_id.isprintable()
                  and case_id.startswith(family + "/"), "rowId", family, census)
            _need(case_id not in seen, "duplicateId", family, census)
            _need(_same(coverage[census], case_id), "coverageId", family, census)
            seen.add(case_id)
            if family == _INSTALLED:
                ids_hash.update(b"[" if census == 0 else b",")
                ids_hash.update(_ENCODER.encode(case_id).encode("ascii"))
            else:
                ids_hash.update(case_id.encode("ascii") + b"\n")
        if family == _INSTALLED:
            ids_hash.update(b"]\n")
        _need(ids_hash.hexdigest() == digest, "idDigest", family)
    _need(len(seen) == 60213, "totalCases")
    _need(len(custody["joins"]) == 430, "custodyJoins", _CUSTODY)
    allocation = custody["openItems"]["allocation"]
    _need(len(allocation["frontiers"]) == 51 and _same(allocation["credit"], 0),
          "allocationFrontiers", _CUSTODY)
    _need(len(installed["joins"]) == 46, "installedJoins", _INSTALLED)
    wire_ids = {"installed_matrix/" + name for name in ("wireClean", "wireScriptByte", "wireStyleByte")}
    _need(wire_ids <= seen, "wireControls", _INSTALLED)
    return publication_index


_ALGORITHMS = ("ES256", "Ed25519")
_KINDS = ("register", "login")
_SUFFIXES = (
    "complete", "firstLoss", "resumedLoss", "receiptLost", "receiptTruncated",
    "receiptDelayed", "receiptCancelled", "releaseFailedFull",
    "firstLossCleanupRetry", "resumedLossCleanupRetry",
)
_CELLS = (
    ("ES256", "register", 1130), ("ES256", "login", 1188),
    ("Ed25519", "register", 1246), ("Ed25519", "login", 1304),
)
_REFS = (
    "membership externalRows commonVocabulary acceptance commit wire publication intent lifecycle joins joins"
).split()
_FORBID = (
    "seededStagedFrame missingProducer duplicateConsumption mismatchedTuple reorderedEffect "
    "unexplainedStutter refusalBeforeIntendedCut inferringReceiptFromServerOrReverse"
).split()
_LINK_ORDER = "SHBPV"
_GROUP_ORDER = "SVBHP"
_ROUTE = {
    "registerOptions": ("POST", "register/options"),
    "loginOptions": ("POST", "login/options"),
    "enrollFinish": ("POST", "register/finish"),
    "loginFinish": ("POST", "login/finish"),
    "mappedStatus": ("GET", "status"),
    "signedOut": ("GET", "status"),
    "logoutAck": ("POST", "logout"),
}


@dataclass(frozen=True, slots=True)
class _Coordinate:
    census: int
    algorithm: str
    kind: str
    route: str
    variant: str
    suffix: str
    parent: int | None

    @property
    def factors(self):
        return [self.algorithm, self.kind, self.route, self.variant, self.suffix]

    @property
    def case(self):
        case_id = "/".join((_CEREMONY, "joined", *self.factors))
        join_id = "/".join(("join", _CEREMONY, self.route, self.algorithm, self.kind,
                            self.variant, self.suffix))
        return Case(case_id, self.census, join_id)

    @property
    def options(self):
        return self.route in ("registerOptions", "loginOptions")

    @property
    def finish(self):
        return self.route in ("enrollFinish", "loginFinish")

    @property
    def retry(self):
        return self.suffix in _SUFFIXES[8:]

    @property
    def first_loss(self):
        return self.suffix in ("firstLoss", "firstLossCleanupRetry")

    @property
    def resumed_loss(self):
        return self.suffix in ("resumedLoss", "resumedLossCleanupRetry")

    @property
    def release_failed(self):
        return self.suffix == "releaseFailedFull"

    @property
    def aborted(self):
        return self.first_loss or self.resumed_loss or self.release_failed


def _coordinates():
    for algorithm, kind, start in _CELLS:
        options = kind + "Options"
        finish = "enrollFinish" if kind == "register" else "loginFinish"
        groups = (
            (0, options, "new", None),
            (8, finish, "new", start),
            (18, "mappedStatus", "mapped", start + 8),
            (26, "signedOut", "unmapped", None),
            (34, "signedOut", "absent", None),
            (42, "logoutAck", "mapped", start + 8),
            (50, "logoutAck", "absent", None),
        )
        for offset, route, variant, parent in groups:
            for i, suffix in enumerate(_SUFFIXES if offset == 8 else _SUFFIXES[:8]):
                yield _Coordinate(start + offset + i, algorithm, kind, route, variant, suffix, parent)


def _open(reason):
    return {"open": reason}


def _na(reason):
    return {"inapplicable": {"clause": "joins", "reason": reason}}


def _variant(c):
    ceremony = c.finish or c.options
    bound = c.finish or c.variant == "mapped"
    if c.first_loss:
        offset = {"acceptedProtectedBytes": 0, "interval": [0, 0]}
    elif c.resumed_loss:
        offset = {"acceptedEnd": 1, "extent": "unchangedHeaderPrefix"}
    else:
        offset = {"acceptedEnd": _open("wireAndDom"), "extent": "full"}
    ticket = "Status"
    if c.options:
        ticket = "Options"
    elif c.finish:
        ticket = "Finish"
    elif c.route == "logoutAck":
        ticket = "Logout"
    session_end = "29900000000002" if bound else _na("No session deadline")
    hash_id = "hashA" if bound else _na("No session hash")
    if c.variant == "unmapped":
        session_end = _open("joinedProjections")
        hash_id = "hashOld"
    return {
        "attemptOrdinals": [1, 2] if c.resumed_loss else [1],
        "ceremonyDeadlineNs": "1400000000000" if ceremony else _na("No ceremony deadline"),
        "ceremonyID": "A" if ceremony else _na("No ceremony for this route"),
        "challenge": "challengeA" if ceremony else _na("No challenge for this route"),
        "connectionIndex": 0,
        "credential": "K" if bound else _na("No bound credential"),
        "frameID": "frame" + c.route,
        "generation": "1",
        "hash": hash_id,
        "incarnation": "ownerA",
        "intent": "intentA",
        "invitationDeadlineNs": ("1900000000000" if ceremony and c.kind == "register"
                                 else _na("No invitation deadline")),
        "kind": c.kind if ceremony else _na("No finish kind at this cut"),
        "offset": offset,
        "receiptOrdinal": 1,
        "requestTicket": "ticket" + ticket,
        "route": c.route,
        "sessionDeadlineNs": session_end,
        "slotIdentity": "1" if bound else _na("No active or provisional slot"),
        "subject": "U" if bound or c.route == "registerOptions" else _na("No bound subject"),
    }


# Ordered segments from join-plan 152–191, with the stated synthetic offers.
_START = (
    ("S", "launch", "empty"), ("V", "request", "intentA"), ("S", "head", "admitted"),
    ("S", "frame", "complete"), ("H", "loan", "exactTuple"), ("B", "consumeLoan", "once"),
)
_FINISH = (
    ("B", "take", "consumed"), ("B", "verify", "exactSubject"),
    ("B", "proposeCommit", "once"), ("P", "credentialCommit", "fenced"),
    ("B", "consumeCommitResult", "once"), ("B", "reserve", "slotAndCleanupCredit"),
    ("B", "proposeInsert", "once"), ("P", "insert", "hashA"),
    ("B", "consumeInsertResult", "once"),
)
_RESUME = (
    ("P", "first", "partialHeaderOffset1"), ("P", "firstRelease", "successPending"),
    ("H", "handbackPending", "matching"), ("H", "continuationLoan", "matching"),
    ("P", "resumed", "refuseAfterLoss"),
)
_RETRY = (
    ("B", "queueDeletion", "hashA"), ("B", "refuseFurtherIssue", "debt"),
    ("P", "cleanupRetry", "deleteHashA"), ("B", "consumeCleanupResult", "once"),
)
_RECEIPTS = {
    "receiptLost": "lost", "receiptTruncated": "truncated",
    "receiptDelayed": "delayed", "receiptCancelled": "cancelled",
}


def _offers(c):
    yield from _START
    if c.options:
        yield ("B", "options", "pendingA")
    elif c.finish:
        yield from _FINISH
    elif c.route == "logoutAck":
        yield ("B", "retire", "absent" if c.variant == "absent" else "hashA")
        yield ("P", "delete", "confirmedAbsence" if c.variant == "absent" else "confirmed")
        yield ("B", "consumeDeleteResult", "once")
    else:
        yield ("B", "status", "exactSession" if c.variant == "mapped" else c.variant)
    yield ("P", "stage", "ownedFrame")
    if c.first_loss:
        yield ("P", "first", "refuseAfterLoss")
    elif c.resumed_loss:
        yield from _RESUME
    else:
        yield ("P", "first", "fullBytes")
        yield ("P", "release", "failure" if c.release_failed else "success")
    yield ("B", "settlePublish", "Aborted" if c.aborted else "Complete")
    if c.aborted and c.options:
        yield ("B", "cancelOptions", "A")
    if c.aborted and c.finish:
        yield ("B", "retire", "hashA")
        yield ("P", "delete", "busy" if c.retry else "confirmed")
        if c.retry:
            yield from _RETRY
    yield ("H", "handback", "matching")
    yield ("B", "cleanup", "wipeAndRelease")
    if c.suffix == "receiptCancelled":
        yield ("V", "invalidate", "intentA")
    receipt = "lost" if c.first_loss or c.resumed_loss else _RECEIPTS.get(c.suffix, "validated")
    yield ("V", "receipt", receipt)
    if c.release_failed:
        yield ("V", "subsequentRefusal", "clearsUnusableState")


def _ceremony_axes(section, coordinates):
    axes = section["axes"]
    rows = section["cases"]
    joined = section["joins"]
    _need(_same(axes["algorithm"], list(_ALGORITHMS)) and _same(axes["kind"], list(_KINDS)),
          "axisOrder", _CEREMONY)
    _need(_same(axes["tuplePrefixColumns"], ["algorithm", "kind"]), "axisColumns", _CEREMONY)
    blocks = axes["blockOrder"]
    leaves = axes["cellLeafTuplesByBlock"]
    _need(type(blocks) is list and len(blocks) == len(set(blocks)) == 35
          and set(blocks) == leaves.keys() == axes["leafColumns"].keys(),
          "axisBlocks", _CEREMONY)
    census = 0
    count_by_block = Counter()
    for block in blocks:
        _need(type(block) is str and block.isascii(), "axisBlock", _CEREMONY, census)
        for algorithm in _ALGORITHMS:
            for kind in _KINDS:
                cell = leaves[block][algorithm][kind]
                _need(type(cell) is list and len(cell) <= 1476, "axisCell", _CEREMONY, census)
                for leaf in cell:
                    _need(type(leaf) is list and len(leaf) == len(axes["leafColumns"][block])
                          and all(type(atom) is str and atom.isascii() and atom.isprintable()
                                  for atom in leaf), "axisLeaf", _CEREMONY, census)
                    row = _at(rows, census, "axisCensus", _CEREMONY, census)
                    expected_id = "/".join((_CEREMONY, block, algorithm, kind, *leaf))
                    _need(_same(row[0], expected_id), "axisId", _CEREMONY, census)
                    _need((block == "joined") == (census in coordinates), "rootMembership",
                          _CEREMONY, census)
                    if census in coordinates:
                        _need(_same(row[0], coordinates[census].case.id),
                              "joinedCaseId", _CEREMONY, census)
                    else:
                        _need(_same(row[11], _na(
                            "Local cut diagnostic; joined delivery obligation has a separate named history"
                        )), "extraCaseLink", _CEREMONY, census)
                    count_by_block[block] += 1
                    census += 1
    _need(census == 1476 and _same(section["coverage"]["countByBlock"], dict(count_by_block)),
          "axisCensus", _CEREMONY, census)
    _need(type(joined) is dict and joined.keys() == {c.case.join for c in coordinates.values()},
          "joinMembership", _CEREMONY)


def _entry(section, table, name, size, ref, census, *, use, expected_index=None):
    _need(type(table) is dict and table.keys() == {"entries", "indexByCase", "table"}
          and _same(table["table"], name), "tableTag", _CEREMONY, census, use=use, field=name)
    choices = table["indexByCase"]
    values = table["entries"]
    _need(type(choices) is list and len(choices) == len(section["cases"]) == 1476
          and type(values) is list and len(values) == size, "tableCount",
          _CEREMONY, census, use=use, field=name)
    index = _at(choices, ref, "casePosition", _CEREMONY, census, use=use, field=name)
    _need(type(index) is int and 0 <= index < size, "entryIndex",
          _CEREMONY, census, use=use, field=name)
    if expected_index is not None:
        _need(index == expected_index, "dispatchIndex", _CEREMONY, census, use=use)
    return index, values[index]


def _case_site(pointer):
    return Site(_CASES, "/" + _CEREMONY + pointer)


def _snapshot(section, row, position, side, census, use):
    ref = row[position]
    _need(_same(ref, [census, side]), "snapshotSide", _CEREMONY, census, use=use, field=side)
    index, pair = _entry(section, section["tables"]["snapshots"], "snapshots", 30,
                         ref[0], census, use=use)
    _need(type(pair) is dict and pair.keys() == {"before", "after"},
          "snapshotPair", _CEREMONY, census, use=use, field=side)
    _need(type(pair[side]) is dict and pair[side].keys() == {"tracked", "fullDurableAndVolatile"}
          and type(pair[side]["tracked"]) is dict
          and _same(pair[side]["fullDurableAndVolatile"], _open("reachability")),
          "snapshotOpen", _CEREMONY, census, use=use, field=side)
    return _case_site(f"/tables/snapshots/entries/{index}/{side}")


def _check_offers(c, steps, refs, use, step_index, input_site, expectation_site):
    expected = tuple(_offers(c))
    case = c.case
    n = c.census
    counts = Counter()
    materialized = []
    _need(type(steps) is list and type(refs) is list, "offerShape", _CEREMONY, n, use=use)
    for i, (actor, cut, offered) in enumerate(expected):
        _need(i < len(steps), "missingOffer", _CEREMONY, n, use=use, position=i)
        actual = steps[i]
        _need(type(actual) is list and len(actual) == len(_STEP_COLUMNS), "offerColumns",
              _CEREMONY, n, use=use, position=i)
        expectation = n if i == len(expected) - 1 else _open("reachability")
        expected_row = [actor, cut, i, i, n, "joinedHistory",
                        _open("productionAnchors"), offered, expectation]
        for name, actual_value, expected_value in zip(_STEP_COLUMNS, actual, expected_row):
            _need(_same(actual_value, expected_value), "offerField",
                  _CEREMONY, n, use=use, position=i, field=name)
        _need(i < len(refs) and _same(refs[i], [actor, cut, i, case.join + "/" + actor + "/" + cut]),
              "cutRef", _CEREMONY, n, use=use, position=i)
        step = f"/tables/stepRows/entries/{step_index}/{i}"
        local = Local(case, i, counts[actor, cut], actor, cut, _case_site(step))
        materialized.append(Offer(
            use, local, _case_site(f"/joins/{case.join.replace('/', '~1')}/cutRefs/{i}"),
            i, i, input_site, _case_site(step + "/6"), offered,
            expectation_site if type(expectation) is int else _case_site(step + "/8"),
            Site(input_site.version, input_site.path + "/variant"), (),
        ))
        counts[actor, cut] += 1
    _need(len(steps) == len(refs) == len(expected), "extraOffer", _CEREMONY,
          n, use=use, position=len(expected))
    return _offer_obligations(c, materialized)


# Candidate locations from join-plan 318–332. Head entries are step zero
# of the named cases, and vector entries use the nominal run's own ordinal.
_HEAD_PARTNER = {
    ("registerOptions", "new"): 2362,
    ("loginOptions", "new"): 2322,
    ("enrollFinish", "new"): 2398,
    ("loginFinish", "new"): 2416,
    ("mappedStatus", "mapped"): 2328,
    ("signedOut", "unmapped"): 2330,
    ("signedOut", "absent"): 2326,
    ("logoutAck", "mapped"): 2436,
    ("logoutAck", "absent"): 2434,
}

_ROUTE_ANCHORS = {
    "registerOptions": (326, "registerOptions", 8, "inviteRegister", 1, 6),
    "loginOptions": (327, "loginOptions", 7, "verifiedLogin", 1, 6),
    "enrollFinish": (328, "enrollDelivery", 22, "inviteRegister", 7, 9),
    "loginFinish": (329, "loginDelivery", 22, "verifiedLogin", 7, 9),
    "mappedStatus": (330, "mappedStatus", 9, "advisoryStatus", 4, 6),
    "signedOut": (331, "signedOut", 8, "advisoryStatus", 8, 9),
    "logoutAck": (332, "logoutAck", 14, "verifiedLogin", 10, 12),
}


def _directed_sites(model, run, first, last):
    return tuple(Site(_ADVERSARIAL, f"/{model}/vectors/{run}_run/{row - 1}")
                 for row in range(first, last + 1))


def _subsite(site, member):
    return Site(site.version, f"{site.path}/{member}")


def _anchor_gap(use, site, kind, name, lines, *, position=None, related=(), version=_PLAN):
    return GapAt(use, site, position, kind, name, Span(version, *lines), related)


# These requirements apply at the identified cut regardless of the offered
# outcome. Release and consumption are separate even when a model combines them.
_OFFER_CUT_GAPS = {
    ("S", "launch"): ("MissingHook", "emptyLaunchReadyAndAnnouncement", (205, 205)),
    ("V", "request"): ("MissingHook", "documentDeliveryAndScrub", (205, 206)),
    ("H", "loan"): ("MissingHook", "parkSubmitTakeAndRealLease", (298, 304)),
    ("B", "consumeLoan"): ("MissingExample", "uniqueLoanConsumption", (298, 304)),
    ("B", "take"): ("Unresolved", "singleTakeBeforeVerification", (334, 336)),
    ("B", "verify"): ("Unspecified", "originalCredentialBytesAndExactSubject", (334, 342)),
    ("B", "proposeCommit"): ("MissingExample", "separateCredentialCommitProposal", (334, 339)),
    ("P", "credentialCommit"): ("MissingHook", "freshUnderLockCredentialRecheckAndCommit", (334, 341)),
    ("B", "consumeCommitResult"): ("MissingExample", "actualCredentialCommitResultOnce", (334, 339)),
    ("B", "reserve"): ("Unresolved", "matchingSlotReservationAndCleanupCredit", (306, 311)),
    ("B", "proposeInsert"): ("MissingExample", "separateExactHashInsertProposal", (334, 339)),
    ("P", "insert"): ("MissingHook", "confirmedInsertionOfSameHash", (334, 341)),
    ("B", "consumeInsertResult"): ("MissingExample", "actualExactHashInsertResultOnce", (334, 339)),
    ("B", "retire"): ("Unresolved", "exactRetirementAndCancellation", (359, 364)),
    ("P", "delete"): ("MissingHook", "separateDeleteProposal", (298, 304)),
    ("B", "consumeDeleteResult"): ("Unresolved", "actualConfirmedDeleteOrAbsenceConsumedOnce", (298, 312)),
    ("P", "stage"): ("MissingHook", "checkedStagingOfImmutableOwnedFrame", (305, 310)),
    ("P", "firstRelease"): ("MissingHook", "successfulUnlockBeforePending", (344, 350)),
    ("H", "handbackPending"): ("MissingHook", "pendingResultConsumptionBeforeHandback", (344, 350)),
    ("P", "release"): ("MissingHook", "exactReverseReleaseResult", (306, 311)),
    ("B", "settlePublish"): ("Unresolved", "actualPublicationResultConsumedOnce", (185, 190)),
    ("B", "cancelOptions"): ("MissingExample", "cancelPendingOptionsAfterAbort", (394, 395)),
    ("B", "queueDeletion"): ("Unresolved", "retainOnlyExactHashDebtAfterBusy", (359, 364)),
    ("B", "refuseFurtherIssue"): ("Unresolved", "blockIssuanceUntilDebtClears", (359, 364)),
    ("B", "consumeCleanupResult"): ("Unresolved", "consumeRetryResultOnceAndConfirmDebtEmpty", (359, 377)),
    ("H", "handback"): ("MissingHook", "matchingCollectionAndCreditRelease", (306, 316)),
    ("B", "cleanup"): ("MissingHook", "wipeAndReleaseOnceWithOriginalAllocator", (309, 312)),
    ("V", "invalidate"): ("MissingHook", "invalidateCurrentIntentBeforeCancelledReceipt", (379, 388)),
    ("V", "receipt"): ("MissingHook", "independentReceiptAndCurrentCallback", (379, 396)),
    ("V", "subsequentRefusal"): ("MissingHook", "independentRefusalProducer", (379, 396)),
}

_WORKER_EFFECTS = frozenset(("credentialCommit", "insert", "delete", "cleanupRetry", "first", "resumed"))
_SELECTOR = Version("odin/localweb/account_selector.qnt", _MODELS)
_BINDING = Version("odin/webauth/account_binding.qnt", _MODELS)
_CEREMONY_CONTRACT = Version(_M, _MODEL_CONTRACT)
_PUBLICATION_LOSS_PAIRS = {
    # Step table entries for the clean and owner-loss cases, before and after.
    "enrollFinish": ((391, 357), (3102, 3089)),
    "loginFinish": ((4398, 4364), (7190, 7177)),
}


def _route_offer_gaps(c, offer, add):
    actor, cut = offer.local.actor, offer.local.cut
    line, pub_run, pub_last, view_run, view_first, view_last = _ROUTE_ANCHORS[c.route]
    route_clause = (line, line)
    if (actor, cut) == ("S", "head"):
        head = _HEAD_PARTNER[c.route, c.variant]
        add("Unspecified", "exactOriginMetadataAndCookieAdmission", (318, 322),
            related=(Site(_CASES, f"/{_HEAD}/cases/rows/{head}/6/0"), offer.input))
        if c.route != "signedOut" and c.route != "mappedStatus":
            add("MissingExample", "postRouteSourcePossibility", (226, 247), version=_SELECTOR)
    elif (actor, cut) == ("S", "frame"):
        add("Unspecified", "exactBodyAndFrameBoundary", (318, 322),
            related=(_subsite(offer.tuple_site, "frameID"),))
        add("MissingExample", "frameDecisionSourcePossibility", (385, 403), version=_SELECTOR)
        if c.route not in ("signedOut", "mappedStatus"):
            add("Unresolved", "preFrameCustodySeparateFromAdmittedConsumption", (298, 304))
        if c.route == "loginOptions":
            add("Incompatible", "devicePresentOrNullCannotSupplyEmptyObject", route_clause,
                related=_directed_sites("S", "loginDevice", 10, 13))
    elif cut == "options":
        if c.route == "registerOptions":
            add("Unresolved", "unusedInvitationEnabledSubjectAndMatchingPendingDeadline", route_clause,
                related=_directed_sites("B", "enrollOnce", 1, 1))
        else:
            add("Unresolved", "subjectlessPendingLoginAndReceiptCancelBridge", route_clause,
                related=_directed_sites("B", "issueLogin", 1, 1))
    elif cut == "verify":
        if c.route == "enrollFinish":
            add("Incompatible", "registrationCapAndRenderedSubjectNeedRefinement", route_clause,
                related=_directed_sites("S", "statusBody", 15, 17))
            add("Unresolved", "singleRedemptionAndEnrollmentWithFreshTime", route_clause,
                related=_directed_sites("B", "enrollOnce", 2, 7))
        else:
            add("Incompatible", "zeroCounterExampleCannotSupplySevenToEight", route_clause,
                related=_directed_sites("B", "issueLogin", 2, 10))
            add("Unresolved", "originalAssertionHandleAndExactKeyRecheck", route_clause,
                related=_directed_sites("S", "closedReads", 9, 11))
    elif cut == "status":
        if c.variant == "mapped":
            add("Unresolved", "priorPromotionAndAdvisoryNameWithoutNext", route_clause,
                related=_directed_sites("B", "registerOnly", 8, 8))
        else:
            add("Unresolved", "priorPopulationWithoutLiveMappingOrAdoption", route_clause)
            if c.variant == "unmapped":
                add("Unspecified", "hashOldProvenance", route_clause,
                    site=_subsite(offer.tuple_site, "hash"),
                    related=_directed_sites("B", "oldRow", 1, 2))
            else:
                add("MissingExample", "sourceOnlyAbsentStatusDecision", (382, 396), version=_BINDING)
                add("MissingExample", "sourceOnlyCookieOperands", (750, 755), version=_BINDING)
    elif cut == "retire" and c.route == "logoutAck":
        add("Unresolved", "synchronousLogoutInvalidationAndPriority", route_clause,
            related=_directed_sites("V", "verifiedLogin", 10, 12))
    elif cut == "delete" and c.route == "logoutAck":
        if c.variant == "absent":
            add("Unspecified", "confirmAbsenceAndApplicableLocksBeforeClear", route_clause)
        else:
            add("Incompatible", "failedDeletionAndLateDeliveryCannotSupplyCleanLogout", route_clause,
                related=_directed_sites("B", "deleteFailed", 8, 11))
    elif cut == "stage":
        kind = "Incompatible" if (c.route, c.variant) == ("signedOut", "absent") else "Unresolved"
        add(kind, "routeSelectionAndReachableStaging", route_clause,
            related=_directed_sites("P", pub_run, 1, 1))
        if c.finish:
            add("Unresolved", "stageOnlyAfterConfirmedInsertAndRelease", (334, 342),
                related=_directed_sites("P", pub_run, 15, 15))
    elif cut in ("credentialCommit", "insert") and c.finish:
        first, last = (6, 7) if cut == "credentialCommit" else (13, 14)
        add("OutsideProjection", "partitionEffectReleaseAndBindingConsumption", (334, 342),
            related=_directed_sites("P", pub_run, first, last))
    elif cut == "receipt":
        kind = "Incompatible" if c.route == "signedOut" or c.route == "enrollFinish" else "Unresolved"
        add(kind, "routeSpecificBrowserCallbackAndValidation", route_clause,
            related=_directed_sites("V", view_run, view_first, view_last))
        add("Unspecified", "exactHeadersChunksSchemaAndDom", (379, 396))
        add("Unresolved", "promptAdvisoryDetailNextAndUsabilityObservedSeparately", (379, 383))
        if c.options:
            add("Unresolved", "validateOptionsBeforePrompt", route_clause)
    elif cut == "release" and not c.release_failed:
        kind = "Incompatible" if (c.route, c.variant) == ("signedOut", "absent") else "Unresolved"
        add(kind, "routePublicationResultAndRelease", route_clause,
            related=_directed_sites("P", pub_run, pub_last - 1, pub_last))


def _delivery_offer_gaps(c, offer, add):
    cut, value = offer.local.cut, offer.offered
    offset = _subsite(offer.tuple_site, "offset")
    if cut in ("first", "resumed"):
        add("MissingHook", "perAttemptPublicationProposal", (298, 304))
        add("MissingHook", "actualDecisionVersusOfferedSend", (305, 310))
        add("Unspecified", "wireIntervalAndAcceptedPrefixAtAttempt", (344, 356), related=(offset,))
    if value == "partialHeaderOffset1":
        add("Unresolved", "actualHeaderByteAtZeroToOne", (344, 350), related=(offset,))
    elif cut == "firstRelease":
        add("Unresolved", "pendingPreservesFrameAndOffsetAfterUnlock", (344, 350), related=(offset,))
    elif cut == "handbackPending":
        add("MissingHook", "pendingLoanReturnedAndCollectedBeforeWritablePoll", (344, 350))
    elif cut == "continuationLoan":
        add("OutsideProjection", "freshLoanTicketWithUnchangedRequestAndFiveSecondOrigin", (281, 296),
            related=_directed_sites("H", "writableReturn", 5, 10))
        add("MissingHook", "pollUnlockedThenFreshSubmitAndTake", (344, 350))
        add("MissingHook", "pendingConsumptionCollectionPollAndFreshLoan", (344, 356))
    elif value == "refuseAfterLoss":
        run_sites = (_directed_sites("P", "lossFirst", 3, 4) if c.first_loss
                     else _directed_sites("P", "revokeResume", 23, 30))
        add("Unresolved" if c.first_loss and c.route == "registerOptions" else "Incompatible",
            "lossReferenceRequiresSameRouteAndWinningEvent", (344, 356), related=run_sites)
        add("Unresolved", "cleanTargetReachabilityAndPairedFenceOrder", (344, 357))
        add("Unresolved", "independentShortInterruptedBusyFatalDeadlineAndRaceControls", (353, 357))
        if c.resumed_loss and c.finish:
            clean, loss = _PUBLICATION_LOSS_PAIRS[c.route]
            for name, pair in (("cleanPublicationSides", clean), ("ownerLossPublicationSides", loss)):
                add("Unresolved", name, (353, 356),
                    related=tuple(Site(_CASES, f"/{_PUBLICATION}/tables/steps/{i}") for i in pair))
        add("MissingHook", "winningLossAndUnwind", (344, 356), related=(offset,))
    elif cut == "settlePublish":
        add("Unresolved", "noSecondEffectAndNoPromotionOnAbortOrPending", (302, 312))
        if c.finish and not c.aborted:
            name = ("lifecycleOnlyPromotionWithoutNext" if c.kind == "register"
                    else "activateNextOnlyAfterSuccessfulFullDelivery")
            add("Unresolved", name, (108, 124), version=_CEREMONY_CONTRACT)
        branch = "first_loss" if c.first_loss else "resumed_loss" if c.resumed_loss else "nominal"
        head_join = Site(_CASES, f"/{_HEAD}/joins/{c.route}")
        add("Unresolved", "localResultOrderVersusHeadDeliveryBranch", (255, 258),
            related=(_subsite(head_join, "cut_order"),
                     _subsite(head_join, "delivery_branches/" + branch)),
            version=_CENSUS_PLAN)
        if c.finish and c.suffix in _RECEIPTS:
            add("Unresolved", "serverPromotionSeparateFromClientAcceptance", (379, 387))
    elif cut == "release" and c.release_failed:
        add("Incompatible", "failedReleaseReferenceHasNoClientReceipt", (389, 395),
            related=_directed_sites("P", "releaseFailure", 21, 22))
    elif cut == "handback":
        add("Incompatible", "handbackReferenceFollowsInterveningProbes", (216, 216),
            related=_directed_sites("H", "parkReturn", 8, 9))
        add("Unresolved", "distinctFinalSettlementAfterCollection", (185, 190))
    elif cut == "receipt":
        if value in ("lost", "truncated", "delayed", "cancelled"):
            add("Unresolved", "noRenderOrAcceptanceAtIncompleteReceipt", (379, 388))
            if value == "delayed":
                add("Unspecified", "delayedReceiptHasNoFinalVerdict", (384, 387))
            if c.route == "logoutAck":
                add("Unresolved", "unconfirmedLogoutAfterReceiptLoss", (379, 388),
                    related=_directed_sites("V", "logoutLost", 10, 12))
            if c.route == "enrollFinish":
                add("Unresolved", "uncertainEnrollmentAfterDeliveryLoss", (379, 388))
        elif c.release_failed:
            add("Unresolved", "validatedReceiptIndependentOfServerAbort", (389, 395))
            if c.route == "logoutAck":
                add("Unresolved", "failedReleaseDoesNotReverseConfirmedLogout", (389, 395))
        if value == "truncated":
            add("Unresolved", "truncationReference", (379, 388),
                related=_directed_sites("V", "partialBody", 9, 11))
        if value in ("delayed", "cancelled"):
            add("Unresolved", "lateCallbackReference", (379, 388),
                related=_directed_sites("V", "lateFinish", 9, 12))
    elif cut == "subsequentRefusal":
        add("Unresolved", "clearUnusableStateOnIndependentRefusal", (389, 396))


def _retry_offer_gaps(offer, add):
    cut, value = offer.local.cut, offer.offered
    if cut == "delete" and value == "busy":
        add("Unresolved", "busyDeleteZeroRemovalsAtPinnedDb", (359, 364))
    elif cut == "cleanupRetry":
        custody = (
            *(Site(_CASES, f"/{_CUSTODY}/inputs/sequences/3838/{i}") for i in range(5)),
            *(Site(_CASES, f"/{_CUSTODY}/inputs/sequences/3801/{i}") for i in range(3)),
        )
        installed = f"/{_INSTALLED}/joins/installed_matrix~1joined~1loginFinish~1ES256~1cleanupRetry/cuts"
        add("MissingHook", "separateRetryProposalBeforeFencedRemoval", (298, 304))
        add("MissingHook", "actualRetryResultFromCurrentPinnedDb", (359, 377))
        add("Incompatible", "custodyReturnsAndCollectsBeforeRetryWithDifferentHash", (369, 371),
            related=custody)
        add("Incompatible", "installedHandbackAndReceiptBeforeRetirement", (372, 375),
            related=tuple(Site(_CASES, f"{installed}/{i}") for i in (22, 23, 24)))
        add("Incompatible", "formattingFailureAndCollapsedBindingDeleteAreDifferent", (366, 368),
            related=_directed_sites("P", "cleanupRetry", 15, 15)
            + _directed_sites("P", "cleanupRetry", 17, 22))
        add("Unresolved", "publicationCleanupAndRetryRequireFreshCustody", (371, 375))
        add("Unresolved", "oneExactRemovalBystanderUnchangedNoCredentialRollback", (359, 377))
        add("Incompatible", "retryOwnerAndDifferentPartnerOrder", (359, 377))
    elif cut == "consumeCleanupResult":
        add("Unresolved", "separateUncertainSubstitutedAbsentAndCrashOutcomes", (375, 377))


def _offer_obligations(c, offers):
    materialized = []
    for offer in offers:
        local = offer.local
        gaps = []

        def add(kind, name, lines, *, site=local.pointer, related=(), version=_PLAN):
            gaps.append(_anchor_gap(offer.use, site, kind, name, lines, position=local.position,
                                    related=related, version=version))

        add("MissingHook", "productionBarrierAndFaultOccurrence", (760, 769),
            site=offer.fault, related=(offer.cut_ref,), version=Version(_SSN, _MODEL_CONTRACT))
        add("OutsideProjection", "perOccurrenceIdentityRefinement", (281, 296),
            site=offer.cut_ref, related=(offer.tuple_site,))
        add("Unresolved", "exactObservationAtItsOwnOccurrence", (305, 312), site=offer.expectation)
        spec = _OFFER_CUT_GAPS.get((local.actor, local.cut))
        if spec is not None:
            add(*spec)
        if local.cut == "launch":
            add("OutsideProjection", "selectorSerialAndTwoAllocationLimit", (281, 296))
        elif local.cut == "request":
            add("OutsideProjection", "independentDocumentLaunchAndSend", (281, 296))
            add("Unresolved", "currentIntentAndCallbackTicketAfterScrub", (128, 132),
                version=_CEREMONY_CONTRACT)
        elif local.cut == "loan":
            add("Incompatible", "modeledHandoffSubjectTicketAndPhysicalIndexNeedRefinement", (281, 296),
                related=_directed_sites("H", "writableReturn", 1, 4))
        elif local.cut == "consumeLoan":
            add("Unresolved", "matchHeadFrameAndLoanBeforeUniqueConsumption", (298, 304),
                related=tuple(earlier.local.pointer for earlier in offers[2:5]))
        elif local.cut == "stage":
            add("OutsideProjection", "publicationSingleSelectionAndImportedState", (281, 296))
        elif local.cut == "delete":
            add("MissingHook", "actualDeleteResultAndUniqueBindingConsumption", (298, 312))
        elif local.cut == "cleanup":
            add("MissingHook", "drainAndJoinBeforeFreeOnStop", (88, 94), version=_CEREMONY_CONTRACT)
        elif local.cut == "receipt":
            add("OutsideProjection", "viewIntentBoundAndMissingReceiptOrdinal", (281, 296),
                related=(_subsite(offer.tuple_site, "receiptOrdinal"),))
            if c.suffix == "receiptCancelled":
                add("Unresolved", "cancelledReceiptMatchesPriorInvalidationOfSameIntent", (379, 388),
                    related=(offers[local.position - 1].local.pointer,))
        if local.cut in _WORKER_EFFECTS:
            add("MissingHook", "matchingCustodyAndCurrentFenceAtEffect", (298, 308))
            add("Unresolved", "exactLocksImageClockAndReverseUnwindAtEffect", (120, 124),
                version=_CEREMONY_CONTRACT)
            add("Unresolved", "winningLossLatchAndLogoutPriority", (94, 94), version=_CEREMONY_CONTRACT)
        _route_offer_gaps(c, offer, add)
        _delivery_offer_gaps(c, offer, add)
        if c.retry:
            _retry_offer_gaps(offer, add)
        if local.cut == "launch" and c.parent is not None:
            add("Unresolved", "predecessorOverlapAndNewRequest", (137, 152),
                related=(_case_site(f"/cases/{c.parent}"),))
        if local.cut == "request" and c.parent is not None:
            name = ("validatedOptionsPromptCallbackAndNewFinishRequest" if c.finish
                    else "validatedFinishCookieTransportAndDistinctLaterIntent")
            # A checked complete options parent ends at 13, a complete finish at 21.
            parent_route = c.kind + "Options" if c.finish else (
                "enrollFinish" if c.kind == "register" else "loginFinish")
            parent_join = ("join", _CEREMONY, parent_route, c.algorithm, c.kind, "new", "complete")
            parent_ref = "/joins/" + "~1".join(parent_join) + "/cutRefs/"
            receipt = 13 if c.finish else 21
            add("Unresolved", name, (143, 152),
                related=(_case_site(f"/cases/{c.parent}"), _case_site(f"{parent_ref}{receipt}")))
        materialized.append(replace(offer, obligations=tuple(gaps)))
    return tuple(materialized)


def _local_gaps(use, offers, setup_sites, before, after, cleanup_sites, followup_sites):
    setup = tuple(_anchor_gap(use, site, "Unresolved", "reachablePreparation", (143, 152),
                              related=(before,)) for site in setup_sites)
    external = Version(_INVENTORY + "external-cases.md", _EXTERNAL)
    before_gap = _anchor_gap(use, before, "Unresolved", "fullBeforeSnapshot", (59, 84), version=external)
    after_gap = _anchor_gap(use, after, "Unresolved", "fullAfterSnapshot", (59, 84), version=external)
    cleanup = tuple(_anchor_gap(use, site, "MissingHook", "exactCleanupOccurrence", (306, 316),
                                related=(after,)) for site in cleanup_sites)
    followup = (_anchor_gap(use, followup_sites[0], "Unresolved", "healthyControlAfterCleanup",
                            (306, 316), related=(after,)),)
    followup += tuple(_anchor_gap(use, site, "Unresolved", "healthyControlOccurrence",
                                  (306, 316), related=(after,)) for site in followup_sites[1:-1])
    followup += (_anchor_gap(use, followup_sites[-1], "Unresolved", "healthyControlFinalState",
                             (306, 316), related=(followup_sites[0],)),)
    positions = tuple(gap for offer in offers for gap in offer.obligations)
    return (*setup, before_gap, *positions, after_gap, *cleanup, *followup)


_OPTIONS_SETUP = (
    ("launchB", "issueSyntheticInvitation", "captureFragment", "scrub", "explicitIntent"),
    ("launchB", "captureFragment", "scrub", "explicitIntent"),
)
_FINISH_SETUP = (
    _OPTIONS_SETUP[0] + ("registerOptions", "validateCompleteOptions", "create"),
    _OPTIONS_SETUP[1] + ("loginOptions", "validateCompleteOptions", "get"),
)
_DISPATCH_COLUMNS = (
    "browserOptionsRequests browserFinishRequests serverFinishRequests finishHandler takes "
    "verificationAttempts credentialCommits invitationConsumptions counterCommits reservations "
    "inserts deletes promotions serverNextActivations clientNextAcceptances ordinaryFallback "
    "CReads CWrites GraphQL workerDispatch instanceDispatch"
).split()
_DISPATCH_GROUPS = (
    ("000000000000000000000", (3, 5, 6, 7, 8, 9, 18, 22, 23, 42, 43, 44, 73, 74, 75, 76, 77,
                             79, 80, 82, 83, 84, 85, 86, 87, 88, 89, 90, 98, 99, 100, 101, 102,
                             116, 119, 120, 122, 123, 124)),
    ("000000000000100000000", (115, 118)),
    ("000000000000110000000", (117, 121)),
    ("000000000001000000000", (78, 81, 103, 104, 105, 106)),
    ("001??0000000000000000", (19, 21, 125)),
    ("011100000000000000000", (27,)),
    ("011110000000000000000", (26,)),
    ("011111000000000000000", (24, 25, 28, 29, 30, 34, 40, 127, 128)),
    ("011111101000000000000", (32,)),
    ("011111101100000000000", (64,)),
    ("011111101110000000000", (68,)),
    ("011111101110110000000", (110,)),
    ("011111101110111000000", (1, 107)),
    ("01111110111011?000000", (111,)),
    ("011111101111000000000", (65, 66, 67, 69, 70, 108, 109, 113, 114)),
    ("011111101111001000000", (112,)),
    ("011111101????00000000", (41,)),
    ("01111110?110111000000", (126,)),
    ("011111110000000000000", (31,)),
    ("011111110100000000000", (57,)),
    ("011111110110000000000", (61,)),
    ("011111110110100000000", (0, 91, 94)),
    ("011111110111000000000", (58, 59, 60, 62, 63, 92, 93, 95, 96, 97)),
    ("011111110????00000000", (38,)),
    ("011???000000000000000", (37, 39)),
    ("022222110??0?00000000", (35,)),
    ("02222?110??0?00000000", (33,)),
    ("0?0000000000000000000", (20,)),
    ("100000000000000000000", (4, 13, 14, 15, 16, 17)),
    ("200000000000000000000", (48, 49)),
    ("?00000000000000000000", (2,)),
    ("??????????0?000000000", (46, 51, 53, 55, 56)),
    ("??????????????0000000", (10, 11, 12, 36, 45, 47, 50, 52, 54, 71, 72)),
)
_DISPATCH_BY_ENTRY = {entry: vector for vector, entries in _DISPATCH_GROUPS for entry in entries}
_OPTIONS_DISPATCH = (87, 88, 89, 87, 87, 87, 87, 90)
_DISPATCH_SELECTION = {
    ("registerOptions", "new"): _OPTIONS_DISPATCH,
    ("loginOptions", "new"): _OPTIONS_DISPATCH,
    ("enrollFinish", "new"): (91, 92, 93, 94, 94, 94, 94, 95, 96, 97),
    ("loginFinish", "new"): (107, 108, 109, 110, 110, 111, 110, 112, 113, 114),
    ("mappedStatus", "mapped"): (98, 99, 100, 87, 87, 87, 87, 101),
    ("signedOut", "unmapped"): (87, 99, 100, 87, 87, 87, 87, 102),
    ("signedOut", "absent"): (87, 99, 100, 87, 87, 87, 87, 102),
    ("logoutAck", "mapped"): (103, 104, 105, 103, 103, 103, 103, 106),
    ("logoutAck", "absent"): (87, 99, 100, 87, 87, 87, 87, 102),
}


def _check_dispatch(entry: int, at: Site, actual: object,
                    coordinate: _Coordinate | None, use: Use | None) -> _Dispatch:
    n = None if coordinate is None else coordinate.census
    position = entry if coordinate is None else None
    _need(at == _case_site(f"/expectations/entries/{entry}/dispatch") and type(actual) is dict,
          "dispatch", _CEREMONY, n, use=use, position=position)
    values = []
    for column, symbol in zip(_DISPATCH_COLUMNS, _DISPATCH_BY_ENTRY[entry], strict=True):
        expected = _open("baselineCounts") if symbol == "?" else int(symbol)
        _need(column in actual and _same(actual[column], expected),
              "dispatch", _CEREMONY, n, use=use, position=position, field=column)
        value = _BaselineOpen() if symbol == "?" else _Count(actual[column])
        values.append((column, value))
    _need(len(actual) == len(_DISPATCH_COLUMNS), "dispatch", _CEREMONY, n, use=use, position=position)
    return tuple(values)


def _check_dispatch_table(entries):
    _need(sum(len(group) for _, group in _DISPATCH_GROUPS) == 129
          and _DISPATCH_BY_ENTRY.keys() == set(range(129)), "dispatchCoverage", _CEREMONY)
    for entry, observation in enumerate(entries):
        dispatch = observation.get("dispatch") if type(observation) is dict else None
        _check_dispatch(entry, _case_site(f"/expectations/entries/{entry}/dispatch"),
                        dispatch, None, None)


def _check_route_dispatch(c, observation, dispatch, use):
    if c.finish:
        registration = c.kind == "register"
        complete = not c.aborted
        counts = {
            "takes": 1, "verificationAttempts": 1, "credentialCommits": 1,
            "invitationConsumptions": int(registration), "counterCommits": int(not registration),
            "reservations": 1, "inserts": 1, "deletes": int(c.aborted),
            "promotions": int(complete), "serverNextActivations": int(complete and not registration),
        }
        _need(_same(observation["decision"], "Complete") == complete,
              "dispatchDecision", _CEREMONY, c.census, use=use)
    elif c.route == "logoutAck" and c.variant == "mapped":
        counts = {"deletes": 1}
    else:
        return
    for column, value in dispatch:
        if column in counts:
            _need(value == _Count(counts[column]), "dispatch", _CEREMONY, c.census,
                  use=use, field=column)


_JOINED_CITATIONS = (
    ("membership", _M, _M_HASH, 208, 211),
    ("externalRows", _R, _R_HASH, 159, 177),
    ("commonVocabulary", _M, _M_HASH, 29, 31),
    ("acceptance", _SSN, _SSN_HASH, 760, 769),
    ("commit", _SSN, _SSN_HASH, 306, 323),
    ("wire", _M, _M_HASH, 108, 124),
    ("publication", _SSN, _SSN_HASH, 497, 578),
    ("intent", _SSN, _SSN_HASH, 581, 589),
    ("lifecycle", _SSN, _SSN_HASH, 324, 384),
    ("joins", _M, _M_HASH, 33, 38),
)
_RETRY_EFFECTS = (
    "takeOnce verify credentialCommit reserve insert retire debtExactHash blockNewIssue deleteExactHashOnRetry"
).split()
_CLEANUP = {
    "ordinary": (
        "returnLoan releaseOwnedResources wipeHeaderCookieCeremonyBodyCsrfFrame "
        "releaseOnceWithOriginalAllocatorAndSize"
    ).split(),
    "deleteExact": (
        "retireSlot deleteHashAUnderPinnedDb returnLoan releaseOwnedResources "
        "wipeHeaderCookieCeremonyBodyCsrfFrame"
    ).split(),
    "retryDebt": (
        "retireSlot keepOnlyHashADebt blockIssuance retryPinnedDbOutsideReactor "
        "deleteHashAOnce returnLoan wipeHeaderCookieCeremonyBodyCsrfFrame"
    ).split(),
}


def _retry_observation(section, c, before, after, observation, use):
    registration = c.kind == "register"
    first = _pointer({_CEREMONY: section}, before.path)["tracked"]
    last = _pointer({_CEREMONY: section}, after.path)["tracked"]
    _need(_same([first["bystander"], last["bystander"]], ["VUnchanged", "VUnchanged"])
          and _same(last["cleanupDebt"], []) and _same(last["sessionForCut"], "removed")
          and _same(last["settledSlot"], "retired") and _same(last["grant"], []),
          "retrySnapshot", _CEREMONY, c.census, use=use)
    if registration:
        _need(_same(last["invitationA"], "used"), "retryInvitation", _CEREMONY, c.census, use=use)
    else:
        _need(_same([first["counterK"], last["counterK"]], [7, 8]), "retryCounter",
              _CEREMONY, c.census, use=use)
    counts = {"takes": 1, "verificationAttempts": 1, "credentialCommits": 1, "reservations": 1,
              "inserts": 1, "deletes": 1, "promotions": 0, "serverNextActivations": 0,
              "counterCommits": int(not registration), "invitationConsumptions": int(registration)}
    _need(_same(observation["effects"], _RETRY_EFFECTS)
          and all(_same(observation["dispatch"][key], value) for key, value in counts.items()),
          "retryObservation", _CEREMONY, c.census, use=use)


def _segment(section, c, parent, use):
    case = c.case
    n = c.census
    rows = section["cases"]
    tables = section["tables"]
    row = rows[n]
    join = section["joins"][case.join]
    method, target = _ROUTE[c.route]
    fields = (
        (0, case.id), (1, _REFS), (2, "isolated"), (3, n),
        (4, [method, "/api/v1/auth/" + target]), (5, c.factors), (6, n),
        (10, "freshRegister" if c.kind == "register" else "freshLogin"),
    )
    for column, literal in fields:
        _need(_same(row[column], literal), "caseField", _CEREMONY, n, use=use,
              field=_CASE_COLUMNS[column])
    _need(type(join) is dict and join.keys() == {
        "case", "crossFamilyRefs", "cutRefs", "forbid", "predecessorJoins",
        "projectionEvidence", "projectionRefs", "tuple",
    }, "joinFields", _CEREMONY, n, use=use)
    projection = {model: case.join + "/" + model for model in _LINK_ORDER}
    _need(_same(row[11], [case.join, list(projection.values())]), "caseLinks", _CEREMONY, n, use=use)
    _need(_same(join["case"], case.id), "joinBacklink", _CEREMONY, n, use=use)
    _need(_same(join["projectionRefs"], projection), "projectionRefs", _CEREMONY, n, use=use)
    _need(_same(join["forbid"], _FORBID), "forbid", _CEREMONY, n, use=use)
    _need(_same(join["projectionEvidence"], _open("joinedProjections")),
          "projectionEvidence", _CEREMONY, n, use=use)
    _need(_same(join["crossFamilyRefs"], {
        "custodyExactCase": _open("joinedProjections") if c.retry else _na("No cleanup retry"),
        "publicationExactCase": _open("joinedProjections"),
        "publicationRoute": c.route,
    }), "crossFamilyRefs", _CEREMONY, n, use=use)

    setup_entry, setup = _entry(section, section["setups"], "setups", 16, row[3], n, use=use)
    kind_offset = 0 if c.kind == "register" else 1
    setup_index = 13
    expected_setup = ("launchB", "preparePopulationByPriorOperations")
    if c.options:
        setup_index = 9 + kind_offset
        expected_setup = _OPTIONS_SETUP[kind_offset]
    elif c.finish:
        setup_index = kind_offset
        expected_setup = _FINISH_SETUP[kind_offset]
    elif c.variant == "mapped":
        setup_index = 14 + kind_offset
        expected_setup = _FINISH_SETUP[kind_offset] + (
            "enrollFinish" if c.kind == "register" else "loginFinish", "settleFinish",
        )
    _need(_same(setup, [setup_index, _open("reachability")]), "setup", _CEREMONY, n, use=use)
    sequences = tables["setupSequences"]
    sequence = _at(sequences, setup_index, "setupSequence", _CEREMONY, n, use=use)
    _need(_same(sequence, list(expected_setup)),
          "setupSequence", _CEREMONY, n, use=use)
    setup_sites = tuple(
        _case_site(f"/tables/setupSequences/{setup_index}/{i}") for i in range(len(sequence))
    ) + (_case_site(f"/setups/entries/{setup_entry}/1"),)

    before = _snapshot(section, row, 7, "before", n, use)
    after = _snapshot(section, row, 8, "after", n, use)
    cleanup = "ordinary"
    if c.finish and c.aborted:
        cleanup = "retryDebt" if c.retry else "deleteExact"
    _need(_same(row[9], cleanup) and _same(tables["cleanup"][cleanup], _CLEANUP[cleanup]),
          "cleanup", _CEREMONY, n, use=use)
    cleanup_sites = tuple(_case_site(f"/tables/cleanup/{cleanup}/{i}")
                          for i in range(len(tables["cleanup"][cleanup])))
    followup = row[10]
    control = tables["followup"][followup]
    _need(type(control) is dict and control.keys() == {"ordered", "final"},
          "followup", _CEREMONY, n, use=use)
    followup_sites = tuple(_case_site(f"/tables/followup/{followup}/ordered/{i}")
                           for i in range(len(control["ordered"])))
    followup_sites += (_case_site(f"/tables/followup/{followup}/final"),)
    deficits = section["openItems"]["deficits"]
    expected_deficits = ["syntheticOperands", "wireAndDom", "productionAnchors", "reachability"]
    if c.route == "signedOut" or c.suffix == "receiptDelayed":
        expected_deficits.extend(("baselineCounts", "branch"))
    expected_deficits.append("joinedProjections")
    _need(_same(_at(deficits, n, "deficitIndex", _CEREMONY, n, use=use), [case.id, expected_deficits]),
          "deficits", _CEREMONY, n, use=use)
    deficit_sites = tuple(_case_site(f"/openItems/deficits/{n}/1/{i}")
                          for i in range(len(expected_deficits)))

    input_index, inputs = _entry(section, section["inputs"], "inputs", 1208, n, n, use=use)
    input_site = _case_site(f"/inputs/entries/{input_index}")
    _need(type(inputs) is dict and inputs.keys() == {"algorithm", "finishKind", "variant"}
          and _same(inputs["algorithm"], c.algorithm) and _same(inputs["finishKind"], c.kind),
          "inputAxes", _CEREMONY, n, use=use)
    variant = _variant(c)
    for name, value in variant.items():
        _need(type(join["tuple"]) is dict and type(inputs["variant"]) is dict
              and join["tuple"].keys() == inputs["variant"].keys() == variant.keys()
              and _same(join["tuple"][name], value) and _same(inputs["variant"][name], value),
              "tupleField", _CEREMONY, n, use=use, field=name)
    expected_index = _DISPATCH_SELECTION[c.route, c.variant][_SUFFIXES.index(c.suffix)]
    expectation_index, observation = _entry(section, section["expectations"], "expectations",
                                            129, n, n, use=use, expected_index=expected_index)
    expectation_site = _case_site(f"/expectations/entries/{expectation_index}")
    _need(type(observation) is dict, "dispatch", _CEREMONY, n, use=use)
    _need(_same(observation["prefix"], variant["offset"]), "expectationPrefix", _CEREMONY, n, use=use)
    dispatch_site = Site(expectation_site.version, expectation_site.path + "/dispatch")
    dispatch = _check_dispatch(expectation_index, dispatch_site, observation.get("dispatch"), c, use)
    _need(_same(observation["exactHttpAndDom"], _open("wireAndDom"))
          and _same(observation["lockLeaseAndCreditObservations"], _open("productionAnchors")),
          "observationOpen", _CEREMONY, n, use=use)
    if n == 1222:
        _need(input_index == 1047 and setup_index == 13 and expectation_index == 87
              and before == _case_site("/tables/snapshots/entries/12/before")
              and after == _case_site("/tables/snapshots/entries/12/after")
              and _same(observation["decision"], "Complete") and _same(observation["effects"], [])
              and all(value == 0 for value in observation["dispatch"].values())
              and _same(observation["view"], {
                  "acceptsNext": False, "advisoryName": False, "rendersNewIdentity": False,
              }), "firstLedgerObservation", _CEREMONY, n, use=use)
    if c.route == "loginFinish" and (c.release_failed or c.suffix in _RECEIPTS):
        failed = c.release_failed
        _need(_same(observation["decision"], "deliveryAborted" if failed else "Complete")
              and _same(observation["dispatch"]["serverNextActivations"], 0 if failed else 1)
              and _same(observation["dispatch"]["promotions"], 0 if failed else 1)
              and _same(observation["view"], {
                  "acceptsNext": failed, "rendersNewIdentity": failed, "usableBinding": False,
              }), "independentReceipt", _CEREMONY, n, use=use)
    if c.retry:
        _retry_observation(section, c, before, after, observation, use)
    _check_route_dispatch(c, observation, dispatch, use)
    step_index, steps = _entry(section, tables["stepRows"], "stepRows", 1476, row[6], n, use=use)
    offers = _check_offers(c, steps, join["cutRefs"], use, step_index, input_site, expectation_site)
    gaps = _local_gaps(use, offers, setup_sites, before, after, cleanup_sites, followup_sites)
    return Segment(use, case, parent, setup_sites, before, offers, after,
                   cleanup_sites, followup_sites, deficit_sites, gaps)


def _predecessors(section, coordinates):
    children = Counter()
    edge_routes = Counter()
    for c in coordinates.values():
        parent = coordinates[c.parent].case.join if c.parent is not None else None
        _check_predecessor(c, section["joins"][c.case.join]["predecessorJoins"], parent)
        if parent is not None:
            children[c.parent] += 1
            edge_routes["finish" if c.finish else "mapped"] += 1
    _need(edge_routes == {"finish": 40, "mapped": 64}
          and Counter(children.values()) == {10: 4, 16: 4}, "predecessorTotals", _CEREMONY)


def _check_predecessor(c, actual, parent):
    join = c.case.join
    _need(_same(actual, [] if parent is None else [parent]), "predecessor",
          _CEREMONY, c.census, use=Use(join, (join,)))


def _chronology(section, world, c):
    if c.kind != "login" or c.variant != "mapped":
        return None
    parent = world.segments[-2]
    child = world.segments[-1]
    child_snapshot = 21 if c.route == "mappedStatus" else 23
    first_before = _case_site("/tables/snapshots/entries/1/before/tracked/counterK")
    first_after = _case_site("/tables/snapshots/entries/1/after/tracked/counterK")
    next_before = _case_site(f"/tables/snapshots/entries/{child_snapshot}/before/tracked/counterK")
    next_after = _case_site(f"/tables/snapshots/entries/{child_snapshot}/after/tracked/counterK")
    sites = (first_before, first_after, next_before, next_after)
    observed = [_pointer({_CEREMONY: section}, site.path) for site in sites]
    _need(parent.after.path + "/tracked/counterK" == first_after.path
          and child.before.path + "/tracked/counterK" == next_before.path
          and child.after.path + "/tracked/counterK" == next_after.path
          and _same(observed, [7, 8, 7, 7]), "chronologySites", _CEREMONY, c.census, use=child.use)
    return Chronology(child.use, Span(_CENSUS_PLAN, 249, 254),
                      first_after, next_before, next_after)


_OFFER_TOTALS = (
    ("P", "first", "refuseAfterLoss", 32),
    ("P", "first", "partialHeaderOffset1", 32),
    ("P", "firstRelease", "successPending", 32),
    ("H", "handbackPending", "matching", 32),
    ("H", "continuationLoan", "matching", 32),
    ("P", "resumed", "refuseAfterLoss", 32),
    ("P", "first", "fullBytes", 168),
    ("P", "release", "success", 140),
    ("P", "release", "failure", 28),
    ("B", "settlePublish", "Complete", 140),
    ("B", "settlePublish", "Aborted", 92),
    ("B", "cancelOptions", "A", 12),
    ("P", "delete", "busy", 8),
    ("V", "receipt", "lost", 92),
    ("V", "receipt", "truncated", 28),
    ("V", "receipt", "delayed", 28),
    ("V", "receipt", "cancelled", 28),
    ("V", "receipt", "validated", 56),
)


def _worlds(section):
    coordinates = {c.census: c for c in _coordinates()}
    _need(tuple(coordinates) == tuple(range(1130, 1362)), "rootCoordinates", _CEREMONY)
    _need(Counter(c.suffix for c in coordinates.values()) == dict(
        zip(_SUFFIXES, (28,) * 8 + (4, 4))
    ), "suffixTotals", _CEREMONY)
    tables = section["tables"]
    _need(_same(tables["stepColumns"], _STEP_COLUMNS), "stepColumns", _CEREMONY)
    _need(_same(tables["dispatchColumns"], _DISPATCH_COLUMNS), "dispatchColumns", _CEREMONY)
    _need(_same(tables["setupColumns"], ["preparationSequenceIndex", "intermediateObservations"])
          and len(tables["setupSequences"]) == 16, "setupColumns", _CEREMONY)
    _need(len(section["openItems"]["deficits"]) == 1476, "deficitCount", _CEREMONY)
    for key, path, digest, first, last in _JOINED_CITATIONS:
        _need(_same(section["references"][key], {
            "clause": key, "path": path, "revision": _MODEL_CONTRACT,
            "sha256": digest, "lines": [first, last],
        }), "caseAuthority", _CEREMONY, field=key)
    _ceremony_axes(section, coordinates)
    _predecessors(section, coordinates)

    worlds = []
    conflicts = []
    for root in coordinates.values():
        path = [root]
        while path[-1].parent is not None:
            _need(len(path) < 3, "predecessorDepth", _CEREMONY, root.census)
            path.append(coordinates[path[-1].parent])
        joins = tuple(c.case.join for c in path)
        segments = []
        for depth in range(len(path) - 1, -1, -1):
            c = path[depth]
            parent = joins[depth + 1] if c.parent is not None else None
            segments.append(_segment(section, c, parent, Use(joins[0], joins[:depth + 1])))
        world = World(root.case, tuple(segments))
        conflict = _chronology(section, world, root)
        if conflict is not None:
            conflicts.append(conflict)
            child = world.segments[-1]
            gap = GapAt(conflict.use, conflict.next_before, None, "Chronology", "counterKConflict",
                        conflict.authority, (conflict.previous_after, conflict.next_after))
            child = replace(child, gaps=(*child.gaps, gap))
            world = replace(world, segments=(*world.segments[:-1], child))
        worlds.append(world)
    occurrences = Counter(len(world.segments) for world in worlds)
    local = [offer for world in worlds for offer in world.segments[-1].steps]
    inherited = Counter(len(segment.steps) for world in worlds for segment in world.segments[:-1])
    _need(occurrences == {1: 128, 2: 40, 3: 64}
          and sum(length * count for length, count in occurrences.items()) == 400,
          "segmentTotals", _CEREMONY)
    _need(len(local) == 3900 and inherited == {14: 104, 22: 64}
          and len(local) + sum(size * count for size, count in inherited.items()) == 6764,
          "offerTotals", _CEREMONY)
    _need(Counter(offer.local.actor for offer in local) ==
          {"S": 696, "V": 520, "B": 1288, "H": 528, "P": 868}, "actorTotals", _CEREMONY)
    offers = Counter((offer.local.actor, offer.local.cut, offer.offered) for offer in local)
    _need(all(offers[a, cut, value] == count for a, cut, value, count in _OFFER_TOTALS),
          "deliveryTotals", _CEREMONY)
    _need(Counter(len(world.segments[-1].deficits) for world in worlds) == {5: 148, 7: 84},
          "deficitTotals", _CEREMONY)
    _need(len(conflicts) == 32, "chronologyTotal", _CEREMONY)
    _check_dispatch_table(section["expectations"]["entries"])
    return tuple(worlds), tuple(conflicts)


def _source_spans(ledger, blobs):
    records = ledger["sources"]
    _need(type(records) is list and len(records) == len(_SOURCE_PINS) == 33, "sourceCount")
    spans = {}
    line_counts = {}
    for position, (record, (version, _, digest)) in enumerate(zip(records, _SOURCE_PINS)):
        _need(type(record) is dict and record.keys() == {"path", "revision", "sha256", "clauses"}
              and _same(record["path"], version.path) and _same(record["revision"], version.revision)
              and _same(record["sha256"], digest) and type(record["clauses"]) is list,
              "sourceVersion", position=position)
        if digest not in line_counts:
            raw = blobs[version]
            line_counts[digest] = raw.count(b"\n") + bool(raw and not raw.endswith(b"\n"))
        for item in record["clauses"]:
            _need(type(item) is dict and item.keys() == {"first", "key", "last"},
                  "spanFields", position=position)
            key, first, last = item["key"], item["first"], item["last"]
            _need(type(key) is str and _ATOM.fullmatch(key) and key not in spans
                  and type(first) is int and type(last) is int
                  and 1 <= first <= last <= line_counts[digest], "spanBounds", position=position)
            spans[key] = Span(version, first, last)
    return spans


def _span_value(span):
    return {"key": span[0], "first": span[1], "last": span[2]}


def _citation(spans, expected, version):
    key, first, last = expected
    _need(spans.get(key) == Span(version, first, last), "clauseAuthority")
    return _span_value(expected)


def _json_site(site):
    return {"path": site.path, "source": site.version.path}


def _local_record(local, section="Steps"):
    return {
        "actor": local.actor, "case": _case_record(_CEREMONY, local.case, "Id"),
        "cut": local.cut, "occurrence": local.occurrence, "pointer": _json_site(local.pointer),
        "position": local.position, "section": section,
    }


def _case_record(family, case, tag):
    return {"census": case.census, "id": case.id, "family": family, "join": {tag: case.join}}


def _ref(join, sequence, port):
    return {"history": join, "sequence": sequence, "port": port}


_FIRST = 1222
_PORTS = (
    (0, "ready", 2), (1, "request", 2), (2, "head", 3), (3, "frame", 4),
    (4, "loan", 5), (5, "admitted", 6), (6, "decision", 7), (7, "frame", 8),
    (8, "call", 9), (9, "result", 10), (10, "disposition", 11), (11, "return", 12),
    (1, "intent", 13),
)

_HISTORY_GAPS = (
    "sourcePinReview reachability joinedProjections beforeSnapshot afterSnapshot healthyFollowup "
    "headReconciliation publicationReconciliation installedIdentity"
).split()
_CUT_GAPS = (
    "launchWitness", "beforeSnapshot documentDelivery", "selectorSequence headReconciliation", "selectorSequence",
    "physicalHandoff loanIdentity", "consumeLoan", "statusAuthority",
    "stageAuthority wireAndDom stageAndSendClocks",
    "sendProposal wireAndDom stageAndSendClocks publicationReconciliation installedIdentity",
    "releaseEvidence absenceLocks", "consumePublication", "collection",
    "finalSettlement afterSnapshot healthyFollowup", "receiptInput wireAndDom",
)
_COMMON_GAPS = ["productionAnchors", "joinedProjections", "reachability"]
_CONTRACT_SPANS = {
    "modelLaunch": (_M, 7, 15), "viewChecks": (_M, 128, 132),
    "publicationChecks": (_M, 106, 124), "joins": (_M, 33, 38),
    "fragmentScrub": (_SSN, 254, 262), "statusHead": (_SSN, 263, 285),
    "signedOutStatus": (_SSN, 354, 365), "orderedExclusion": (_SSN, 510, 535),
    "wipeAndRelease": (_SSN, 573, 579), "currentReceipt": (_SSN, 581, 589),
    "modelSharedCuts": (_M, 23, 38), "workerCustody": (_M, 84, 94),
    "completeAndAbort": (_SSN, 552, 571),
}
_FACTS = (
    (("initialTables", "empty"), ("first", "parse", "modelLaunch"), ("second", "ceremonyMount"),
     ("third", "preflight"), ("fourth", "exactBind"), ("fifth", "elect"),
     ("sixth", "publish"), ("seventh", "readyWorker"), ("eighth", "announce")),
    (("fragment", "empty"), ("scrubBeforeRequest", True, "fragmentScrub"), ("viewReady", True),
     ("statusIntent", "explicitSecureTop", "viewChecks"), ("activeViewTicket", 1),
     ("effect", "statusGet"), "/tables/snapshots/entries/12/before/tracked"),
    (("method", "GET", "statusHead"), ("target", "/api/v1/auth/status", "statusHead"),
     ("host", "localhost", "statusHead"), ("origin", "absent"), ("cookie", "absent"),
     ("fetchSite", "same_origin"), ("fetchMode", "same_origin"), ("fetchDest", "empty"),
     ("announcedBodyBytes", "0"), ("forbiddenFieldsPresent", False),
     ("selectorResult", "lifecycle_head"), ("selectorEffect", "none")),
    (("frameClass", "complete_zero"), ("selectorResult", "lifecycle_admitted"), ("selectorEffect", "none")),
    (("parkBeforeSubmit", True), ("submitBeforeTake", True), ("creditBefore", 0), ("creditAfter", 1)),
    (("actualTransferConsumptions", 1),),
    (("status", "signed_out", "signedOutStatus"), ("statusEffect", "none"), ("bindingStateUnchanged", True)),
    (("selectedVariant", "absent"), ("stageSucceeded", True), ("stagedOffset", "0")),
    (("fullCalls", 1), ("intervalStart", "0"), ("continuations", 0),
     ("freshFinalFence", True, "publicationChecks")),
    (("reverseRelease", True, "orderedExclusion"), ("releaseSucceeded", True)),
    (("resultConsumptions", 1), ("disposition", "Complete"), ("promotions", 0), ("nextActivations", 0)),
    (("returnBeforeCollection", True), ("creditBefore", 1), ("creditAfter", 0)),
    (("settlementBeforeCleanup", True), ("wipes", 1), ("releases", 1, "wipeAndRelease"),
     ("sessionCreations", 0), ("sessionDeletions", 0),
     "/tables/snapshots/entries/12/after/tracked", "/tables/cleanup/ordinary"),
    ("/expectations/entries/87", ("nextHeaders", "absent"), ("statusEnd", "signedOut"),
     ("activeViewTicket", 1), ("completeValidation", True, "currentReceipt"), ("detail", False),
     ("advisory", False), ("render", False), ("prompt", False), ("acceptsNext", False)),
)


def _clause_for_cut(spans, position):
    line = 205 + position
    return _citation(spans, (f"cut{position}", line, line), _PLAN)


def _ledger_expectations(spans, position):
    expected = []
    for item in _FACTS[position]:
        if isinstance(item, str):
            expected.append({"JsonPointer": _json_site(_case_site(item))})
            continue
        field, value, *authority = item
        clause = _clause_for_cut(spans, position)
        if authority:
            key = authority[0]
            path, first, last = _CONTRACT_SPANS[key]
            clause = _citation(spans, (key, first, last), Version(path, _MODEL_CONTRACT))
        tag = {int: "u32", str: "Id", bool: "bool"}[type(value)]
        if field in ("announcedBodyBytes", "stagedOffset", "intervalStart"):
            tag = "Wide"
        expected.append({"Fact": {"authority": clause, "field": field, "value": {"Known": {tag: value}}}})
    return expected


def _ledger_key(spans, cut):
    joins = _citation(spans, ("joins", 33, 38), Version(_M, _MODEL_CONTRACT))
    context = _citation(spans, ("root1222", 194, 201), _PLAN)
    known = {
        "route": "signedOut", "incarnation": "ownerA", "index": 0, "generation": "1",
        "request": "ticketStatus", "attempt": 1, "cut": cut, "frame": "framesignedOut",
        "start": "0", "intent": "intentA", "receipt": 1,
    }
    open_keys = {
        "loan": "loanIdentity", "end": "wireAndDom", "length": "wireAndDom",
        "staged": "stageAndSendClocks", "sendEnd": "stageAndSendClocks",
    }
    inapplicable = {
        "ceremony": "No ceremony for this route", "challenge": "No challenge for this route",
        "ceremonyEnd": "No ceremony deadline", "invitationEnd": "No invitation deadline",
        "sessionEnd": "No session deadline", "hash": "No session hash",
        "subject": "No bound subject", "credential": "No bound credential",
        "keyImage": "No bound credential", "slot": "No active or provisional slot",
        "kind": "No finish kind at this cut",
    }
    return {
        **{key: {"Known": value} for key, value in known.items()},
        **{key: {"Open": value} for key, value in open_keys.items()},
        **{key: {"NA": {"clause": joins, "reason": value}} for key, value in inapplicable.items()},
        "algorithm": {"NA": {"clause": context, "reason": "Algorithm names fixture context only"}},
    }


# Anchor sites and relations are independent of the shared edge keys in the
# directed inventory. A shared key is resolved only in the selected run.
_DIRECTED_SITES = {
    (0, "S"): ("missingFetch_run", tuple(range(9)), "Candidate"),
    (1, "V"): ("advisoryStatus_run", tuple(range(5)), "Candidate"),
    (2, "S"): ("missingFetch_run", (14,), "Candidate"),
    (3, "S"): ("missingFetch_run", (15,), "Candidate"),
    (4, "H"): ("writableReturn_run", (1, 2, 3, 4), ("Candidate", "Candidate", "Incompatible", "Incompatible")),
    (7, "P"): ("signedOut_run", (1,), "Incompatible"),
    (8, "S"): ("missingFetch_run", (16,), "Candidate"),
    (8, "P"): ("signedOut_run", (7,), "Incompatible"),
    (9, "P"): ("signedOut_run", (8,), "Incompatible"),
    (11, "H"): ("parkReturn_run", (8, 9), "Incompatible"),
    (13, "V"): ("advisoryStatus_run", (8, 9), "Incompatible"),
}

# First authored edge names for the shared prefixes, per the witness decoders.
# The remaining edges in each worked prefix are first authored in that run.
_SHARED_PREFIXES = {
    ("S", "missingFetch_run"): ("numericPublic_run:1",) + tuple(
        f"localPaste_run:{i}" for i in range(2, 9)
    ),
    ("V", "advisoryStatus_run"): tuple(f"emptyScrub_run:{i}" for i in range(1, 4)),
    ("H", "writableReturn_run"): tuple(f"parkReturn_run:{i}" for i in range(1, 5)),
}


def _edge_name(model, run, number):
    prefix = _SHARED_PREFIXES.get((model, run), ())
    return prefix[number - 1] if number <= len(prefix) else f"{run}:{number}"


_ANCHOR_GAPS = {
    (0, "S"): "launchWitness", (1, "V"): "documentDelivery",
    (2, "S"): "selectorSequence", (3, "S"): "selectorSequence",
    (4, "H"): "physicalHandoff loanIdentity", (5, "B"): "consumeLoan",
    (6, "B"): "statusAuthority", (7, "P"): "stageAuthority", (8, "P"): "sendProposal",
    (9, "P"): "releaseEvidence absenceLocks", (10, "B"): "consumePublication",
    (11, "H"): "collection", (12, "B"): "finalSettlement", (13, "V"): "receiptInput",
}

_LEAF_TYPES = {
    "str": str, "int": int, "bool": bool,
    "Set[int]": list, "Set[str]": list, "List[str]": list,
}
_STATE_RECORD = {"S": "s", "V": "view", "B": "s", "H": "s", "P": "s"}
_DELTA_RECORDS = {
    "S": (("input", "inp"), ("state", "s"), ("output", "out")),
    "V": (("input", "inp"), ("state", "view"), ("retiredBefore", "retiredBefore")),
    "B": (("input", "inp"), ("state", "s"), ("observed", "observed")),
    "H": (("input", "inp"), ("state", "s"), ("prior", "prior")),
    "P": (("input", "inp"), ("state", "s"), ("effect", "effect")),
}
_DIRECT_FIELDS = {
    "S": (), "V": ("effect", "priorActive"), "B": ("result", "effect"),
    "H": ("result", "effect"), "P": ("result",),
}


def _leaf(tag, value):
    _need(type(value) is _LEAF_TYPES[tag], "directedLeafType")
    if tag in ("Set[int]", "Set[str]", "List[str]"):
        kind = int if tag == "Set[int]" else str
        _need(all(type(item) is kind for item in value), "directedLeafType")
        if tag != "List[str]":
            frozen = frozenset(value)
            _need(len(value) == len(frozen), "directedDuplicateSetMember")
            return frozen
        return tuple(value)
    return value


def _initial_leaves(model, initial):
    values = {}
    types = {}

    def record(fields, node, prefix, ancestors):
        _need(type(fields) is list and type(node) is dict
              and {name for name, _ in fields} == node.keys(), "directedRecordShape")
        for name, tag in fields:
            path = prefix + name
            if tag in _LEAF_TYPES:
                _need(path not in values, "directedLeafDuplicate")
                types[path] = tag
                values[path] = _leaf(tag, node[name])
            else:
                _need(tag not in ancestors, "directedRecordCycle")
                record(model["types"][tag], node[name], path + ".", (*ancestors, tag))

    record(model["observables"], initial, "", ())
    _need(_same(list(values), model["comparisonOrder"]), "directedComparisonOrder")
    return types, values


def _literal_run(model, data, initial, types, run, last):
    """Read a bounded prefix of a nominal vector, including intervening rows."""
    _need(run in model["expected"]["nominal"], "directedNominal")
    key = model["key"]
    vector = data["vectors"][run]
    _need(type(vector) is list and 0 <= last <= len(vector), "directedSize")
    rows = [initial]
    for i in range(last):
        edge = data["edges"][vector[i]]
        _need(edge.get("mutation", "none") == "none", "directedMutation")
        previous = rows[-1]
        row = dict(initial)
        state_prefix = _STATE_RECORD[key] + "."
        row.update((field, value) for field, value in previous.items() if field.startswith(state_prefix))
        for name, member in _DELTA_RECORDS[key]:
            delta = edge[name]
            _need(type(delta) is dict, "directedDelta")
            prefix = member + "."
            for field, value in delta.items():
                path = field if key == "P" else prefix + field
                _need(path.startswith(prefix) and path in types, "directedDeltaField")
                row[path] = _leaf(types[path], value)
        for field in _DIRECT_FIELDS[key]:
            row[field] = _leaf(types[field], edge[field])
        if key == "V":
            _need(_same(row["priorActive"], previous["view.active"]), "directedViewPrior")
            retired = row["inp.ticket"] not in (0, previous["view.active"])
            base = previous if retired else initial
            _need(all(_same(row[field], base["view." + field.removeprefix("retiredBefore.")])
                      for field in row if field.startswith("retiredBefore.")), "directedRetiredView")
        if key == "H":
            _need(all(_same(row[field], previous["s." + field.removeprefix("prior.").replace(
                "lease.", "loan.", 1)]) for field in row if field.startswith("prior.")),
                  "directedCustodyPrior")
        rows.append(row)
    return rows


def _authority_leaves(record, prefix=""):
    for field, value in record.items():
        path = prefix + field
        if type(value) is dict:
            yield from _authority_leaves(value, path + ".")
        else:
            yield path, value


def _authority_rows(initial, state, entries, prior=None):
    """Expand the fixed model-source transcription without reading candidate data."""
    rows = [dict(_authority_leaves(initial))]
    prefix = state + "."
    for entry in entries:
        previous = rows[-1]
        row = rows[0].copy()
        row.update((field, value) for field, value in previous.items() if field.startswith(prefix))
        row.update(_authority_leaves(entry))
        if prior is not None:
            row.update(prior(previous))
        rows.append(row)
    return rows


# S account_selector.qnt: noLease/noSlot, cold and init (30–56), launch
# (81–130), browserLive and missingFetch_run, route/frame/send (346–483).
_SELECTOR_REFUSALS = (
    ("status_missing_site", "site", "absent"),
    ("status_missing_mode", "mode", "absent"),
    ("status_missing_dest", "dest", "absent"),
    ("status_duplicate_mode", "mode", "duplicate"),
    ("status_duplicate_dest", "dest", "duplicate"),
)


def _selector_authority():
    no_lease = dict(incarnation="na", generation=0, ticket=0, routeName="na")
    no_slot = dict(stage="idle", fixture="na", bodyKind="na", progress="zero", lease=no_lease)
    cold = dict(phase="cli", mountKind="na", worker="off", listener="none", controlHeld=False,
                incarnation="na", publication="absent", pinState="match", lost=False, failed=False,
                issued=0, slot=no_slot)
    operands = dict(op="init", arg="na", fixture="na", lockState="na", age="na",
                    released="na", leaseClass="na", offered=no_lease)
    output = dict(result="initialized", effect="none", progress="zero", handoff=no_lease,
                  priorLost=False, priorPublication="na", priorSlot=no_slot)
    entries = []
    for op, arg, result, state in (
        ("parse", "valid", "parsed", dict(phase="mount")),
        ("mount", "ceremony", "mounted", dict(phase="preflight", mountKind="ceremony")),
        ("preflight", "existing", "checked", dict(phase="bind")),
        ("bind", "exact", "bound", dict(phase="elect", listener="exact")),
        ("elect", "inc_a", "elected", dict(phase="publish", controlHeld=True, incarnation="inc_a")),
        ("publish", "commit", "published", dict(phase="announce", publication="ours")),
        ("worker", "started", "worker_started", dict(worker="running")),
        ("announce", "sent", "ready_numeric", dict(phase="live")),
    ):
        observed = dict(result=result)
        if op == "preflight":
            observed["effect"] = "read_only_preflight"
        if op == "publish":
            observed["priorPublication"] = "absent"
        entries.append(dict(s=state, inp=dict(op=op, arg=arg), out=observed))
    for fixture, _, _ in _SELECTOR_REFUSALS:
        entries.append(dict(inp=dict(op="route", fixture=fixture), out=dict(result="route_refused")))
    lease = dict(incarnation="inc_a", generation=1, ticket=1, routeName="status")
    framing = dict(no_slot, stage="framing", fixture="status", lease=lease)
    sending = dict(framing, stage="sending", bodyKind="complete_zero")
    entries.extend((
        dict(s=dict(issued=1, slot=framing), inp=dict(op="route", fixture="status"),
             out=dict(result="lifecycle_head")),
        dict(s=dict(slot=sending), inp=dict(op="frame", arg="complete_zero", fixture="status"),
             out=dict(result="lifecycle_admitted", handoff=lease)),
        dict(s=dict(slot=no_slot), inp=dict(op="send", arg="complete", fixture="status",
                                           lockState="checked", age="before", released="ok",
                                           leaseClass="exact", offered=lease),
             out=dict(result="complete", effect="lifecycle_bytes", progress="full", priorSlot=sending)),
    ))
    return _authority_rows(dict(s=cold, inp=operands, out=output), "s", entries)


def _selector_heads(directed):
    # headOf/statusHead and the five individual replacements (215–223, 281–289).
    head = dict(parseStatus="parsed", loopback=True, host="localhost", origin="absent",
                routeName="status", target="literal", verb="GET", site="same_origin",
                mode="same_origin", dest="empty", extra="absent", media="na",
                announced="zero", cookie="absent")
    heads = directed["S"]["heads"]
    for number, (fixture, field, value) in enumerate(_SELECTOR_REFUSALS, 9):
        _need(_same(heads.get(fixture), {**head, field: value}), "directedSelectorHead",
              _CEREMONY, _FIRST, position=number)
    _need(_same(heads.get("status"), head), "directedSelectorHead", _CEREMONY, _FIRST, position=14)


# V account_view.qnt: cold/init, openPage, statusPending and advisoryStatus_run.
# All callback tickets in this prefix are current in V's own history.
def _view_authority():
    cold = dict(phase="cold", fragment="na", scrubResult="na", issued=0, active=0, intent="na",
                invitation=False, frame="na", optionsSchema="na", nextPending=False, nextAccepted=0,
                loginHeaders=frozenset(), detail="na", advisory="na", rendered=0, outcome="na")
    initial = dict(inp=dict(op="init", ticket=0, choice="na"), view=cold, effect="none",
                   priorActive=0, retiredBefore=cold)
    first = dict(cold, phase="status", scrubResult="removed", issued=1, active=1,
                 intent="status", outcome="pending")
    entries = []
    for op, ticket, choice, state, effect in (
        ("capture", 0, "empty", dict(fragment="empty"), "replaceHistory"),
        ("scrub", 0, "removed", dict(cold, phase="scrubbed", scrubResult="removed",
                                     outcome="scrubbed"), "none"),
        ("ready", 0, "na", dict(phase="idle"), "none"),
        ("status", 0, "explicitSecureTop", first, "statusGet"),
        ("headers", 1, "canonical", dict(frame="headers", nextPending=True), "none"),
        ("statusEnd", 1, "userV", dict(phase="settled", frame="complete", nextPending=False,
                                      advisory="userV", rendered=1, outcome="advisory"), "render"),
        ("status", 0, "explicitSecureTop", dict(first, issued=2, active=2), "statusGet"),
        ("headers", 2, "absent", dict(frame="headers"), "none"),
        ("statusEnd", 2, "signedOut", dict(phase="settled", frame="complete",
                                          outcome="signedOut"), "none"),
    ):
        entries.append(dict(inp=dict(op=op, ticket=ticket, choice=choice), view=state, effect=effect))
    return _authority_rows(initial, "view", entries,
                           lambda previous: {"priorActive": previous["view.active"]})


# B account_binding.qnt 6–89 supplies standalone initialization for the
# declared comparison order. The worked cuts retain their SourceOnly and GapRef records.
def _binding_authority():
    no_lease = dict(incarnation=0, generation=0, ticket="none", slotId=0)
    no_subject = dict(uuid="none", credential="none", algorithm="none", keyBytes="none",
                      keyLength="none", backup="none", enabled=False, counter=0)
    subject = dict(no_subject, uuid="U", credential="K", algorithm="ES256", keyBytes="K",
                   keyLength="expected", backup="eligible", enabled=True)
    ceremony = dict(kind="none", challenge="none", lease=no_lease)
    work = dict(phase="idle", ceremonyId="none", ceremony=ceremony, snapshot=no_subject,
                asserted=0, hash="none")
    slot = dict(phase="empty", hash="none", kind="none", lease=no_lease, subject=no_subject)
    cold = dict(incarnation=1, owner="exact", stopped=False, ceremonyA=ceremony, ceremonyB=ceremony,
                started=frozenset(), consumed=frozenset(), committed=frozenset(), redemptions=0,
                invite="exact", inviteAge="before", registered=False, stored=subject, subject=subject,
                work=work, highWater=0, slot=slot, rowA="absent", rowB="absent")
    operands = dict(op="init", ceremonyId="none", challenge="none", kind="none", route="none",
                    rawClass="none", lease=no_lease, hash="none", counter=-1, ceremonyTime="none",
                    inviteTime="none", sessionTime="none", storeLock="none", dbLock="none",
                    hostLock="none", fault="none", population="none")
    evidence = dict(incarnation=0, owner="none", stopped=False, took=False, priorCommits=0,
                    priorRedemptions=0, invite="none", verified=no_subject, liveSubject=no_subject,
                    asserted=-1, slot=slot, highWater=0, row="none")
    return dict(_authority_leaves(dict(s=cold, inp=operands, result="initialized", effect="none",
                                       observed=evidence)))


# H account_handoff.qnt: init and preceding, borrowed and parkReturn_run.
# writableReturn_run uses only the shared first four operations here.
def _handoff_authority():
    no_lease = dict(incarnation=0, slotIndex=0, generation=0, ticket=0)
    first = dict(incarnation=1, slotIndex=1, generation=1, ticket=1)
    cold = dict(phase="cold", owner="vacant", socketOpen=False, incarnation=0, generation=0,
                highTicket=0, loan=no_lease, retired=no_lease, credits=0, route="na",
                subject="na", pollKind="na", returnKind="na", workNotice=False,
                returnNotice=False, cancelled=False, logoutPhase="none", logoutSubject="na")
    operands = dict(op="init", lease=no_lease, route="na", subject="na", pollKind="na",
                    capacity="na", wake="na", schedule="na", returnKind="na", startup="na",
                    stopCause="na", lockKind="na", clockKind="na")
    preceding = dict(phase="cold", owner="vacant", lease=no_lease, credits=0, socketOpen=False,
                     cancelled=False, logoutPhase="none", logoutSubject="na", route="na", subject="na")
    initial = dict(s=cold, inp=operands, prior=preceding, result="initialized", effect="none")

    def prior(previous):
        return {"prior." + field: previous["s." + field.replace("lease.", "loan.", 1)]
                for field, _ in _authority_leaves(preceding)}

    entries = (
        (dict(op="start", lease=dict(no_lease, incarnation=1), startup="ready"),
         dict(phase="live", incarnation=1), "ready", "announce"),
        (dict(op="openSocket"), dict(owner="reactor", socketOpen=True, generation=1, pollKind="head"),
         "opened", "openSocket"),
        (dict(op="submit", lease=first, route="status", subject="U", pollKind="head",
              capacity="room", wake="sent"),
         dict(owner="queued", loan=first, credits=1, highTicket=1, route="status", subject="U",
              workNotice=True), "notified", "loan"),
        (dict(op="take", lease=first, schedule="signal"), dict(owner="worker", workNotice=False),
         "taken", "take"),
        (dict(op="access", lease=first), {}, "accessed", "workerAccess"),
        (dict(op="expireSocket", clockKind="equal"), {}, "borrowed", "none"),
        (dict(op="openSocket"), {}, "occupied", "none"),
        (dict(op="handback", lease=first, returnKind="complete", wake="sent"),
         dict(owner="returned", returnKind="complete", returnNotice=True), "notified", "handback"),
        (dict(op="collect", lease=first, schedule="signal"),
         dict(owner="reactor", loan=no_lease, retired=first, credits=0, route="na", subject="na",
              pollKind="complete", returnKind="na", returnNotice=False), "complete", "collect"),
    )
    return _authority_rows(initial, "s", (dict(s=s, inp=inp, result=result, effect=effect)
                                          for inp, s, result, effect in entries), prior)


# P account_publication.qnt: init, signedOut_run, databaseCut and hostCut.
# The two-byte extent and lock stack are facts of this unmapped analogue.
def _publication_authority():
    cold = dict(phase="idle", route="none", identity="none", work="none", locks=(),
                fact="exact", owner="exact", lost=False, pendingLoss=False, enteredAfterLoss=False,
                age=0, sendAge=0, ceremonyTime=0, inviteTime=0, sessionTime=0, offset=0,
                slotState="empty", nextState="empty", committed=False, issuedRow=False,
                bystanderRow=True, debtHash="none", retired=False, delivered=False,
                optionsPending=False, cleanupDeferred=False, cutResult="none")
    operands = dict(op="init", route="na", identity="na", mapping="na", observed="na",
                    resource="na", fault="na", syscall="na")
    effect = dict(bytes=0, durable="none", hash="none", acquired="none", released=(), priorLocks=(),
                  releaseResult="na", priorOffset=0, priorAge=0, priorSendAge=0, priorRow=False,
                  priorDebt="none")
    locks = ("database", "host", "exclusion")
    entries = [
        dict(inp=dict(op="selectRoute", route="signedOut", identity="first", mapping="unmapped"),
             s=dict(phase="ready", route="signedOut", identity="first", work="stage"), result="Selected"),
        dict(inp=dict(op="stage", fault="ok"), s=dict(work="send"), result="Staged"),
        dict(inp=dict(op="begin"), s=dict(phase="acquire"), result="Acquiring"),
    ]
    for depth, resource in enumerate(locks, 1):
        entries.append(dict(inp=dict(op="acquire", resource=resource, fault="ok"),
                            s=dict(locks=locks[:depth], phase="cut" if depth == len(locks) else "acquire"),
                            result="Acquired", effect=dict(acquired=resource)))
    entries.extend((
        dict(inp=dict(op="effect", syscall="full"), s=dict(phase="release", offset=2, cutResult="Full"),
             result="Full", effect=dict(bytes=2)),
        dict(inp=dict(op="release", fault="ok"),
             s=dict(phase="done", work="none", locks=(), cutResult="none", delivered=True),
             result="Complete", effect=dict(released=locks[::-1], priorLocks=locks,
                                            releaseResult="ok", priorOffset=2)),
    ))
    return _authority_rows(dict(s=cold, inp=operands, result="Initialized", effect=effect), "s", entries)


def _check_authority_rows(key, run, actual, expected, types):
    _need(tuple(types) == tuple(expected[0]), "directedAuthorityOrder", _CEREMONY, _FIRST, field=key)
    tags = {str: "str", int: "int", bool: "bool", tuple: "List[str]", frozenset: "Set[str]"}
    for field, value in expected[0].items():
        tag = "Set[int]" if field in ("view.loginHeaders", "retiredBefore.loginHeaders") else tags[type(value)]
        _need(types[field] == tag, "directedAuthorityType", _CEREMONY, _FIRST, field=f"{key}/{field}")
    _need(len(actual) == len(expected), "directedAuthoritySize", _CEREMONY, _FIRST, field=run)
    for number, (row, authority) in enumerate(zip(actual, expected)):
        for field, value in authority.items():
            _need(_same(row[field], value), "directedAuthorityLeaf", _CEREMONY, _FIRST,
                  position=number, field=f"{run}/{field}")


def _directed_facts(directed, layout):
    models = layout["models"]
    _need(_same([(row["key"], len(row["comparisonOrder"])) for row in models],
                list(zip(_GROUP_ORDER, (47, 37, 137, 55, 48)))), "comparisonOrders")
    runs = {}
    layouts = {}
    for model in models:
        key = model["key"]
        data = directed[key]
        types, initial = _initial_leaves(model, data["initRow"])
        layouts[key] = types
        if key == "B":
            _check_authority_rows(key, "B/init", [initial], [_binding_authority()], types)
        for run in dict.fromkeys(run for (_, actor), (run, _, _) in _DIRECTED_SITES.items() if actor == key):
            last = max(max(rows) for (_, actor), (name, rows, _) in _DIRECTED_SITES.items()
                       if actor == key and name == run)
            runs[key, run] = _literal_run(model, data, initial, types, run, last)
    selector = runs["S", "missingFetch_run"]
    _need(_same([row["inp.op"] for row in selector[:9]],
                "init parse mount preflight bind elect publish worker announce".split())
          and _same([row["out.result"] for row in selector[9:14]], ["route_refused"] * 5)
          and _same([row["out.result"] for row in selector[14:]],
                    ["lifecycle_head", "lifecycle_admitted", "complete"])
          and _same([row["out.effect"] for row in selector[9:16]], ["none"] * 7)
          and _same([selector[15]["out.handoff." + name]
                     for name in ("incarnation", "generation", "ticket", "routeName")],
                    ["inc_a", 1, 1, "status"]), "directedSelectorFacts")
    view = runs["V", "advisoryStatus_run"]
    _need(_same([row["inp.op"] for row in view],
                "init capture scrub ready status headers statusEnd status headers statusEnd".split())
          and _same([view[i]["inp.choice"] for i in (1, 2, 4, 6, 8, 9)],
                    ["empty", "removed", "explicitSecureTop", "userV", "absent", "signedOut"])
          and _same([view[4]["view.active"], view[4]["effect"], view[8]["inp.ticket"], view[9]["inp.ticket"]],
                    [1, "statusGet", 2, 2]), "directedViewFacts")
    loan = runs["H", "writableReturn_run"]
    _need(_same([row["inp.op"] for row in loan], "init start openSocket submit take".split())
          and _same([loan[3]["inp.lease." + name]
                     for name in ("incarnation", "slotIndex", "generation", "ticket")], [1, 1, 1, 1])
          and _same(loan[3]["inp.subject"], "U"), "directedLoanFacts")
    handback = runs["H", "parkReturn_run"]
    _need(_same([row["inp.op"] for row in handback[5:]],
                "access expireSocket openSocket handback collect".split()), "directedHandbackFacts")
    publication = runs["P", "signedOut_run"]
    _need(_same([publication[1]["inp.route"], publication[1]["inp.mapping"],
                 publication[7]["result"], publication[8]["result"], publication[8]["effect.releaseResult"]],
                ["signedOut", "unmapped", "Full", "Complete", "ok"]),
          "directedPublicationFacts")
    custody = _handoff_authority()
    for key, run, expected in (
        ("S", "missingFetch_run", _selector_authority()),
        ("V", "advisoryStatus_run", _view_authority()),
        ("H", "writableReturn_run", custody[:5]),
        ("H", "parkReturn_run", custody),
        ("P", "signedOut_run", _publication_authority()),
    ):
        _check_authority_rows(key, run, runs[key, run], expected, layouts[key])
        vector = directed[key]["vectors"][run]
        for number in range(1, len(expected)):
            _need(_same(vector[number - 1], _edge_name(key, run, number)), "directedAuthorityEdge",
                  _CEREMONY, _FIRST, position=number, field=run)
    _selector_heads(directed)


def _anchors(spans, directed, position, model):
    site = (position, model)
    expected = []
    if site in _DIRECTED_SITES:
        run, numbers, relation = _DIRECTED_SITES[site]
        vector = directed[model]["vectors"][run]
        for i, number in enumerate(numbers):
            edge = {"Init": None}
            if number:
                label = _at(vector, number - 1, "anchorIndex", _CEREMONY, _FIRST)
                name = _edge_name(model, run, number)
                _need(_same(label, name) and name in directed[model]["edges"],
                      "anchorEdge", _CEREMONY, _FIRST, position=position)
                edge = {"Id": name}
            expected.append({"Directed": {
                "relation": relation if type(relation) is str else relation[i],
                "row": {"model": model, "run": run, "index": number, "edge": edge},
            }})
    if site == (6, "B"):
        binding = Version("odin/webauth/account_binding.qnt", _MODELS)
        operands = dict.fromkeys(
            "ceremonyId ceremonyTime challenge dbLock fault hash inviteTime kind population".split(),
            "none",
        )
        operands.update({
            "counter": -1, "hostLock": "acquired", "storeLock": "acquired",
            "lease": {"generation": 0, "incarnation": 0, "slotId": 0, "ticket": "none"},
            "op": "status", "route": "status", "rawClass": "absent", "sessionTime": "before",
        })
        expected.extend({"SourceOnly": {"clause": _citation(spans, span, binding),
                                        "model": "B", "operands": operands}}
                        for span in (("bindingCookieStep", 750, 755), ("bindingStatus", 382, 396)))
    if site == (10, "B"):
        binding = Version("odin/webauth/account_binding.qnt", _MODELS)
        expected.append({"Unrelated": {
            "clause": _citation(spans, ("bindingDelivery", 363, 375), binding),
            "reason": "ProvisionalFinishRequired",
        }})
    expected.extend({"GapRef": gap} for gap in _ANCHOR_GAPS.get(site, "").split())
    if not expected:
        label = dict(zip(_GROUP_ORDER, ("Selector", "Client", "Binding", "Custody", "Publication")))[model]
        expected.append({"Unrelated": {
            "clause": _clause_for_cut(spans, position),
            "reason": "No" + label + "CutAtThisPosition",
        }})
    return {"model": model, "refs": expected}


# Worked example, join-plan 194–219. Origins remain local to root 1222.
_WORKED_CASE = Case("ceremony_matrix/joined/ES256/login/signedOut/absent/complete", _FIRST,
                    "join/ceremony_matrix/signedOut/ES256/login/absent/complete")
_WORKED_OFFERS = (
    ("S", "launch", "empty"), ("V", "request", "intentA"), ("S", "head", "admitted"),
    ("S", "frame", "complete"), ("H", "loan", "exactTuple"), ("B", "consumeLoan", "once"),
    ("B", "status", "absent"), ("P", "stage", "ownedFrame"), ("P", "first", "fullBytes"),
    ("P", "release", "success"), ("B", "settlePublish", "Complete"), ("H", "handback", "matching"),
    ("B", "cleanup", "wipeAndRelease"), ("V", "receipt", "validated"),
)
_WORKED_VARIANT = _case_site("/inputs/entries/1047/variant")

# Join-plan 205–218, 281–322, 331, 344–356 and 379–396; each row lists the
# cut-specific obligations in order after the three common occurrence gaps.
# The source-only B clauses and the model vector sites identify references
# with open obligations, without supplying a cross-model execution witness.
_WORKED_OFFER_GAPS = (
    (  # 0: launch
        ("MissingHook", "emptyLaunchReadyAndAnnouncement", Span(_PLAN, 205, 205)),
        ("OutsideProjection", "selectorSerialAndTwoAllocationLimit", Span(_PLAN, 281, 296)),
    ),
    (  # 1: request
        ("MissingHook", "documentDeliveryAndScrub", Span(_PLAN, 205, 206)),
        ("OutsideProjection", "independentDocumentLaunchAndSend", Span(_PLAN, 281, 296)),
        ("Unresolved", "currentIntentAndCallbackTicketAfterScrub", Span(_CEREMONY_CONTRACT, 128, 132)),
    ),
    (  # 2: head
        ("Unspecified", "exactOriginMetadataAndCookieAdmission", Span(_PLAN, 318, 322),
         (Site(_CASES, "/head_matrix/cases/rows/2326/6/0"), _case_site("/inputs/entries/1047"))),
    ),
    (  # 3: frame
        ("Unspecified", "exactBodyAndFrameBoundary", Span(_PLAN, 318, 322),
         (_case_site("/inputs/entries/1047/variant/frameID"),)),
        ("MissingExample", "frameDecisionSourcePossibility", Span(_SELECTOR, 385, 403)),
    ),
    (  # 4: loan
        ("MissingHook", "parkSubmitTakeAndRealLease", Span(_PLAN, 298, 304)),
        ("Incompatible", "modeledHandoffSubjectTicketAndPhysicalIndexNeedRefinement", Span(_PLAN, 281, 296),
         tuple(Site(_ADVERSARIAL, f"/H/vectors/writableReturn_run/{i}") for i in (0, 1, 2, 3))),
    ),
    (  # 5: consumeLoan
        ("MissingExample", "uniqueLoanConsumption", Span(_PLAN, 298, 304)),
        ("Unresolved", "matchHeadFrameAndLoanBeforeUniqueConsumption", Span(_PLAN, 298, 304),
         tuple(_case_site(f"/tables/stepRows/entries/1222/{i}") for i in (2, 3, 4))),
    ),
    (  # 6: status
        ("Unresolved", "priorPopulationWithoutLiveMappingOrAdoption", Span(_PLAN, 331, 331)),
        ("MissingExample", "sourceOnlyAbsentStatusDecision", Span(_BINDING, 382, 396)),
        ("MissingExample", "sourceOnlyCookieOperands", Span(_BINDING, 750, 755)),
    ),
    (  # 7: stage
        ("MissingHook", "checkedStagingOfImmutableOwnedFrame", Span(_PLAN, 305, 310)),
        ("OutsideProjection", "publicationSingleSelectionAndImportedState", Span(_PLAN, 281, 296)),
        ("Incompatible", "routeSelectionAndReachableStaging", Span(_PLAN, 331, 331),
         (Site(_ADVERSARIAL, "/P/vectors/signedOut_run/0"),)),
    ),
    (  # 8: first
        ("MissingHook", "matchingCustodyAndCurrentFenceAtEffect", Span(_PLAN, 298, 308)),
        ("Unresolved", "exactLocksImageClockAndReverseUnwindAtEffect", Span(_CEREMONY_CONTRACT, 120, 124)),
        ("Unresolved", "winningLossLatchAndLogoutPriority", Span(_CEREMONY_CONTRACT, 94, 94)),
        ("MissingHook", "perAttemptPublicationProposal", Span(_PLAN, 298, 304)),
        ("MissingHook", "actualDecisionVersusOfferedSend", Span(_PLAN, 305, 310)),
        ("Unspecified", "wireIntervalAndAcceptedPrefixAtAttempt", Span(_PLAN, 344, 356),
         (_case_site("/inputs/entries/1047/variant/offset"),)),
    ),
    (  # 9: release
        ("MissingHook", "exactReverseReleaseResult", Span(_PLAN, 306, 311)),
        ("Incompatible", "routePublicationResultAndRelease", Span(_PLAN, 331, 331),
         (Site(_ADVERSARIAL, "/P/vectors/signedOut_run/6"), Site(_ADVERSARIAL, "/P/vectors/signedOut_run/7"))),
    ),
    (  # 10: settlePublish
        ("Unresolved", "actualPublicationResultConsumedOnce", Span(_PLAN, 185, 190)),
        ("Unresolved", "noSecondEffectAndNoPromotionOnAbortOrPending", Span(_PLAN, 302, 312)),
        ("Unresolved", "localResultOrderVersusHeadDeliveryBranch", Span(_CENSUS_PLAN, 255, 258),
         (Site(_CASES, "/head_matrix/joins/signedOut/cut_order"),
          Site(_CASES, "/head_matrix/joins/signedOut/delivery_branches/nominal"))),
    ),
    (  # 11: handback
        ("MissingHook", "matchingCollectionAndCreditRelease", Span(_PLAN, 306, 316)),
        ("Incompatible", "handbackReferenceFollowsInterveningProbes", Span(_PLAN, 216, 216),
         (Site(_ADVERSARIAL, "/H/vectors/parkReturn_run/7"), Site(_ADVERSARIAL, "/H/vectors/parkReturn_run/8"))),
        ("Unresolved", "distinctFinalSettlementAfterCollection", Span(_PLAN, 185, 190)),
    ),
    (  # 12: cleanup
        ("MissingHook", "wipeAndReleaseOnceWithOriginalAllocator", Span(_PLAN, 309, 312)),
        ("MissingHook", "drainAndJoinBeforeFreeOnStop", Span(_CEREMONY_CONTRACT, 88, 94)),
    ),
    (  # 13: receipt
        ("MissingHook", "independentReceiptAndCurrentCallback", Span(_PLAN, 379, 396)),
        ("OutsideProjection", "viewIntentBoundAndMissingReceiptOrdinal", Span(_PLAN, 281, 296),
         (_case_site("/inputs/entries/1047/variant/receiptOrdinal"),)),
        ("Incompatible", "routeSpecificBrowserCallbackAndValidation", Span(_PLAN, 331, 331),
         (Site(_ADVERSARIAL, "/V/vectors/advisoryStatus_run/7"),
          Site(_ADVERSARIAL, "/V/vectors/advisoryStatus_run/8"))),
        ("Unspecified", "exactHeadersChunksSchemaAndDom", Span(_PLAN, 379, 396)),
        ("Unresolved", "promptAdvisoryDetailNextAndUsabilityObservedSeparately", Span(_PLAN, 379, 383)),
    ),
)


def _same_worked_record(actual, expected):
    # Dataclass equality alone accepts a boolean in an integer field.
    if type(actual) is not type(expected):
        return False
    if type(expected) is tuple:
        return len(actual) == len(expected) and all(map(_same_worked_record, actual, expected))
    if is_dataclass(expected):
        return all(_same_worked_record(getattr(actual, field.name), getattr(expected, field.name))
                   for field in fields(expected))
    return actual == expected


def _ledger_cuts(history, segment, spans, directed):
    cuts = history["cuts"]
    join = _WORKED_CASE.join
    use = segment.use
    _need(type(cuts) is list, "ledgerCuts", _CEREMONY, _FIRST, use=use)
    _need(len(segment.steps) == len(_WORKED_OFFERS), "workedOfferCount", _CEREMONY, _FIRST, use=use)
    input_site = _case_site("/inputs/entries/1047")
    join_site = join.replace("/", "~1")
    expected_use = Use(join, (join,))
    expectations = zip(_WORKED_OFFERS, _WORKED_OFFER_GAPS, strict=True)
    for i, ((actor, name, offered), gaps) in enumerate(expectations):
        _need(i < len(cuts), "ledgerMissingCut", _CEREMONY, _FIRST, use=use, position=i)
        path = f"/tables/stepRows/entries/1222/{i}"
        local = Local(_WORKED_CASE, i, 0, actor, name, _case_site(path))
        cut_ref = _case_site(f"/joins/{join_site}/cutRefs/{i}")
        fault = _case_site(path + "/6")
        expectation = _case_site("/expectations/entries/87" if i == 13 else path + "/8")
        obligations = (
            GapAt(expected_use, fault, i, "MissingHook", "productionBarrierAndFaultOccurrence",
                  Span(Version(_SSN, _MODEL_CONTRACT), 760, 769), (cut_ref,)),
            GapAt(expected_use, cut_ref, i, "OutsideProjection", "perOccurrenceIdentityRefinement",
                  Span(_PLAN, 281, 296), (_WORKED_VARIANT,)),
            GapAt(expected_use, expectation, i, "Unresolved", "exactObservationAtItsOwnOccurrence",
                  Span(_PLAN, 305, 312)),
            *(GapAt(expected_use, local.pointer, i, *gap) for gap in gaps),
        )
        expected_offer = Offer(expected_use, local, cut_ref, i, i, input_site, fault,
                               offered, expectation, _WORKED_VARIANT, obligations)
        _need(_same_worked_record(segment.steps[i], expected_offer),
              "workedOffer", _CEREMONY, _FIRST, use=use, position=i)
        cut = cuts[i]
        expected = {
            "sequence": i, "local": _local_record(local), "arrival": i, "release": i,
            "input": _json_site(input_site),
            "key": _ledger_key(spans, name),
            "produces": [port for producer, port, _ in _PORTS if producer == i],
            "consumes": [_ref(join, producer, port)
                         for producer, port, consumer in _PORTS if consumer == i],
            "expected": _ledger_expectations(spans, i),
            "gaps": (_COMMON_GAPS[:2] if i == 13 else _COMMON_GAPS) + _CUT_GAPS[i].split(),
            "anchors": [_anchors(spans, directed, i, model) for model in _GROUP_ORDER],
        }
        _need(type(cut) is dict and cut.keys() == expected.keys(), "ledgerCutFields",
              _CEREMONY, _FIRST, use=use, position=i)
        for field, literal in expected.items():
            _need(_same(cut[field], literal), "ledgerCut", _CEREMONY, _FIRST,
                  use=use, position=i, field=field)
    _need(len(cuts) == 14, "ledgerExtraCut", _CEREMONY, _FIRST, use=use, position=14)


_HEAD_CASE = Case("head_matrix/cookie/status/absent/absent", 2326, "signedOut")
_PUBLICATION_CASE = Case("publication_matrix/signedOut/absence_clean/before/first/full", 44503, 48847)
_CUSTODY_CASE = Case("custody_matrix/join/signedOut/first/attemptWins", 4166,
                     "custodyJoin/route/signedOut/first/attemptWins")
_INSTALLED_CASE = Case("installed_matrix/joined/signedOut/ES256/complete", 232,
                       "installed_matrix/joined/signedOut/ES256/complete")
_PUBLICATION_PARTNERS = (
    (0, "Setup", 0, "S", "complete-current-frame", 3, "SetupSegmentOneAdmission"),
    (1, "Setup", 1, "H", "loan", 4, "SetupSegmentOneLoan"),
    (2, "Setup", 2, "B", "consume-once", 5, "SetupSegmentOneConsumption"),
    (3, "Setup", 3, "B", "selectStatus", 6, "SetupSegmentOneSelection"),
    (8, "Target", 4, "P", "acquireOnce", 8, "AttemptAcquisitionComparisonOnly"),
    (9, "Target", 5, "P", "finalFence", 8, "FinalFenceComparisonOnly"),
    (10, "Target", 6, "P", "targetSyscall", 8, "SyscallComparisonOnly"),
    (11, "Target", 7, "P", "release", 9, "ReleaseComparisonOnly"),
    (12, "Target", 8, "B", "consumePResultOnce", 10, "ResultConsumptionComparisonOnly"),
    (13, "Target", 9, "H", "handback", 11, "HandbackComparisonOnly"),
    (14, "Target", 10, "B", "settle", 12, "SeparateSettlementBeforeCleanup"),
    (15, "Receipt", 1, "V", "independent-browser-event", 13, "IndependentReceiptAuthorityOpen"),
    (16, "Cleanup", 0, "B", "release-then-settlement-and-exact-cleanup", 12,
     "IndependentCleanupComparisonOnly"),
)

# cases.json publication_matrix/expectations/12699 in dictionaryColumns order.
# Open markers remain observations of the pinned table, with authority still owed.
_PUBLICATION_OBSERVATION = {
    "attemptReturn": "Complete",
    "finalSettlement": "Complete",
    "reason": "none",
    "httpOrClose": ["target-frame", 0, 0, 0],
    "acceptedInterval": ["start", "end"],
    "cumulativePrefix": "end",
    "independentReceiptAndRenderFlags": [
        ["open", "receiptBranch"], ["open", "receiptBranch"], ["open", "receiptBranch"], 0,
    ],
    "counts": {
        "accountLifecycle": 1,
        "accountReadC": 0,
        "accountWriteC": 0,
        "completeDelivery": 1,
        "counterCommit": 0,
        "credentialEnroll": 0,
        "freshResolution": 0,
        "graphql": 0,
        "healthyDistinctCaseControl": 1,
        "healthyHealthFetch": 1,
        "instanceDispatch": 0,
        "invitationConsume": 0,
        "neverPerformed": {
            "CSpends": 0,
            "CWriterAcquire": 0,
            "adoptPriorProcessRow": 0,
            "alterBystanderByTarget": 0,
            "applyOfferedResultWhenPrevented": 0,
            "pollWhileLocked": 0,
            "protectedByteAfterWinningFence": 0,
            "resumeOldFrameAfterInvalidation": 0,
            "stagedBodyInRefusal": 0,
        },
        "nextActivation": 0,
        "nextProtectedSendAfterWinningEvent": 0,
        "ordinaryFallback": 0,
        "preventedTarget": 0,
        "priorSend": 0,
        "promotion": 0,
        "routeSessionDelete": 0,
        "sessionInsert": 0,
        "successfulCleanupDelete": 0,
        "targetAcceptedProtectedBytes": ["exact-interval", "start", "end"],
        "targetBarrierAfter": 0,
        "targetBarrierBefore": 1,
        "targetOutcome": "full",
        "targetSend": 1,
        "terminalAbort": 0,
        "workerDispatch": 0,
    },
    "stagePriorTargetEventClocksNs": ["2000000000", "2500000000", "3000000000", "3000000000"],
    "acquiredLocks": ["open", "absenceLocks"],
    "reverseRelease": ["open", "absenceLocks"],
    "release": "ok",
    "freshResolution": [0, "none", 0],
    "continuation": ["none", 0],
    "partialRender": "noPartialRender",
    "openItems": ["absenceLocks", "dom", "faultAnchors", "fixtureBytes",
                  "projectionRows", "rawSyntax", "receiptBranch"],
}


def _partner(family, case, section, position, actor, cut, pointer, reason, target, join, relation):
    tag = "Index" if type(case.join) is int else "Id"
    return {
        "local": {"case": _case_record(family, case, tag), "section": section, "position": position,
                  "occurrence": 0, "actor": actor, "cut": cut,
                  "pointer": _json_site(Site(_CASES, pointer))},
        "target": _ref(join, target, "self"), "reason": reason, "relation": relation,
    }


def _head_partner_input(head):
    # Ssn 263–285 and join-plan cuts 2–3. Compare header cardinality as
    # well as the classes. The synthetic localhost port remains byte-pinned.
    inputs = head["inputs"]
    fields = "peer host_fields origin_fields site_fields mode_fields dest_fields extra_header".split()
    fields += ["json_media_fields", "launch_csrf", "cookie", "method", "target", "frame", "body",
               "boundary"]
    _need(_same(inputs["columns"], fields), "headPartnerInputColumns", _HEAD, 2326)
    row = inputs["rows"]["17"]
    _need(type(row) is list and len(row) == len(fields), "headPartnerInput", _HEAD, 2326)
    host = row[1]
    _need(type(host) is list and len(host) == 1 and type(host[0]) is str
          and re.fullmatch(r"localhost:[1-9][0-9]{0,4}", host[0]) is not None
          and int(host[0].split(":")[1]) <= 65535, "headPartnerInput", _HEAD, 2326, field="host_fields")
    for field, value in (
        ("peer", "loopback"), ("origin_fields", []), ("site_fields", ["same-origin"]),
        ("mode_fields", ["same-origin"]), ("dest_fields", ["empty"]), ("extra_header", "none"),
        ("launch_csrf", "absent"), ("cookie", "absent"), ("method", "GET"),
        ("target", "/api/v1/auth/status"), ("frame", ["none", "absent", 0, "complete", 0, "absent"]),
        ("body", "absent"),
    ):
        _need(_same(row[fields.index(field)], value), "headPartnerInput", _HEAD, 2326, field=field)


def _publication_partner_observations(tables):
    # join-plan 248–258 and the publication exclusion/settlement clauses.
    # Separate operands attached to the target cuts from cleanup and receipt.
    step = tables["steps"][23491]
    _need(type(step) is list and len(step) == 3 and _same(step[0], 0) and _same(step[2], 12699),
          "publicationPartnerExpectation", _PUBLICATION, 44503)
    refs = step[1]
    _need(type(refs) is list and len(refs) == 11, "publicationPartnerSteps", _PUBLICATION, 44503)
    clocks = _PUBLICATION_OBSERVATION["stagePriorTargetEventClocksNs"]
    target = (
        ["H", "handoff", "worker", "parked", 1],
        ["barrier", "before", "arrive"],
        ["inject", ["clean", "before", "none", "exact", "clean", 1, clocks]],
        ["barrier", "before", "release", "target-syscall"],
        ["P", "acquireOnce", ["open", "absenceLocks"]],
        ["P", "finalFence", "admit"],
        ["P", "targetSyscall", "full", "start", "end"],
        ["P", "release", ["open", "absenceLocks"], "ok"],
        ["B", "consumePResultOnce", "Complete"],
        ["H", "handback", 0],
        ["B", "settle", "Complete"],
    )
    for i, (ref, expected) in enumerate(zip(refs, target)):
        actual = _at(tables["stepLiterals"], ref, "publicationPartnerSteps", _PUBLICATION, 44503)
        _need(_same(actual, expected), "publicationPartnerOperand", _PUBLICATION, 44503, position=i)
    _need(_same(tables["cleanup"][62], [
        ["release", ["open", "absenceLocks"], "ok"], ["settleOnce", "Complete"],
        ["wipe", "frame-header-body-cookie-ceremony-csrf"], ["handback", "beforeClose", 0],
    ]), "publicationPartnerCleanup", _PUBLICATION, 44503)


def _partners(cases, publication_index, history, use):
    join = use.root
    head = cases[_HEAD]
    head_row = head["cases"]["rows"][2326]
    decision = head_row[6][0]
    _need(head_row[0] == _HEAD_CASE.id and _same(decision[:2], ["service_owner", "decision"])
          and _same(decision[4], 17) and _same(decision[8], "absentStatus")
          and head_row[11]["join"] == _HEAD_CASE.join, "headSite", _HEAD, 2326)
    _need(_same(head_row[5], ["status", "absent", "absent"])
          and _same(decision[7], "status")
          and _same(head_row[11], {"case_step_index": 0, "cut": "decision", "join": "signedOut",
                                  "projection_rows": {"item": "tuple_join", "tag": "open"},
                                  "route": "status"}), "headPartnerLink", _HEAD, 2326)
    _head_partner_input(head)
    result = head["expectations"]["rows"]["absentStatus"]
    _need(_same(result["http"], 200) and _same(result["reason"], "signed_out")
          and _same(result["decision"], "status")
          and _same(result["fields"], {"identity": "absent", "next": "absent",
                                       "set_cookie": "absent", "status": "signed-out", "user": None})
          and _same(result["dispatch"], [0, 0, 1] + [0] * 13), "headObservation", _HEAD, 2326)
    _need(_same(head["expectations"]["dispatch_columns"], (
        "health document lifecycle device account_instances account_environment ordinary_fallback "
        "overview bootstrap console_read original_write graphql settings worker editor instance"
    ).split()), "headPartnerDispatchColumns", _HEAD, 2326)
    _need(len(head["joins"]) == 7 and sum(len(row["head_candidates"]) for row in head["joins"].values()) == 61
          and len(head["open_items"]["tuple_join"]["affected_ordered_id_indices"]) == 74,
          "headCandidatesAndDeficits", _HEAD)
    head_join = head["joins"]["signedOut"]
    _need(_same(head_join["head_candidates"][0], [_HEAD_CASE.id, 0]),
          "headPartnerCandidate", _HEAD, 2326)
    _need(_same(head_join["cut_order"][-3:], ["B_settle", "H_handback", "V_receipt"])
          and _same(head_join["delivery_branches"]["nominal"][-3:], ["handback", "settle", "receipt"])
          and _same(head_join["delivery_branches"]["first_loss"][-3:], ["handback", "abort", "receipt_loss"])
          and _same(head_join["delivery_branches"]["resumed_loss"][-3:], ["handback", "abort", "receipt_loss"]),
          "headSettlementOrder", _HEAD, 2326)
    expected = [
        _partner(_HEAD, _HEAD_CASE, "Steps", 0, "service_owner", "decision",
                 "/head_matrix/cases/rows/2326/6/0", "HeadClassificationOnly", target, join, "Candidate")
        for target in (2, 3, 6)
    ]

    pub = cases[_PUBLICATION]
    _, row, route, shard, physical = publication_index[44503]
    literal_row = [_PUBLICATION_CASE.id, 3, 14, 15, 21, 10459, 23491, 147, 94, 62, 0, 48847]
    _need((route, shard, physical) == ("signedOut", "absence-clean", 37)
          and _same(row, literal_row) and _same(pub["cases"]["signedOut"]["absence-clean"][37], literal_row),
          "publicationSite", _PUBLICATION, 44503)
    link = pub["joins"][48847]
    _need(_same([link[name] for name in ("clean", "pairedSide", "setupRef", "stepRef", "cuts")],
                [44503, 44469, 15, 23491, 1642]), "publicationPartnerLink", _PUBLICATION, 44503)
    _, paired, paired_route, _, _ = publication_index[44469]
    _need(paired_route == "signedOut" and paired[0] != _PUBLICATION_CASE.id
          and _same(link["projectionRows"], ["open", "projectionRows"]),
          "publicationPartnerPairedSide", _PUBLICATION, 44503)
    _need(_same(pub["tables"]["routes"][21],
                ["GET", "/api/v1/auth/status", ["open", "absenceLocks"], "absence"])
          and _same(pub["tables"]["factors"][10459],
                    ["absence", "before", "first", "full", "absence-clean", "none", "absence", "byContract"]),
          "publicationPartnerRoute", _PUBLICATION, 44503)
    _need(_same(pub["setups"][15][1], [
        ["admit", "S", "complete-current-head-and-request"], ["loan", "H", "worker"],
        ["consume", "B", 1], ["selectStatus", "B", "signedOut"],
    ]), "publicationPartnerSetup", _PUBLICATION, 44503)
    _publication_partner_observations(pub["tables"])
    result = pub["expectations"][12699]
    columns = pub["dictionaryColumns"]["expectations"]
    _need(_same(columns, list(_PUBLICATION_OBSERVATION)),
          "publicationObservationColumns", _PUBLICATION, 44503)
    _need(type(result) is list and len(result) == len(_PUBLICATION_OBSERVATION),
          "publicationObservation", _PUBLICATION, 44503)
    for value, (field, expected_value) in zip(result, _PUBLICATION_OBSERVATION.items()):
        _need(_same(value, expected_value), "publicationObservation", _PUBLICATION, 44503, field=field)
    cuts = pub["tables"]["joinCuts"][1642]
    _need(type(cuts) is list and len(cuts) == 17, "publicationIntermediate", _PUBLICATION, 44503)
    for i, intermediate in enumerate((
        ["H", "target", 0, "handoff"], ["barrier", "target", 1, "before"],
        ["inject", "target", 2, ["clean", "before", "none", "exact", "clean", 1,
                                 _PUBLICATION_OBSERVATION["stagePriorTargetEventClocksNs"]]],
        ["barrier", "target", 3, "before"],
    ), 4):
        _need(_same(cuts[i], intermediate), "publicationIntermediate", _PUBLICATION, 44503, position=i)
    for index, section, pos, actor, cut, target, reason in _PUBLICATION_PARTNERS:
        pattern = ([actor, "setup", 1, pos, cut] if section == "Setup"
                   else [actor, section.lower(), pos, cut])
        _need(_same(cuts[index], pattern), "publicationPartnerCut", _PUBLICATION, 44503, position=index)
        expected.append(_partner(_PUBLICATION, _PUBLICATION_CASE, section, pos, actor, cut,
                                 f"/publication_matrix/tables/joinCuts/1642/{index}",
                                 reason, target, join, "Candidate"))

    custody = cases[_CUSTODY]
    cust_row = custody["cases"][4166]
    _need(cust_row[0] == _CUSTODY_CASE.id and _same(cust_row[11][0], _CUSTODY_CASE.join),
          "custodyPartnerCase", _CUSTODY, 4166)
    key = _CUSTODY_CASE.join.replace("/", "~1")
    path = f"/custody_matrix/joins/{key}/cuts/17"
    custody_join = custody["joins"][_CUSTODY_CASE.join]
    _need(_same(custody_join["case"], _CUSTODY_CASE.id)
          and _same(cust_row[5], ["signedOut", "first", "attemptWins"])
          and _same(custody_join["tupleColumns"][4], "kind")
          and _same(custody_join["tuple"][4], "unmapped")
          and _same(custody_join["cuts"][4:12], [
              ["setup", i, name, actor, ["open", "join"]]
              for i, (name, actor) in enumerate((
                  ("explicitPriorLogin", "V"), ("priorOptions", "B"), ("priorAssertion", "B"),
                  ("priorInsert", "B"), ("priorComplete", "B"), ("returnLoan", "H"),
                  ("collect", "H"), ("priorLogout", "B"),
              ), 20)
          ])
          and _same(custody_join["cuts"][19], ["steps", 1, "latchLoss", "S", ["open", "join"]]),
          "custodyPartnerPredecessor", _CUSTODY, 4166)
    _need(_same(_pointer(cases, path), ["steps", 0, "targetSend", "P", ["open", "join"]]),
          "custodyPartnerCut", _CUSTODY, 4166)
    steps = custody["inputs"]["steps"]
    sequence = _at(custody["inputs"]["sequences"], cust_row[6], "custodyPartnerSteps", _CUSTODY, 4166)
    for i, actor, name, offered in (
        (0, "worker", "targetSend", "short"), (1, "reactor", "latchLoss", "ok"),
        (4, "browser", "independentReceipt", "ok"),
    ):
        ref = _at(sequence, i, "custodyPartnerSteps", _CUSTODY, 4166)
        step = _at(steps, ref, "custodyPartnerSteps", _CUSTODY, 4166)
        _need(_same([step[0], step[1], step[7]], [actor, name, offered]),
              "custodyPartnerOperand", _CUSTODY, 4166, position=i)
    expected.append(_partner(_CUSTODY, _CUSTODY_CASE, "Steps", 0, "P", "targetSend", path,
                             "PriorLoginAndLogoutUnmappedShortSendThenLatchLoss",
                             8, join, "Incompatible"))
    installed = cases[_INSTALLED]["cases"][232]
    _need(installed[0] == _INSTALLED_CASE.id and _same(installed[11], [_INSTALLED_CASE.join]),
          "installedPartnerCase", _INSTALLED, 232)
    installed_join = cases[_INSTALLED]["joins"][_INSTALLED_CASE.join]
    installed_tuple = installed_join["tuple"]
    _need(_same([installed_tuple[key] for key in (
        "hash", "connectionIndex", "generation", "requestTicket", "frame",
    )], ["HashU", 2, "3", "TicketA", "FrameA"]), "installedPartnerIdentity", _INSTALLED, 232)
    _need(_same(installed_join["case"], _INSTALLED_CASE.id)
          and _same([installed_tuple[name] for name in ("route", "intent", "receiptOrdinal")],
                    ["signedOut", "IntentA", 1]), "installedPartnerReceiptIdentity", _INSTALLED, 232)
    for pos, actor, cut, target, reason, operands, offered in (
        (6, "P", "SendFirst", 8, "HashIndexGenerationRequestAndFrameDiffer",
         ["FrameA", 0, "open:wireGeometry"], "full"),
        (10, "V", "Receipt", 13, "InstalledIntentAndRequestTupleDiffer", ["IntentA", 1], "validated"),
    ):
        _need(_same(installed[6][pos][:2], [actor, cut])
              and _same(installed_join["cuts"][pos], [actor, cut, "open:projectionRows"])
              and _same(installed[6][pos][4], operands) and _same(installed[6][pos][7], offered),
              "installedPartnerCut", _INSTALLED, 232, position=pos)
        expected.append(_partner(_INSTALLED, _INSTALLED_CASE, "Steps", pos, actor, cut,
                                 f"/installed_matrix/cases/232/6/{pos}",
                                 reason, target, join, "Incompatible"))

    actual = history["partners"]
    _need(type(actual) is list, "partners", _CEREMONY, _FIRST, use=use)
    for i, literal in enumerate(expected):
        _need(i < len(actual) and _same(actual[i], literal), "partner",
              _CEREMONY, _FIRST, use=use, position=i)
        _pointer(cases, literal["local"]["pointer"]["path"])
    _need(len(actual) == 19, "partnerExtra", _CEREMONY, _FIRST, use=use, position=19)


def _retry_partner_discrepancies(cases):
    custody = cases[_CUSTODY]["joins"][
        "custodyJoin/retry/loginFinish/resumedBefore/busy/beforeIssuance/deleted"
    ]
    _need(_same(custody["tuple"][7], "hU")
          and _same([cut[2] for cut in custody["cuts"][30:]],
                    ["targetSend", "targetSend", "abort", "abortDelete", "abortDelete",
                     "returnLoan", "collect", "offerNewIssue", "retryBeforeIssue",
                     "retryBeforeIssue", "confirmDebtClear"]), "custodyRetryOrder", _CUSTODY)
    installed = cases[_INSTALLED]["joins"]["installed_matrix/joined/loginFinish/ES256/cleanupRetry"]
    _need(_same([cut[1] for cut in installed["cuts"][22:]],
                ["Handback", "Receipt", "RetireAndWipe", "CleanupDelete",
                 "RefuseIssuance", "CleanupRetry", "Settle"]), "installedRetryOrder", _INSTALLED)


_NEGATIVE_SITES = (
    ("missingFrame", 3, "", "RemoveFrame", "MissingLocalOccurrence"),
    ("extraConsume", 6, "", "InsertConsumeAfterFive", "UnexpectedLocalOccurrence"),
    ("earlyStage", 6, "", "MoveStageBeforeStatus", "ReorderedLocalOccurrence"),
    ("duplicateIdle", 8, "", "InsertDuplicateIdleBeforeEight", "UnexpectedLocalOccurrence"),
    ("refusedHead", 2, "/7", "SubstituteRefusedHead", "RefusalBeforeIntendedCut"),
    ("missingFrameProducer", 4, "", "BreakFrameRefFromThree", "MissingProducer"),
    ("secondReleaseConsumption", 10, "", "ConsumeReleaseResultTwice", "DuplicateConsumption"),
    ("wrongGeneration", 4, "generation", "ChangeGenerationAtFour", "MismatchedGeneration"),
    ("wrongSelection", 7, "", "TreatUnmappedAsExactAbsent", "IncompatibleReferenceClaimedExact"),
    ("wrongFrame", 8, "frameID", "ChangeFrameAtEight", "MismatchedFrame"),
    ("wrongOffset", 8, "offset", "ChangeOffsetAtEight", "WireAndDomGapOrMismatchedOffset"),
    ("missingRelease", 9, "/7", "DropSuccessfulReleaseEvidence", "ReleaseEvidenceGapOrMissingEvidence"),
    ("serverAsReceipt", 13, "", "ReplaceBrowserIntentRefWithServerResult", "ReceiptInputGapOrWrongProducer"),
)


def _ledger_negatives(cases, ledger, use):
    negatives = ledger["negatives"]
    _need(type(negatives) is list and len(negatives) == 13, "negativeCount", _CEREMONY, _FIRST)
    for i, (name, sequence, field, change, reason) in enumerate(_NEGATIVE_SITES):
        path = f"/tables/stepRows/entries/1222/{sequence}{field}"
        if field and not field.startswith("/"):
            path = f"/inputs/entries/1047/variant/{field}"
        site = _case_site(path)
        ref = _ref(use.root, sequence, "self")
        literal = {"id": name, "at": ref, "first": ref, "field": _json_site(site),
                   "change": change, "reason": reason}
        _need(_same(negatives[i], literal), "negative", _CEREMONY, _FIRST, use=use, position=sequence)
        _pointer(cases, site.path)


_STEP_1222 = "/tables/stepRows/entries/1222"
_VARIANT_1222 = "/inputs/entries/1047/variant"
_GAPS = (
    ("sourcePinReview", Site(_PLAN, ""), "ledgerShape",
     "IndependentAdditionalDigestReview", "ConfirmProposedDigestsAtPinnedRevisions"),
    ("productionAnchors", _case_site(_STEP_1222), "remainingCases",
     "ProductionFaultAndBarrierOccurrences", "CurrentTypedNativeObservations"),
    ("reachability", _case_site("/setups/entries/13"), "root1222",
     "ReachablePreparationAndIntermediateObservations", "ReviewedOrderedPreparationFromEmptyTables"),
    ("joinedProjections", _case_site(
        "/joins/join~1ceremony_matrix~1signedOut~1ES256~1login~1absent~1complete/projectionEvidence"
    ), "modelSharedCuts", "ExactProjectionRowsAndIdentityRefinement", "IndependentPerOccurrenceRefinement"),
    ("wireAndDom", _case_site(_VARIANT_1222 + "/offset"), "rootTuple",
     "ByteEndpointsAndExactHttpDom", "ReviewedWireGeometryAndDomAuthority"),
    ("launchWitness", _case_site(_STEP_1222 + "/0"), "cut0",
     "NativeEmptyLaunchAndAnnouncement", "OrderedStartupWithCurrentOwner"),
    ("documentDelivery", _case_site(_STEP_1222 + "/1"), "fragmentScrub",
     "IndependentDocumentSelectionDeliveryAndScrub", "CurrentDocumentBeforeStatusIntent"),
    ("beforeSnapshot", _case_site("/tables/snapshots/entries/12/before"), "root1222",
     "FullBeforeSnapshot", "ObservedReachablePopulationAndVolatileState"),
    ("afterSnapshot", _case_site("/tables/snapshots/entries/12/after"), "root1222",
     "FullAfterSnapshotDebtAndSlot", "ObservedDurableAndVolatilePostState"),
    ("selectorSequence", Site(_ADVERSARIAL, "/S/vectors/missingFetch_run"), "cut3",
     "ContinuousCleanHeadAndCompleteFrameAfterLaunch", "NoSpliceAcrossFiveRefusedHeads"),
    ("physicalHandoff", _case_site(_STEP_1222 + "/4"), "workerCustody",
     "PhysicalParkSubmitTakeAndCredit", "SameFrameAndCurrentLeaseWithCreditZeroToOne"),
    ("loanIdentity", _case_site(_VARIANT_1222 + "/requestTicket"), "projectionLimits",
     "ExactLoanIdentityDistinctFromRequest", "ReviewedRequestToLoanRefinement"),
    ("consumeLoan", _case_site(_STEP_1222 + "/5"), "cut5",
     "ActualUniqueLoanConsumption", "MatchingTransferFromFrameThroughHandoff"),
    ("statusAuthority", _case_site(_STEP_1222 + "/6"), "cut6",
     "CurrentAbsentStatusDecision", "ReachableAbsentCookieAndUnchangedActualStateIndependentOfEmptySlotExample"),
    ("stageAuthority", _case_site(_STEP_1222 + "/7"), "cut7",
     "SuccessfulAbsentRouteSelectionAndStaging", "ExactFrameAtOffsetZeroFromActualStatusDecision"),
    ("stageAndSendClocks", _case_site(_VARIANT_1222), "completeAndAbort",
     "OriginalStagingAndSendDeadlineNs", "IndependentlySampledClocksAndUnresetDeadline"),
    ("sendProposal", _case_site(_STEP_1222 + "/8"), "publicationChecks",
     "ActualProposalAndFinalLeaseCheck", "CurrentAttemptFenceBeforeOneFullSyscall"),
    ("absenceLocks", Site(_CASES, "/publication_matrix/expectations/12699/9"), "orderedExclusion",
     "ExactAbsentOnlyAcquisitionAndReverseRelease", "ReviewedApplicableResourcesAndRelease"),
    ("releaseEvidence", _case_site(_STEP_1222 + "/9"), "cut9",
     "ActualSuccessfulRelease", "ReverseReleaseResultOnThisAttempt"),
    ("consumePublication", _case_site(_STEP_1222 + "/10"), "cut10",
     "ActualResultConsumedOnce", "DistinctDispositionBeforeHandback"),
    ("collection", _case_site(_STEP_1222 + "/11"), "cut11",
     "ExactHandbackAndCollection", "SameLoanAndCreditOneToZeroIndependentOfExtraAccessAndRefusalProbes"),
    ("finalSettlement", _case_site(_STEP_1222 + "/12"), "cut12",
     "FinalSettlementAfterCollection", "DistinctSettlementThenWipeAndRelease"),
    ("receiptInput", _case_site(_STEP_1222 + "/13"), "currentReceipt",
     "IndependentReceiptInputAndActiveCallback", "SameIntentAndTicketOneFullValidationIndependentOfServerCompletion"),
    ("healthyFollowup", _case_site("/tables/followup/freshLogin"), "root1222",
     "ReachableDistinctHealthyControl", "IndependentConnectionAndIntentAfterCleanup"),
    ("headReconciliation", Site(_CASES, "/head_matrix/open_items/tuple_join/affected_ordered_id_indices"),
     "headPartner", "ExactCrossFamilyHeadTuple", "KeepSeventyFourDeficitsSeparateFromSixtyOneCandidates"),
    ("publicationReconciliation", Site(_CASES, "/publication_matrix/joins/48847"), "publicationPartner",
     "BystanderSetupReceiptClocksAndWireReconciliation", "IndependentPartnerRefinementIncludingAbsenceLocks"),
    ("installedIdentity", Site(_CASES, "/installed_matrix/joins/installed_matrix~1joined~1signedOut~1ES256~1complete/tuple"),
     "installedPartner", "InstalledIdentityAndBarrierAuthority", "IndependentlyReviewedAbsentTupleAndWire"),
)
_PLAN_GAP_SPANS = {
    "ledgerShape": (23, 112), "root1222": (194, 201), "rootTuple": (220, 228),
    "projectionLimits": (268, 316), "headPartner": (243, 247),
    "publicationPartner": (248, 258), "installedPartner": (262, 264),
}


def _gap_clause(spans, key):
    if key in _CONTRACT_SPANS:
        path, first, last = _CONTRACT_SPANS[key]
        return _citation(spans, (key, first, last), Version(path, _MODEL_CONTRACT))
    if key == "remainingCases":
        return _citation(spans, (key, 159, 177), Version(_R, "28a7aa87208671009ec8409b1861b78dec0a3087"))
    if key in _PLAN_GAP_SPANS:
        return _citation(spans, (key, *_PLAN_GAP_SPANS[key]), _PLAN)
    return _clause_for_cut(spans, int(key[3:]))


def _ledger_gaps(cases, ledger, spans, directed, use):
    gaps = ledger["gaps"]
    _need(type(gaps) is list and len(gaps) == 27, "ledgerGapCount", _CEREMONY, _FIRST, use=use)
    for i, (name, site, clause, missing, needed) in enumerate(_GAPS):
        literal = {"id": name, "at": _json_site(site), "authority": _gap_clause(spans, clause),
                   "missing": missing, "needed": needed}
        _need(_same(gaps[i], literal), "ledgerGap", _CEREMONY, _FIRST, use=use, position=i)
        if site.version == _CASES:
            _pointer(cases, site.path)
        elif site.version == _ADVERSARIAL:
            _pointer(directed, site.path)


def _first_ledger(cases, ledger, spans, directed, layout, publication_index, segment):
    _need(ledger.keys() == {"version", "scope", "histories", "sources", "gaps", "negatives"}
          and _same(ledger["version"], 1) and _same(ledger["scope"], "AbsentStatusOne"),
          "ledgerHeader")
    histories = ledger["histories"]
    _need(type(histories) is list and len(histories) == 1, "ledgerHistoryCount")
    history = histories[0]
    use = segment.use
    join = _WORKED_CASE.join
    _need(segment.case == _WORKED_CASE and segment.parent is None and use == Use(join, (join,)),
          "workedRoot", _CEREMONY, _FIRST, use=use)
    _need(type(history) is dict and history.keys() == {"id", "root", "parents", "cuts", "partners", "gaps"}
          and _same(history["id"], join) and _same(history["parents"], [])
          and _same(history["root"], _case_record(_CEREMONY, _WORKED_CASE, "Id"))
          and _same(history["gaps"], _HISTORY_GAPS), "ledgerHistory", _CEREMONY, _FIRST, use=use)
    _directed_facts(directed, layout)
    _worked_case_facts(cases, segment)
    _ledger_cuts(history, segment, spans, directed)
    _partners(cases, publication_index, history, use)
    _retry_partner_discrepancies(cases)
    _ledger_gaps(cases, ledger, spans, directed, use)
    _ledger_negatives(cases, ledger, use)


def _worked_case_facts(cases, segment):
    # Join-plan 194–201, 220–228. Tracked snapshot comparisons leave the
    # construction of the population and the actual volatile state open.
    use = segment.use
    ceremony = cases[_CEREMONY]
    _need(segment.setup == (
        _case_site("/tables/setupSequences/13/0"), _case_site("/tables/setupSequences/13/1"),
        _case_site("/setups/entries/13/1"),
    ) and _same(ceremony["setups"]["entries"][13], [13, _open("reachability")])
          and _same(ceremony["tables"]["setupSequences"][13],
                    ["launchB", "preparePopulationByPriorOperations"]),
          "workedSetup", _CEREMONY, _FIRST, use=use)
    tracked = {
        "counterK": 7, "bystander": "VUnchanged", "grant": [],
        "invitationA": {"inapplicable": {"clause": "commit", "reason": "Login uses no invitation"}},
        "sessionForCut": _open("reachability"),
    }
    for side, site, expected in (
        ("before", segment.before, tracked),
        ("after", segment.after, {**tracked, "cleanupDebt": _open("reachability"),
                                  "settledSlot": _open("reachability")}),
    ):
        _need(site == _case_site(f"/tables/snapshots/entries/12/{side}")
              and _same(_pointer(cases, site.path),
                        {"tracked": expected, "fullDurableAndVolatile": _open("reachability")}),
              "workedSnapshot", _CEREMONY, _FIRST, use=use, field=side)
    observation = _pointer(cases, _case_site("/expectations/entries/87").path)
    _need(_same(observation["decision"], "Complete") and _same(observation["effects"], [])
          and _same(observation["dispatch"], dict.fromkeys(_DISPATCH_COLUMNS, 0))
          and _same(observation["view"], {
              "acceptsNext": False, "advisoryName": False, "rendersNewIdentity": False,
          }), "workedReceipt", _CEREMONY, _FIRST, use=use, position=13)
    cleanup = _case_site("/tables/cleanup/ordinary")
    _need(segment.cleanup == tuple(Site(cleanup.version, f"{cleanup.path}/{i}")
                                   for i in range(len(_CLEANUP["ordinary"])))
          and _same(_pointer(cases, cleanup.path), _CLEANUP["ordinary"]),
          "workedCleanup", _CEREMONY, _FIRST, use=use, position=12)
    followup = _case_site("/tables/followup/freshLogin")
    control = _pointer(cases, followup.path)
    operations = ["newConnectionAndIntent", "loginOptions", "get", "loginFinish", "mappedStatusAdvisory"]
    _need(segment.followup == (
        *(Site(followup.version, f"{followup.path}/ordered/{i}") for i in range(len(operations))),
        Site(followup.version, followup.path + "/final"),
    ) and _same(control["ordered"], operations) and _same(control["final"]["intent"], "intentB")
          and _same(control["final"]["binding"], "verifiedLogin")
          and _same(control["final"]["grant"], []), "workedFollowup", _CEREMONY, _FIRST, use=use)
    deficits = ["syntheticOperands", "wireAndDom", "productionAnchors", "reachability",
                "baselineCounts", "branch", "joinedProjections"]
    _need(segment.deficits == tuple(_case_site(f"/openItems/deficits/1222/1/{i}")
                                    for i in range(len(deficits)))
          and _same(ceremony["openItems"]["deficits"][1222], [_WORKED_CASE.id, deficits]),
          "workedDeficits", _CEREMONY, _FIRST, use=use)


def _compare_pinned(raw):
    cases = _decode(raw[_CASES])
    _canonical_cases(cases, raw[_CASES])
    ledger = _decode(raw[_JOINS])
    _canonical_ledger(ledger, raw[_JOINS])
    spans = _source_spans(ledger, raw)
    publication_index = _parent_census(cases)
    worlds, _ = _worlds(cases[_CEREMONY])
    directed = _decode_directed(raw[_ADVERSARIAL])
    layout = _decode_layout(raw[_MODEL_LAYOUT])
    _first_ledger(cases, ledger, spans, directed.tree, layout.tree, publication_index,
                  worlds[_FIRST - 1130].segments[-1])


def inspect(blobs: Mapping[Version, bytes]) -> Invalid:
    """Check supplied pinned blobs. The remaining independent gates leave this increment closed."""
    try:
        _compare_pinned(_read_pins(blobs))
    except _Mismatch as failure:
        return failure.diagnostic
    except (IndexError, KeyError, TypeError, ValueError, OverflowError, RecursionError, AttributeError):
        return Invalid("schema")
    except MemoryError:
        return Invalid("exhausted")
    return Invalid("independentComparisonIncomplete")
