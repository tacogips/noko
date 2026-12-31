#!/usr/bin/env python3
"""Google Marketing production parser, scoped account, transport and journal probe."""
import argparse
from collections import deque
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import shlex
import socket
import ssl
import subprocess
import tempfile
from threading import Thread
from urllib.parse import parse_qs, urlsplit

from prepare_fixture import (
    ACCESS, CLIENT as OAUTH_CLIENT_ID, CLIENT_PRIVATE, CODE, ISSUER, NEXT_REFRESH, REFRESH, ROLE,
    ROTATED, SCOPE, SUBJECT, assert_private_output, client_file, decision,
    import_file, legacy_packet, write_private,
)


ADS = "googleads.googleapis.com"
SENSE = "adsense.googleapis.com"
MOB = "admob.googleapis.com"
DATA = "analyticsdata.googleapis.com"
WEBMASTERS = "www.googleapis.com"
INSPECT = "searchconsole.googleapis.com"
OAUTH = "oauth2.googleapis.com"

CAMPAIGN = "google-ads.campaigns.create"
LINK = "google-ads.manager-links.link"
LOOKUP = "google-ads.manager-links.lookup"
CLIENT = "google-ads.customers.create-client"
MANAGER_FIELDS = "--manager-customer-id 123 --client-customer-id 456"
LOOKUP_RIGHTS = f"--reader-account ads-reader --reader-grant {LOOKUP}"
INVITE_RESOURCE = "customers/123/customerClientLinks/456~7"
ACTIVE_RESOURCE = "customers/456/customerManagerLinks/123~7"


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def do_GET(self):
        self.reply()

    def do_POST(self):
        self.reply()

    def reply(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.seen.append((
            self.command, self.headers.get("Host"), self.path, body,
            self.headers.get("Authorization"), self.headers.get("developer-token"),
            self.headers.get("login-customer-id"),
        ))
        if not self.server.replies:
            self.server.replies.append((500, b'{"error":{"code":500}}'))
        status, response = self.server.replies.popleft()
        if response is None:
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            return
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        try:
            self.wfile.write(response)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            pass

    def log_message(self, *_args):
        pass


def json_body(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()


def command(op, alias, operands="", dev=None, other=""):
    flags = shlex.split(f"{op} --account {alias} --grant {op} {operands} {other}")
    if dev:
        flags += ["--related-grant", f"{op}@{dev}"]
    return flags


def reply(value):
    return (200, json_body(value))


def exchange(method, host, target, body=None, customer=None):
    return (
        method, host, target, b"" if body is None else json_body(body),
        "Bearer synthetic-marketing-bearer",
        "synthetic-marketing-developer" if host == ADS else None,
        customer,
    )


def auth_journey(driver, root, ca, server):
    home = root / "auth"
    home.mkdir(mode=0o700)
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    env.update({name: str(home) for name in ("TMPDIR", "TMP", "TEMP")})
    pkce = home / "pkce.packet"
    write_private(pkce, legacy_packet(decision("pkce", "pkce-reader"), client_file()))
    imported = home / "import.packet"
    write_private(imported, legacy_packet(decision("bearer-import", "import-reader"),
                                         import_file(1120, ACCESS, REFRESH, CLIENT_PRIVATE)))

    def token(access, refresh):
        return reply({"access_token": access, "refresh_token": refresh, "expires_in": 120, "scope": SCOPE})

    def identity(**overrides):
        return reply(dict({"sub": SUBJECT, "aud": OAUTH_CLIENT_ID, "scope": SCOPE,
                           "iss": ISSUER, "exp": "9900"}, **overrides))

    def run(verb, *, status, exchanges=(), packet=None, fault="none", account="pkce-reader",
            presented=False, code=0, no_browser=False):
        # The parent social gate supplies the loopback-only Seatbelt profile.
        # The driver pins the OAuth host to this private TLS peer.
        assert not server.seen and not server.replies
        server.replies.extend(response for _, _, response in exchanges)
        args = [driver, home, ca, str(server.server_port), fault, "auth",
                verb, "--account", account, "--role", ROLE]
        if no_browser:
            args.append("--no-browser")
        try:
            if packet is None:
                proc = subprocess.run(args, stdin=subprocess.DEVNULL, cwd=home, env=env, capture_output=True, timeout=15)
            else:
                with packet.open("rb") as source:
                    proc = subprocess.run(args, stdin=source, cwd=home, env=env, capture_output=True, timeout=15)
        except subprocess.TimeoutExpired:
            raise AssertionError("offline Google Marketing auth driver timed out") from None
        assert_private_output(proc.stdout, proc.stderr)
        assert proc.returncode == 0 and not proc.stderr, "offline auth fixture child failed"
        expected = f"{code} {str(presented).lower()}\n".encode() + status
        assert proc.stdout == expected, "unexpected offline auth exit, presentation or public status"
        assert len(server.seen) == len(exchanges) and not server.replies, "unexpected OAuth exchange count"
        for observed, (target, expected_form, _) in zip(server.seen, exchanges, strict=True):
            form_name = expected_form.get("grant_type", "tokeninfo")
            method, host, path, body, authorization, developer, customer = observed
            assert (method, host, path, authorization, developer, customer) == (
                "POST", OAUTH, target, None, None, None,
            ), "unexpected OAuth request route or credential headers"
            try:
                form = parse_qs(body.decode("ascii"), strict_parsing=True, keep_blank_values=True)
                if expected_form.get("grant_type") == "authorization_code":
                    verifier, = form.pop("code_verifier")
                    redirect, = form.pop("redirect_uri")
                    uri = urlsplit(redirect)
                    assert (uri.scheme, uri.hostname, uri.path, uri.query, uri.fragment) == (
                        "http", "127.0.0.1", "/", "", "",
                    ) and uri.port is not None, "unexpected PKCE redirect"
                    assert len(verifier) == 43 and all(c.isalnum() or c in "-_" for c in verifier), (
                        "unexpected PKCE verifier"
                    )
            except (KeyError, ValueError):
                raise AssertionError(f"invalid OAuth {form_name} request form") from None
            assert form == {key: [value] for key, value in expected_form.items()}, (
                f"unexpected OAuth {form_name} request form"
            )
        server.seen.clear()

    exchange_code = {"grant_type": "authorization_code", "code": CODE,
                     "client_id": OAUTH_CLIENT_ID, "client_secret": CLIENT_PRIVATE}
    def sign_in(observed_identity):
        return (("/token", exchange_code, token(ACCESS, REFRESH)),
                ("/tokeninfo", {"access_token": ACCESS}, observed_identity))

    def rotate(key, access, next_key):
        form = {"grant_type": "refresh_token", "refresh_token": key,
                "client_id": OAUTH_CLIENT_ID, "client_secret": CLIENT_PRIVATE}
        return (("/token", form, token(access, next_key)),
                ("/tokeninfo", {"access_token": access}, identity()))

    run("login", packet=pkce, fault="bad-state", code=1, status=b"conflict\n", presented=True)
    run("status", code=1, status=b"absent\n")
    for wrong in ({"sub": "foreign-subject"}, {"aud": "foreign-client"},
                  {"scope": SCOPE + " extra"}, {"iss": "https://fixture.test"}, {"exp": "1119"}):
        run("login", packet=pkce, exchanges=sign_in(identity(**wrong)), code=1,
            status=b"conflict\n", presented=True, no_browser=True)
        run("status", code=1, status=b"absent\n")
    # Both login spellings use manual presentation. Status only reopens local state.
    run("login", packet=pkce, exchanges=sign_in(identity()), status=b"ok\n", presented=True)
    run("status", status=b"active\n")
    run("refresh", exchanges=rotate(REFRESH, ROTATED, NEXT_REFRESH), status=b"ok\n")
    run("login", packet=pkce, exchanges=sign_in(identity(sub="foreign-subject")),
        code=1, status=b"conflict\n", presented=True, no_browser=True)
    run("refresh", exchanges=rotate(NEXT_REFRESH, ROTATED, NEXT_REFRESH), status=b"ok\n")
    run("status", status=b"active\n")
    run("logout", status=b"ok\n")
    run("status", status=b"revoked\n")
    run("login", packet=imported, account="import-reader", code=1, status=b"conflict\n",
        exchanges=(("/tokeninfo", {"access_token": ACCESS}, identity(aud="foreign-client")),))
    run("status", account="import-reader", code=1, status=b"absent\n")
    run("login", packet=imported, account="import-reader", status=b"ok\n",
        exchanges=(("/tokeninfo", {"access_token": ACCESS}, identity()),))
    run("status", account="import-reader", status=b"active\n")
    run("logout", account="import-reader", status=b"ok\n")
    run("status", account="import-reader", status=b"revoked\n")


def probe(driver, directory, ca, server):
    def invoke(args, *, fault="none", mode="run", replies=(), expected=(), base=directory):
        assert not server.seen and not server.replies
        server.replies.extend(replies)
        proc = subprocess.run(
            [driver, base, ca, str(server.server_port), fault, mode, *args],
            check=True, text=True, capture_output=True, timeout=15,
        )
        assert "synthetic-marketing-bearer" not in proc.stdout + proc.stderr
        assert "synthetic-marketing-developer" not in proc.stdout + proc.stderr
        assert list(server.seen) == list(expected), (args, list(server.seen))
        server.seen.clear()
        assert not server.replies, (args, server.replies)
        return proc.stdout.splitlines()

    def run(args, **options):
        result = invoke(args, **options)
        status = result[0].split()
        return int(status[0]), status[1], int(status[2]), int(status[3]), (
            json.loads(result[1]) if len(result) > 1 else None
        )

    def approve(args, **options):
        code, category, _, _, document = run(args + ["--plan"], **options)
        assert (code, category) == (0, "Complete"), (code, category)
        assert document["expires"] == 1300
        assert len(document["intent"]) == len(document["apply"]) == 32
        assert len(document["confirm"]) == 64
        return document

    def approval_flags(approval):
        return ["--apply", approval["apply"], "--confirm", approval["confirm"]]

    invoke([], mode="seed")
    readers = [
        ("google-ads.accessible-customers", "ads-reader", "", "reader-dev",
         exchange("GET", ADS, "/v25/customers:listAccessibleCustomers")),
        ("google-ads.search", "ads-reader", "--customer-id 123 --query 'SELECT campaign.id FROM campaign'", "reader-dev",
         exchange("POST", ADS, "/v25/customers/123/googleAds:search", {"query": "SELECT campaign.id FROM campaign"})),
        ("google-ads.agency-search", "ads-reader", "--customer-id 123", "reader-dev",
         exchange("POST", ADS, "/v25/customers/123/googleAds:search", {"query":
            "SELECT customer_client.id, customer_client.descriptive_name, customer_client.manager, "
            "customer_client.level FROM customer_client WHERE customer_client.level <= 1"})),
        ("google-ads.keyword-ideas", "ads-reader", """--customer-id 123 --request-json '{"z":[{"z":1,"a":2}],"a":3}'""",
         "reader-dev", exchange("POST", ADS, "/v25/customers/123:generateKeywordIdeas", {"z": [{"z": 1, "a": 2}], "a": 3})),
        ("adsense.accounts", "sense", "", None, exchange("GET", SENSE, "/v2/accounts")),
        ("adsense.report", "sense", "--target-account pub-1 --metric ESTIMATED_EARNINGS --dimension COUNTRY_CODE --date-range TODAY",
         None, exchange("GET", SENSE, "/v2/accounts/pub-1/reports:generate?metrics=ESTIMATED_EARNINGS&dimensions=COUNTRY_CODE&dateRange=TODAY")),
        ("admob.accounts", "mob", "", None, exchange("GET", MOB, "/v1/accounts")),
        ("analytics-data.metadata", "data", "--property 123", None, exchange("GET", DATA, "/v1beta/properties/123/metadata")),
        ("analytics-data.run-report", "data", "--property 123 --request-json '{}'", None,
         exchange("POST", DATA, "/v1beta/properties/123:runReport", {})),
        ("analytics-data.check-compatibility", "data", "--property 123 --request-json '{}'", None,
         exchange("POST", DATA, "/v1beta/properties/123:checkCompatibility", {})),
        ("search-console.sites", "console", "", None, exchange("GET", WEBMASTERS, "/webmasters/v3/sites")),
        ("search-console.search-analytics", "console", "--site https://fixture.test/ --request-json '{}'", None,
         exchange("POST", WEBMASTERS, "/webmasters/v3/sites/https:%2F%2Ffixture.test%2F/searchAnalytics/query", {})),
        ("search-console.inspect", "console", """--request-json '{"siteUrl":"https://fixture.test/","inspectionUrl":"https://fixture.test/page"}'""",
         None, exchange("POST", INSPECT, "/v1/urlInspection/index:inspect", {
             "siteUrl": "https://fixture.test/", "inspectionUrl": "https://fixture.test/page",
         })),
    ]
    for op, resource in [("sites", "sites"), ("ad-clients", "adclients"),
                         ("policy-issues", "policyIssues"), ("payments", "payments")]:
        readers.append((f"adsense.{op}", "sense", "--target-account pub-1", None,
                        exchange("GET", SENSE, f"/v2/accounts/pub-1/{resource}")))
    for op, resource in [("apps", "apps"), ("adunits", "adUnits"), ("ad-sources", "adSources"),
                         ("mediation-groups", "mediationGroups")]:
        readers.append((f"admob.{op}", "mob", "--target-account pub-1 --api-version v1beta", None,
                        exchange("GET", MOB, f"/v1beta/accounts/pub-1/{resource}")))
    for product in ("network", "mediation"):
        for version in ("v1", "v1beta"):
            readers.append((f"admob.{product}-report", "mob",
                            f"--target-account pub-1 --api-version {version} --request-json '{{}}'", None,
                            exchange("POST", MOB, f"/{version}/accounts/pub-1/{product}Report:generate", {})))
    for op, alias, operands, dev, request in readers:
        result = run(command(op, alias, operands, dev), replies=[(200, b'{"z":2,"a":1}')], expected=[request])
        assert result == (0, "Complete", 0, 1, {"a": 1, "z": 2}), (op, result)
    malformed = command("google-ads.keyword-ideas", "ads-reader", """--customer-id 123 --request-json '{"x":1,"x":2}'""", "reader-dev")
    assert run(malformed)[0] != 0
    assert run(command("google-ads.accessible-customers", "ads-reader"))[0] == 2
    assert run(command("analytics-data.metadata", "ads-reader", "--property 123"))[0] == 2
    assert run(command("search-console.search-analytics", "console", "--site https://other.test/ --request-json '{}'"))[0] == 2
    assert run(command("admob.apps", "mob", "--target-account pub-1 --api-version v9"))[0] == 2
    request = exchange("GET", SENSE, "/v2/accounts")
    for invalid in (b'{"items":[],"items":[]}', b'{} {}', b'{"value":"synthetic-marketing-bearer"}', b' ' * (8*1024*1024+1)):
        assert run(command("adsense.accounts", "sense"), replies=[(200, invalid)], expected=[request])[0] != 0

    fields = "--customer-id 123 --name paused --budget-micros 500000000 --allow-paid"
    args = command(CAMPAIGN, "ads-writer", fields, "writer-dev")
    budget = "customers/123/campaignBudgets/-1"
    request_body = {
        "mutateOperations": [
            {"campaignBudgetOperation": {"create": {
                "amountMicros": "500000000", "deliveryMethod": "STANDARD", "name": "paused budget",
                "resourceName": budget}}},
            {"campaignOperation": {"create": {
                "advertisingChannelType": "SEARCH", "campaignBudget": budget, "manualCpc": {},
                "name": "paused", "networkSettings": {
                    "targetContentNetwork": False, "targetGoogleSearch": True,
                    "targetPartnerSearchNetwork": False, "targetSearchNetwork": True}, "status": "PAUSED"}}},
        ], "partialFailure": False, "validateOnly": False,
    }
    url = "/v25/customers/123/googleAds:mutate"
    validate = command(CAMPAIGN + ".validate", "ads-writer", fields.removesuffix(" --allow-paid"), "writer-dev")
    assert run(validate, replies=[reply({})],
               expected=[exchange("POST", ADS, url, dict(request_body, validateOnly=True), "123")])[0] == 0
    assert run(command(CAMPAIGN, "ads-writer", fields.replace("500000000", "500000001"), "writer-dev") + ["--plan"])[0] == 2
    assert run([flag for flag in args if flag != "--allow-paid"] + ["--plan"])[0] == 2
    approval = approve(args)
    confirm = ["--confirm-customer-id", "123"]
    for bad in (
        command(CAMPAIGN, "ads-writer", fields.replace("500000000", "499999999"), "writer-dev") + confirm,
        command(CAMPAIGN, "ads-writer", fields.replace("123", "456"), "writer-dev") + ["--confirm-customer-id", "456"],
        args + ["--confirm-customer-id", "456"],
    ):
        assert run(bad + approval_flags(approval))[0] == 2
    assert run(args + confirm + approval_flags(approval), fault="expired")[0] == 2
    assert run(args + confirm + approval_flags(approval), fault="rollback")[0] == 2
    campaign_reply = {"mutateOperationResponses": [
        {"campaignBudgetResult": {"resourceName": "customers/123/campaignBudgets/44"}},
        {"campaignResult": {"resourceName": "customers/123/campaigns/45"}},
    ]}
    request = exchange("POST", ADS, url, request_body, "123")
    assert run(args + confirm + approval_flags(approval), replies=[reply(campaign_reply)], expected=[request])[:4] == (0, "Complete", 1, 1)
    status = command(CAMPAIGN, "ads-writer") + ["--status", approval["intent"]]
    assert run(status)[4]["correlation"] == "customers/123/campaigns/45"
    assert run(args + confirm + approval_flags(approval))[0] == 2
    assert run(args + confirm + approval_flags(approve(args)))[0:2] == (1, "Unknown")
    short = command(CAMPAIGN, "ads-writer", fields.replace("paused", "short-output"), "writer-dev")
    short_approval = approve(short)
    budget_input = request_body["mutateOperations"][0]["campaignBudgetOperation"]["create"]
    campaign_input = request_body["mutateOperations"][1]["campaignOperation"]["create"]
    budget_input["name"], campaign_input["name"] = "short-output budget", "short-output"
    short_run = run(short + confirm + approval_flags(short_approval), mode="short",
                    replies=[reply(campaign_reply)], expected=[exchange("POST", ADS, url, request_body, "123")])
    assert short_run[:4] == (1, "Complete", 1, 1) and short_run[4] is None
    assert run(command(CAMPAIGN, "ads-writer") + ["--status", short_approval["intent"]])[0] == 0

    resources = [
        ("campaigns", "campaigns", "45"), ("campaign-budgets", "campaignBudgets", "45"),
        ("ad-groups", "adGroups", "45"), ("ad-group-ads", "adGroupAds", "45~67"),
        ("ad-group-criteria", "adGroupCriteria", "45~67"), ("campaign-criteria", "campaignCriteria", "45~67"),
    ]
    for op_name, collection, identifying in resources:
        op = f"google-ads.remove.{op_name}"
        resource = f"customers/123/{collection}/{identifying}"
        args = command(op, "ads-deleter", f"--customer-id 123 --resource-name {resource}", "deleter-dev")
        valid = command(op + ".validate", "ads-deleter", f"--customer-id 123 --resource-name {resource}", "deleter-dev")
        url = f"/v25/customers/123/{collection}:mutate"
        assert run(valid, replies=[reply({})], expected=[exchange("POST", ADS, url,
            {"operations": [{"remove": resource}], "validateOnly": True}, "123")])[0] == 0
        approval = approve(args)
        confirmation = ["--confirm-customer-id", "123", "--confirm-resource-name", resource]
        assert run(args + confirmation + approval_flags(approval),
                   replies=[reply({"results": [{"resourceName": resource}]})],
                   expected=[exchange("POST", ADS, url, {"operations": [{"remove": resource}], "validateOnly": False}, "123")])[0] == 0
    malformed = command("google-ads.remove.campaigns", "ads-deleter", "--customer-id 123 --resource-name customers/123/adGroups/45", "deleter-dev")
    assert run(malformed + ["--plan"])[0] == 2

    native = command("admob.adunits.create-native.plan", "mob",
                     "--target-account pub-1 --app app-1 --name native")
    assert run(native)[4] == {"account": "accounts/pub-1", "adUnit": {"adFormat": "NATIVE", "appId": "app-1", "displayName": "native"}}
    assert run(command("admob.adunits.create-native.validate", "mob"))[0] == 2
    assert run(native + ["--apply", "a"*32, "--confirm", "a"*64])[0] == 2
    client_fields = "--manager-customer-id 123 --name new --currency-code USD --time-zone Asia/Tokyo"
    client = command(CLIENT, "ads-manager", client_fields, "admin-dev")
    assert run(command(CLIENT + ".validate", "ads-manager", client_fields, "admin-dev"))[0] == 2
    approval = approve(client)
    assert run(client + ["--confirm-manager-customer-id", "123"] + approval_flags(approval),
               replies=[reply({"resourceName": "customers/789"})], expected=[exchange("POST", ADS,
               "/v25/customers/123:createCustomerClient",
               {"customerClient": {"currencyCode": "USD", "descriptiveName": "new", "timeZone": "Asia/Tokyo"}}, "123")])[0] == 0

    validate_fields = f"{LOOKUP_RIGHTS} --related-grant {LINK}.validate@ads-client"
    validate_link = command(LINK + ".validate", "ads-manager", MANAGER_FIELDS, "admin-dev", validate_fields)
    validate_link += ["--related-grant", LOOKUP + "@reader-dev"]
    invite = {"operation": {"create": {"clientCustomer": "customers/456", "status": "PENDING"}}, "validateOnly": False}
    invite_url = "/v25/customers/123/customerClientLinks:mutate"
    assert run(validate_link, replies=[reply({})], expected=[exchange("POST", ADS, invite_url,
               dict(invite, validateOnly=True), "123")])[:4] == (1, "Partial", 1, 0)

    args = command(LINK, "ads-manager", MANAGER_FIELDS, "admin-dev",
                   f"{LOOKUP_RIGHTS} --related-grant {LINK}@ads-client")
    args += ["--related-grant", LOOKUP + "@reader-dev"]
    approvals = approve(args, mode="saved")
    apply = args + approval_flags(approvals) + ["--confirm-manager-customer-id", "123", "--confirm-client-customer-id", "456"]
    binding = invoke(apply, mode="bind-fresh")[0]
    assert len(binding) == 64
    assert run(apply)[0] == 2  # Saved approval cannot move to the standalone route.
    assert run(apply, mode="saved", replies=[
        reply({"result": {"resourceName": INVITE_RESOURCE}}),
        reply({"results": [{"customerClientLink": {"managerLinkId": "7"}}]}),
        reply({"results": [{"resourceName": ACTIVE_RESOURCE}]}),
    ], expected=[
        exchange("POST", ADS, invite_url, invite, "123"),
        exchange("POST", ADS, "/v25/customers/123/googleAds:search", {"query":
            "SELECT customer_client_link.manager_link_id FROM customer_client_link "
            f"WHERE customer_client_link.resource_name = '{INVITE_RESOURCE}'"}, "123"),
        exchange("POST", ADS, "/v25/customers/456/customerManagerLinks:mutate", {"operations": [{
            "update": {"resourceName": ACTIVE_RESOURCE, "status": "ACTIVE"}, "updateMask": "status"}],
            "validateOnly": False}, "456"),
    ])[:4] == (0, "Complete", 3, 3)
    assert invoke(apply, mode="bind-resume")[0] == binding
    assert invoke(apply, mode="bind-fresh")[0] == "refused"
    assert run(apply, mode="saved")[0] == 2

    sent_invite = exchange("POST", ADS, invite_url, invite, "123")
    lookup_wire = exchange("POST", ADS, "/v25/customers/123/googleAds:search", {"query":
        "SELECT customer_client_link.manager_link_id FROM customer_client_link "
        f"WHERE customer_client_link.resource_name = '{INVITE_RESOURCE}'"}, "123")
    invite_reply = reply({"result": {"resourceName": INVITE_RESOURCE}})
    lookup_reply = reply({"results": [{"customerClientLink": {"managerLinkId": "7"}}]})
    for cut, replies, requests, prefix in (
        ("dropped-acknowledgement", [(200, None)], [sent_invite], 0),
        ("invite-receipt", [invite_reply], [sent_invite], 1),
        ("lookup-receipt", [invite_reply, lookup_reply], [sent_invite, lookup_wire], 2),
        ("wrong-lookup", [invite_reply, reply({"results": [{"customerClientLink": {"managerLinkId": "8"}}]})],
         [sent_invite, lookup_wire], 1),
    ):
        base = directory / cut
        base.mkdir(mode=0o700)
        invoke([], mode="seed", base=base)
        approval = approve(args, base=base)
        yes = ["--confirm-manager-customer-id", "123", "--confirm-client-customer-id", "456"]
        assert run(args + approval_flags(approval) + yes, base=base, fault=cut, replies=replies,
                   expected=requests)[0] == 1
        status = command(LINK, "ads-manager") + ["--status", approval["intent"]]
        recovered = run(status, base=base)
        assert recovered[3] == prefix, (cut, recovered)
        assert run(args + approval_flags(approve(args, base=base)) + yes, base=base)[0] == 1
        if prefix:
            reconcile = command(LOOKUP, "ads-reader", MANAGER_FIELDS + f" --resource-name {INVITE_RESOURCE}", "reader-dev")
            assert run(reconcile, base=base, replies=[lookup_reply], expected=[lookup_wire])[0] == 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    parser.add_argument("--work-root", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="googlemarketing-", dir=args.work_root.resolve()) as private:
        root = Path(private).resolve()
        ca, key = root / "fixture.pem", root / "fixture.key"
        names = ",".join("DNS:" + host for host in (ADS, SENSE, MOB, DATA, WEBMASTERS, INSPECT, OAUTH))
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=offline-google-marketing", "-addext", f"subjectAltName={names}",
             "-keyout", str(key), "-out", str(ca)], check=True, capture_output=True, timeout=20,
        )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Peer) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            server.seen, server.replies = deque(), deque()
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                probe(args.driver.resolve(), root, ca, server)
                auth_journey(args.driver.resolve(), root, ca, server)
            finally:
                server.shutdown()
                worker.join(timeout=15)
            assert not worker.is_alive()


if __name__ == "__main__":
    main()
