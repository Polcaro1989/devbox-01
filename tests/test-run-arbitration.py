#!/usr/bin/env python3
import json
import os
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "elect-actions-server.py"
TITLE = "Actions Server - devbox-01 - container_wordpress_2027"

def run_case(name, current_id, runs, expected_winner, handoff=""):
    with tempfile.TemporaryDirectory() as td:
        td = pathlib.Path(td)
        fixture = td / "runs.json"
        output = td / "output.txt"
        fixture.write_text(json.dumps({"workflow_runs": runs}), encoding="utf-8")
        env = os.environ.copy()
        env.update({
            "GITHUB_RUN_ID": str(current_id),
            "GITHUB_REPOSITORY": "Polcaro1989/devbox-01",
            "DEVBOX_NAME": "devbox-01",
            "DEVBOX_STATE_BRANCH": "container_wordpress_2027",
            "DEVBOX_HANDOFF_FROM_RUN_ID": handoff,
            "DEVBOX_ARBITER_FIXTURE_JSON": str(fixture),
            "GITHUB_OUTPUT": str(output),
        })
        proc = subprocess.run(
            ["python3", str(SCRIPT)],
            cwd=ROOT,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        if proc.returncode != 0:
            raise AssertionError(f"{name}: arbiter failed rc={proc.returncode}\n{proc.stdout}")
        values = {}
        for line in output.read_text(encoding="utf-8").splitlines():
            key, value = line.split("=", 1)
            values[key] = value
        actual = values.get("winner")
        if actual != expected_winner:
            raise AssertionError(
                f"{name}: expected winner={expected_winner}, got {actual}\n{proc.stdout}"
            )
        return proc.stdout

def wr(run_id, title=TITLE, status="in_progress"):
    return {"id": run_id, "display_title": title, "status": status}

if not SCRIPT.is_file():
    raise SystemExit(f"FAIL: missing arbiter implementation: {SCRIPT}")

run_case("single", 200, [wr(200)], "true")
run_case("older_duplicate_wins", 201, [wr(200), wr(201)], "false")
run_case("newer_duplicate_loses_to_current", 200, [wr(200), wr(201, status="queued")], "true")
run_case(
    "handoff_ignores_predecessor",
    301,
    [wr(300), wr(301)],
    "true",
    handoff="300",
)
run_case(
    "handoff_still_rejects_other_older_competitor",
    302,
    [wr(300), wr(301), wr(302)],
    "false",
    handoff="300",
)
run_case(
    "different_identity_does_not_block",
    400,
    [
        wr(399, "Actions Server - devbox-02 - container_vogue_2027"),
        wr(400),
    ],
    "true",
)
run_case(
    "completed_run_does_not_block",
    500,
    [wr(499, status="completed"), wr(500)],
    "true",
)

print("PASS: deterministic Actions Server arbitration isolates duplicates and handoffs")
