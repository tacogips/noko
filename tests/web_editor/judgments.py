"""Judgments shared by the editor and the draft journey: fixed labels of known
routes, exact error objects and the binding of one launch. No failure quotes a
reply value. Importing this module starts nothing.
"""
import re

# The members that a launch keeps for its whole life.
BINDING = ("launchId", "sessionId", "sourceId", "workflowId", "revision")


def _check(condition, what):
    if not condition:
        raise AssertionError(what)


def route_label(routes, path):
    """The label of the first of `routes`, (pattern, template) pairs, that the
    whole path matches. A template of None keeps the path. Any other path is
    refused before it is sent, without repeating it."""
    for pattern, template in routes:
        match = re.fullmatch(pattern, path)
        if match:
            return path if template is None else match.expand(template)
    raise AssertionError("unknown editor operation")


def refused(reply, code):
    """Exactly the one error object of `code`."""
    _check(reply == {"error": code}, f"not the {code} refusal")


def is_token(value):
    """One draft, launch, session or execution token."""
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) is not None


def admitted(launch, source, revision):
    """The accepted reply to a launch of `source` at copy `revision`, whose
    workflow has the name of its source."""
    _check(isinstance(launch, dict) and launch.get("state") == "accepted", "launch not accepted")
    _check(is_token(launch.get("launchId")) and is_token(launch.get("sessionId"))
           and launch["launchId"] != launch["sessionId"], "launch tokens")
    _check(launch.get("sourceId") == source and launch.get("workflowId") == source
           and launch.get("revision") == revision, "launch binding")
    return launch


def bound(reply, launch, what):
    """A status or run read of the admitted `launch`."""
    _check(isinstance(reply, dict) and all(reply.get(key) == launch[key] for key in BINDING), what)
    return reply
