"""W3 actual DELETE path and exact independent destructive authority."""

import sys

from peer import DROP, HOST, TOKEN, entry, fixture, row


def main(binary):
    state = {"reply": []}

    def responder(call):
        method, path, query, body, authorization, host = call
        assert (method, query, body, authorization, host) == ("DELETE", {}, {}, "Bearer " + TOKEN, HOST)
        assert path == "/api/v4/groups/G"
        if state["reply"] is DROP:
            return DROP
        return 200, {"data": state["reply"]}

    with fixture(binary, responder) as (cli, peer):
        writer = [entry("tasks.update", "task", "T")]
        # The synthetic bearer can perform DELETE at the peer. The writer's
        # local product role still provides no group-removal authority.
        cli.login("write", "writer", writer)
        cli.login("fake-admin-scope", "writer", writer, scope="amReadWriteGroup", expected=2)
        cli.op("groups.delete", "write", "--group-id", "G", "--confirm-group-id", "G", "--plan",
               expected=3, result=False)
        cli.login("group-admin", "admin", [entry("groups.delete", "group", "G")])
        cli.op("groups.delete", "group-admin", "--group-id", "G", "--confirm-group-id", "OTHER", "--plan",
               expected=2, result=False)
        cli.op("groups.delete", "group-admin", "--group-id", "OTHER", "--confirm-group-id", "OTHER", "--plan",
               expected=3, result=False)
        assert peer.count() == 0

        fields = ["--group-id", "G", "--confirm-group-id", "G"]
        for specimen, result in [
            ([], "outcome_unknown"), ([row("FOREIGN")], "outcome_unknown"),
            ([row("G", accountId="foreign-tenant")], "outcome_unknown"),
            ([{"groupId": "G"}], "outcome_unknown"), (DROP, "outcome_unknown"),
            ([row("G")], "completed"), (["G"], "completed"),
        ]:
            state["reply"] = specimen
            before = peer.count()
            plan = cli.op("groups.delete", "group-admin", *fields, "--plan")
            assert plan["role"] == "admin" and plan["target"] == "G" and plan["effects"] == 1
            assert peer.count() == before
            command = [*fields, "--apply", plan["id"], "--confirm", plan["confirmation"]]
            code = 0 if result == "completed" else 4
            answer = cli.op("groups.delete", "group-admin", *command, expected=code)
            assert answer == ({"state": "completed", "id": "G"} if code == 0 else {"state": result})
            assert cli.op("groups.delete", "group-admin", "--status", plan["id"], expected=code) == answer
            cli.op("groups.delete", "group-admin", *command, expected=3)
            assert peer.count() == before + 1


if __name__ == "__main__":
    main(sys.argv[1])
