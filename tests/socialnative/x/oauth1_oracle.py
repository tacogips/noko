"""Independent RFC 5849 oracle for the offline native X OAuth1 fixtures."""

import base64
import hmac
import re
from urllib.parse import parse_qsl, quote, unquote_to_bytes


FIELD_NAMES = (
    "oauth_consumer_key", "oauth_nonce", "oauth_signature_method", "oauth_timestamp",
    "oauth_token", "oauth_version", "oauth_signature",
)
QUOTED_FIELD = re.compile(r'([a-z_]+)="((?:[A-Za-z0-9._~-]|%[0-9A-F]{2})+)"')


def _encode(value):
    return quote(value, safe="-._~")


def _signature(method, uri, parameters, consumer_secret, token_secret):
    encoded = sorted((_encode(name), _encode(value)) for name, value in parameters
                     if name != "oauth_signature")
    normalized = "&".join(f"{name}={value}" for name, value in encoded)
    base = "&".join((method.upper(), _encode(uri), _encode(normalized)))
    key = "&".join((_encode(consumer_secret), _encode(token_secret)))
    return base64.b64encode(hmac.digest(key.encode("ascii"), base.encode("ascii"), "sha1"))


def _form_pairs(encoded):
    try:
        return parse_qsl(encoded, keep_blank_values=True, errors="strict")
    except UnicodeError:
        raise AssertionError("invalid OAuth fixture parameter encoding") from None


def _header_pairs(header, separator):
    assert header.startswith("OAuth "), "incorrect OAuth scheme"
    fields = header[len("OAuth "):].split(separator)
    assert len(fields) == len(FIELD_NAMES), "incorrect OAuth field count"
    pairs = []
    for name, field in zip(FIELD_NAMES, fields, strict=True):
        match = QUOTED_FIELD.fullmatch(field)
        assert match and match[1] == name, "incorrect OAuth field order or quoting"
        pairs.append((name, unquote_to_bytes(match[2])))
    return dict(pairs)


def check_reference_vector():
    # RFC 5849 section 3.4.1.1, also used by historical X core/src/auth.rs.
    parameters = _form_pairs("b5=%3D%253D&a3=a&c%40=&a2=r%20b")
    parameters += _form_pairs("c2&a3=2+q")
    parameters += [
        ("oauth_consumer_key", "9djdj82h48djs9d2"), ("oauth_token", "kkk9d7dh3k39sjv7"),
        ("oauth_signature_method", "HMAC-SHA1"), ("oauth_timestamp", "137131201"),
        ("oauth_nonce", "7d8f3e4a"),
    ]
    signature = _signature("POST", "http://example.com/request", parameters,
                           "j49sk3j29djd", "dh893hdasih9")
    assert hmac.compare_digest(signature, b"r6/TJjbCOr97/+UU0NsvSne7s5g="), "OAuth RFC vector mismatch"


def verify_fixture_header(method, host, target, body, content_type, header, seen_nonces):
    observed = _header_pairs(header, ",")
    nonce = observed["oauth_nonce"]
    assert re.fullmatch(rb"[0-9A-F]{32}", nonce) and nonce != b"0" * 32, "invalid OAuth fixture nonce"
    assert nonce not in seen_nonces, "reused OAuth fixture nonce"

    # Freeze the captured nonce and the fixture clock for both representations.
    fields = list(zip(FIELD_NAMES[:-1], (
        "fixture", nonce.decode("ascii"), "HMAC-SHA1", "1767441600", "synthetic-user-token", "1.0",
    ), strict=True))
    path, _, query = target.partition("?")
    parameters = fields + _form_pairs(query)
    if content_type == "application/x-www-form-urlencoded":
        try:
            form = body.decode("utf-8")
        except UnicodeError:
            raise AssertionError("invalid OAuth fixture form encoding") from None
        parameters += _form_pairs(form)
    signature = _signature(method, f"https://{host}{path}", parameters,
                           "synthetic-consumer-secret", "synthetic-user-secret")
    assert hmac.compare_digest(observed["oauth_signature"], signature), "OAuth fixture signature mismatch"

    fields.append(("oauth_signature", signature.decode("ascii")))
    legacy = "OAuth " + ", ".join(f'{name}="{_encode(value)}"' for name, value in fields)
    assert observed == _header_pairs(legacy, ", "), "OAuth fixture fields differ from spaced reference"
    assert header == legacy.replace(", ", ","), "OAuth fixture compact encoding mismatch"
    seen_nonces.add(nonce)
