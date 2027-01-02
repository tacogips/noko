"""Oracle for the reply of a refused work control request.

A refusal carries no data and exactly one fixed public error. The messages are
the documented fixed texts of the GraphQL package, written here independently of
it. A field error names its field in `path`, as the GraphQL specification
requires, and only the RESOLVER error of the one field may do so.
"""
import json

FIXED = {
    "BAD_REQUEST": "Malformed request",
    "UNAUTHENTICATED": "Authentication required",
    "SYNTAX": "Syntax error",
    "UNSUPPORTED": "Unsupported GraphQL feature",
    "OPERATION_SELECTION": "Operation selection failed",
    "UNKNOWN_FIELD": "Unknown field",
    "VALIDATION": "Validation failed",
    "COERCION": "Value coercion failed",
    "FORBIDDEN": "Forbidden",
    "RESOURCE_LIMIT": "Resource limit exceeded",
    "RESOLVER": "Resolver failed",
    "INTERNAL": "Internal error",
}


def _unique(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(pairs)


def problem(body):
    """None when `body` is an acceptable refusal, else what is wrong with it."""
    try:
        reply = json.loads(body, object_pairs_hook=_unique)
    except ValueError:
        return "not one JSON object"
    if not isinstance(reply, dict) or set(reply) - {"data", "errors"}:
        return "unexpected reply member"
    if reply.get("data") is not None:
        return "data is not null"
    errors = reply.get("errors")
    if not isinstance(errors, list) or len(errors) != 1 or not isinstance(errors[0], dict):
        return "not exactly one error"
    error = errors[0]
    if set(error) - {"message", "path", "extensions"}:
        return "unexpected error member"
    ext = error.get("extensions")
    if not isinstance(ext, dict):
        return "no extensions"
    code = ext.get("code")
    if not isinstance(code, str) or code not in FIXED:
        return "unknown code"
    if set(ext) - ({"code", "limit"} if code == "RESOURCE_LIMIT" else {"code"}):
        return "unexpected extension"
    if error.get("message") != FIXED[code]:
        return "message is not the fixed text of the code"
    if "path" in error and not (code == "RESOLVER" and error["path"] == ["workHandover"]):
        return "unexpected path"
    return None
