"""Independent human full rerun while an unrelated catalog serves queries."""
from contextlib import ExitStack
import json
import os

import process as work


def independent_repeat(cli, probe, driver, evidence, *, Server, seeded, launch, open_work, entries):
    home, store = work.run_store("repeat", cli, [work.chain("repeat", work.compose("root", {"repeat": 7}))],
                                 completion={"gates": [], "verification": [], "acceptance": [], "requiresHumanAccept": True})
    initial = work.receipt(home, 0)
    assert initial["taskState"] == "needsDecision" and work.task_row(store) == ("needsDecision", 3, 2)
    with ExitStack() as stack:
        catalog = seeded(stack, cli)
        token = "a" * 64
        server = stack.enter_context(Server(cli, catalog.env, catalog.fds, catalog.path / "cwd",
                                            evidence, "independent-catalog", ("--read",), token))
        query = json.dumps({"query": "{ __typename }"}).encode()

        def serve():
            status, data = server.request(query)
            assert status == 200 and "data" in json.loads(data)

        serve()
        work.refused(home, store, ("run", "task-1"), "task is not runnable")
        work.refused(home, store, ("decide", "task-1", "--rerun", "--expected-version", "2"), "task version conflict")
        work.decide_rerun(home, 3)
        assert work.task_row(store) == ("scheduled", 4, 2)
        human, = store.sql("SELECT id,session_id,payload_json FROM work_decisions WHERE json_extract(payload_json,'$.producer')='human'")
        assert human[1] == initial["sessionId"] and json.loads(human[2])["attempt_id"] == initial["attemptId"]
        with launch(driver, home, evidence, "composed-no-rerun") as (desk, _):
            open_work(desk)
            desk.run("absent start", "absent request")
            desk.finish()
            assert not entries(desk)
        partial = json.loads(human[2])
        partial["kind"]["fromStepId"] = "root"
        store.sql("UPDATE work_decisions SET payload_json=? WHERE id=?", (work.compact(partial), human[0]))
        work.refused(home, store, ("run", "task-1"), "a prior attempt requires a full rerun decision")
        store.sql("UPDATE work_decisions SET payload_json=? WHERE id=?", (human[2], human[0]))
        with work.held_work(probe, home.env, "work-delivery-after", ["task", "run", "task-1"]) as (child, control):
            serve()
            assert work.task_row(store) == ("running", 5, 3)
            os.write(control, b"R")
            out, err = child.communicate(timeout=20)
            (evidence / "independent-rerun.log").write_bytes(out + err + f"\nexit status: {child.returncode}\n".encode())
            assert child.returncode == 0 and not err
            result = json.loads(out)
            assert result["sessionId"] != initial["sessionId"]
            work.check_session(store, result["sessionId"], "completed", [{"repeat": 7}])
        assert store.sql("SELECT generation FROM work_attempts ORDER BY generation") == [(1,), (2,)]
        assert store.sql("SELECT json_extract(payload_json,'$.kind.kind') FROM work_decisions ORDER BY rowid") == [("start",), ("rerun",)]
        serve()
    (evidence / "independent-catalog.exit").write_text(f"exit status: {server.proc.returncode}\n")

