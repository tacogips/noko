"""A small model of the Notion API, for the publish and upload cases.

It keeps pages and blocks with ids that it makes, and answers 400 with a
reason, which it also remembers in `problems`, when a request breaks a limit of
Notion. So a wrong cut fails here and not in a comparison with our own rule.
`server.script = fake` (connector_base/server.py).
"""
import json
import re
from urllib.parse import parse_qs, urlsplit

from server import reply

MAX_LIST = 100
MAX_BLOCKS = 1000
MAX_DEPTH = 3
MAX_BODY = 500_000
MAX_UNITS = 2000


def units(text):
    return len(text.encode("utf-16-le")) // 2


def respond(value, status=200):
    return reply(status, json.dumps(value).encode(), [("Content-Type", "application/json")])


class Refused(Exception):
    pass


class BadList(Refused):
    """Children that are no list, or a list above the limit, with what they are."""

    def __init__(self, level, blocks):
        super().__init__("a list above 100" if isinstance(blocks, list) else "children that are no list")
        self.level, self.type = level, type(blocks).__name__
        self.length = len(blocks) if isinstance(blocks, (list, dict, str)) else None


class Fake:
    def __init__(self, page_size=100, checkpoint=False):
        self.page_size = page_size
        self.checkpoint = checkpoint
        self.attempts = []
        self.count = 0
        self.nodes = {}  # id -> {"type", "body", "children": [ids], "title"}
        self.created = []  # (id, title) of pages made by requests
        self.appends = []  # first-level blocks of each successful append
        self.uploads = {}  # id -> {"filename", "content_type", "status"}
        self.problems = []
        self.list_faults = []  # the request and what its refused list was

    def make_id(self):
        self.count += 1
        return "00000000-0000-4000-9000-%012x" % self.count

    def add(self, kind, body, title=None):
        identifier = self.make_id()
        self.nodes[identifier] = {"type": kind, "body": body, "children": [], "title": title}
        return identifier

    def root(self):
        return self.add("page", {}, "root")

    def add_page(self, parent, title):
        identifier = self.add("child_page", {"title": title}, title)
        self.nodes[parent]["children"].append(identifier)
        return identifier

    def url(self, identifier):
        return "https://www.notion.so/" + identifier

    def tree(self, identifier):
        out = []
        for child in self.nodes[identifier]["children"]:
            node = self.nodes[child]
            if node["type"] != "child_page":
                out.append({"type": node["type"], "body": node["body"], "children": self.tree(child)})
        return out

    def child_page(self, parent, title):
        for child in self.nodes[parent]["children"]:
            node = self.nodes[child]
            if node["type"] == "child_page" and node["title"] == title:
                return child
        return None

    def require(self, ok, reason):
        if not ok:
            raise Refused(reason)

    def check_list(self, blocks, depth, total):
        if not isinstance(blocks, list) or len(blocks) > MAX_LIST:
            raise BadList(depth, blocks)
        self.require(depth <= MAX_DEPTH, "more than two levels below the first")
        for block in blocks:
            total[0] += 1
            self.require(total[0] <= MAX_BLOCKS, "more than 1000 blocks")
            kind = block.get("type")
            body = block.get(kind)
            self.require(isinstance(kind, str) and isinstance(body, dict), "a block without type or content")
            rich = body.get("rich_text", [])
            self.require(len(rich) <= 100, "more than 100 rich texts")
            for part in rich:
                content = part.get("text", {}).get("content", "")
                self.require(units(content) <= MAX_UNITS, "a text above 2000 units")
            children = body.get("children", [])
            if kind == "table":
                self.require(len(children) >= 1, "a table without a row")
            if kind == "column":
                self.require(len(children) >= 1, "a column without content")
            if kind == "column_list":
                self.require(len(children) >= 2, "a column list with one column")
            if "children" in body:
                self.check_list(children, depth + 1, total)

    def store(self, parent, blocks):
        made = []
        for block in blocks:
            kind = block["type"]
            body = dict(block[kind])
            children = body.pop("children", [])
            identifier = self.add(kind, body)
            self.nodes[parent]["children"].append(identifier)
            self.store(identifier, children)
            made.append(self.block_object(identifier) if self.checkpoint else {"object": "block", "id": identifier, "type": kind})
        return made

    def block_object(self, identifier):
        node = self.nodes[identifier]
        block = {"object": "block", "id": identifier, "type": node["type"], node["type"]: node["body"]}
        if self.checkpoint:
            block["has_children"] = bool(node["children"])
        return block

    def __call__(self, request):
        try:
            return self.handle(request)
        except (Refused, KeyError, ValueError) as error:
            if isinstance(error, BadList):
                self.list_faults.append({"method": request["method"], "path": request["path"], "level": error.level,
                                         "type": error.type, "length": error.length})
            self.problems.append(f"{request['method']} {request['path']}: {error!r}")
            return respond({"object": "error", "code": "validation_error", "message": str(error)}, 400)

    def handle(self, request):
        method, path, body = request["method"], request["path"], request["body"]
        self.require(len(body) <= MAX_BODY or path.endswith("/send"), "a body above 500,000 bytes")
        parts = urlsplit(path)
        if method == "POST" and parts.path == "/v1/pages":
            value = json.loads(body)
            parent = value["parent"]["page_id"]
            self.require(parent in self.nodes, "an unknown parent")
            title = value["properties"]["title"]["title"][0]["text"]["content"]
            self.require(1 <= units(title) <= MAX_UNITS, "a title above 2000 units")
            identifier = self.add_page(parent, title)
            self.created.append((identifier, title))
            return respond({"object": "page", "id": identifier, "url": self.url(identifier)})
        match = re.fullmatch(r"/v1/blocks/([0-9a-f-]+)/children", parts.path)
        if match:
            parent = match.group(1)
            self.require(parent in self.nodes, "an unknown parent")
            if method == "PATCH":
                self.attempts.append(body)
                blocks = json.loads(body)["children"]
                self.require(1 <= len(blocks), "no blocks")
                self.check_list(blocks, 1, [0])
                made = self.store(parent, blocks)
                self.appends.append(len(blocks))
                return respond({"object": "list", "results": made, "has_more": False, "next_cursor": None})
            self.require(method == "GET", "method")
            start = int(parse_qs(parts.query).get("start_cursor", ["c0"])[0][1:])
            children = self.nodes[parent]["children"]
            end = start + self.page_size
            more = end < len(children)
            return respond({"object": "list", "results": [self.block_object(c) for c in children[start:end]],
                            "has_more": more, "next_cursor": f"c{end}" if more else None})
        if method == "POST" and parts.path == "/v1/file_uploads":
            value = json.loads(body)
            identifier = self.make_id()
            self.uploads[identifier] = {**value, "status": "pending"}
            return respond({"object": "file_upload", "id": identifier, "status": "pending"})
        match = re.fullmatch(r"/v1/file_uploads/([0-9a-f-]+)/send", parts.path)
        if method == "POST" and match:
            identifier = match.group(1)
            self.require(identifier in self.uploads, "an unknown upload")
            self.uploads[identifier]["status"] = "uploaded"
            return respond({"object": "file_upload", "id": identifier, "status": "uploaded"})
        raise Refused("unknown request")
