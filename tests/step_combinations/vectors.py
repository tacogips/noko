"""The grant value again, from docs/migration/noko-step-union.md section 4.1.
It shares nothing with the Odin code. TABLE holds the literal values of section
12; check.py compares the encoder with them before it uses the encoder."""
import hashlib
import struct

# The stored node kinds. "push" has no section: it is a field of git.
KIND = {"agent": 3, "command": 4, "records": 7, "plugin": 8, "container": 9, "git": 11, "push": 15}


def H(data):
    return hashlib.sha256(data).digest()


def f(data):
    if isinstance(data, str):
        data = data.encode()
    return struct.pack("<I", len(data)) + data


def agent(fields):
    return H(b"\0") if fields is None else H(b"\1" + b"".join(map(f, fields)))


def command(directory, fields):
    return H(b"noko-command-grant-1" + f(directory) + agent(fields))


def target(identity, digest):
    return H(b"noko-step-target-1" + f(identity) + digest)


def canonical(sections):
    """sections: [(kind byte, [field, ...])]."""
    return H(b"noko-step-grant-1" + b"".join(bytes([k]) + f(b"".join(map(f, fields))) for k, fields in sorted(sections)))


def bits(*authorities):
    return sum(1 << KIND[a] for a in authorities)


def allowance(kind, name):
    return bytes([kind]) + name.encode()


def seal(given, data):
    """given: a set of authority names. data: the values of the given ones;
    "git" and "push" share data["repo"]."""
    fields = data["agent"] if "agent" in given else None
    if not given - {"agent", "command"}:
        return command(data["command"], fields) if "command" in given else agent(fields)
    sections = []
    if "agent" in given:
        sections.append((3, data["agent"]))
    if "command" in given:
        sections.append((4, [data["command"]]))
    if "records" in given:
        directory, allowances = data["records"]
        sections.append((7, [directory] + [allowance(k, n) for k, n in sorted(allowances)]))
    if "plugin" in given:
        directory, targets = data["plugin"]
        sections.append((8, [directory] + sorted(set(targets))))
    if "container" in given:
        sections.append((9, [data["container"]]))
    if "git" in given:
        sections.append((11, [data["repo"], b"\1" if "push" in given else b"\0"]))
    return canonical(sections)


def plugin_digest(store, plugin, action, version, root, executable, manifest_digest, executable_digest, args=(),
                  seconds=0):
    """The target digest of one plugin step, from the plugin branch's design:
    every text with its length, the arguments and the time limit."""
    texts = (store, plugin, action, version, root, executable, manifest_digest, executable_digest)
    return H(b"noko-plugin-target-1" + b"".join(map(f, texts)) + struct.pack("<I", len(args)) +
             b"".join(map(f, args)) + struct.pack("<I", seconds))


SAMPLE = {
    "agent": ["/bin/agent", "/w", "/h", "m"],
    "command": "/c",
    "records": ("/st", [(0, "a"), (1, "b")]),
    "plugin": ("/p", [target("acme/demo", b"\x11" * 32), target("mail/send", b"\x22" * 32)]),
    "container": "unix:///a.sock",
    "repo": "/r",
}

SAMPLE_TARGETS = ("48d58b21dbbee7ceb8b98cb497da100e8793e7f00eed66ade8d7d797ca7653f7",
                  "cfea63804bf60d578f233295a345d9a49f52a114189ccdf24841bb74a1f739fc")

TABLE = {
    "none": "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d",
    "agent": "6776046fe4b19dba890deb6542772f2f9f0a54d6845a3cb5e20ea84004845d23",
    "agent + command": "3c624cd8619e4c9d97560f813b5e2b6a52da36587f6828300a8f6a0812c3830d",
    "agent + records": "561c58622ad393d6269b490a049bc3aa38f9a10fbf4eaf3340abfe7323ab1118",
    "agent + plugin": "04117dbfdea301847f48f1762eea3e398e03fc3e6bc1a209f76e1ca04784892b",
    "agent + container": "afd2d05faa51f733b5f93c702cb2517d488868afc60d30db85702ce1c93305d6",
    "agent + git": "dcb1a5bc02357621a2c5f79e50966166a30e8e199e010bf7ce4da4744846ceb7",
    "agent + push": "99b8901bd1f2bc84657b3c118429a63aec1fe070abd855f98bc50150c2fe4fdb",
    "command": "e0ae855fd06d0d3786dcb4bb95d91be46e9beb0f175df8656c50708f37b1b659",
    "command + records": "dc3c8e3e1e53cf2c15d8374efb3167fe037cec8b9e67c44190f654336efed04f",
    "command + plugin": "59533068db2836dff55a662668e9baebc9f01e8548925a327443609810fd435d",
    "command + container": "eb28749359cda148460d9d5c8b2806a06e1ae3fdbbfa258a4f6b36f79ab2b012",
    "command + git": "3983ce101d3847d2bba0b32903d1efa9364b922ab4f22e20543be8f815f22768",
    "command + push": "2799cccfa2c7ff696d40693a3bf5534a23a739e055f7cdd3881bc11324ba1c0e",
    "records": "0b13e81d47966c4d79b1fc84b4968259cd71423d1ff80dd3d809f3e5d773a4b8",
    "records + plugin": "99becda215d60d136613f5f156b45f66c363ec43dcff99d255aa71b1712257f5",
    "records + container": "9532c6a269f3482c15c898f9a994d03cb98cc3d08677d32d24def2de62299049",
    "records + git": "a89011365ebf8c0c73c6c3bf32890b45f23b08fbcb1bd6207b44d8725581da07",
    "records + push": "397e7fde9d84d6d25a30813c5a923946ea3892a60aecba9ec74601d3f019a146",
    "plugin": "c413e096dcfef5a78c8a595af03a7c821acf9fc53f6be1777c41f2cecaed4690",
    "plugin + container": "7d5daff5252d6d176cc00f89715f8c93e8b1b3e472ea4e124939e3228676f542",
    "plugin + git": "1793e5861e1615f380c6ba93b56637edfe212ba4cade90be6fa9903ecf731eb5",
    "plugin + push": "19131ab3c8b9d3304ac0c70a2373af5418e0523dcedf412d8a374eb6b5f93e56",
    "container": "3443112927600ce5fb530ba050f9e3897c8b4b75bbd71e02dbe8b84ce8d96212",
    "container + git": "23df79d54fd219cd2c669fedcb08a51e71fdde3c77e8d2e719669d99b39618cb",
    "container + push": "825856dec23c2553f42eabb5d3de0fc77e68a9ba518f564742812765bc37a494",
    "git": "80612c73d17f54b0b7ce1b4d27ddc1e7c7e09caf3198a03de8639d4c06a2b8bf",
    "push": "869343f316b795ed8702b04f55d1e69464045e3e7a8ba6da998b1ab9ada5a9d2",
    "all": "128a8c0c835538ecfcde597382c566000dc01134f33934022483f29aac28f97a",
}


def names(row):
    """The authorities of one row name of TABLE."""
    if row == "none":
        return set()
    if row == "all":
        return set(KIND)
    given = set(row.split(" + "))
    if "push" in given:
        given.add("git")
    return given


def samples():
    """The rows of TABLE whose encoder value differs, and wrong target values."""
    wrong = [row for row, value in TABLE.items() if seal(names(row), SAMPLE).hex() != value]
    wrong += [value for value, got in zip(SAMPLE_TARGETS, SAMPLE["plugin"][1]) if got.hex() != value]
    return wrong
