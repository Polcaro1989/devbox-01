#!/usr/bin/env python3
import argparse
import json
import os
import sys
import urllib.parse
import urllib.request

ACTIVE_STATUSES = {"queued", "in_progress", "pending", "waiting", "requested"}


def fail(message: str) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(2)


def positive_int(value: str, label: str) -> int:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        fail(f"{label} must be a positive integer")
    if parsed <= 0:
        fail(f"{label} must be a positive integer")
    return parsed


def load_fixture(path: str) -> list[dict]:
    with open(path, "r", encoding="utf-8") as handle:
        payload = json.load(handle)
    runs = payload.get("workflow_runs")
    if not isinstance(runs, list):
        fail("fixture must contain workflow_runs")
    return runs


def fetch_runs(api_url: str, repository: str, workflow_file: str, token: str) -> list[dict]:
    if not token:
        fail("GITHUB_TOKEN is required")
    if not repository or "/" not in repository:
        fail("GITHUB_REPOSITORY must be owner/repo")

    result: list[dict] = []
    for page in range(1, 11):
        query = urllib.parse.urlencode(
            {"event": "workflow_dispatch", "per_page": 100, "page": page}
        )
        url = (
            f"{api_url.rstrip('/')}/repos/{repository}/actions/workflows/"
            f"{urllib.parse.quote(workflow_file, safe='')}/runs?{query}"
        )
        req = urllib.request.Request(
            url,
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": f"Bearer {token}",
                "X-GitHub-Api-Version": "2026-03-10",
                "User-Agent": "devbox-actions-server-arbiter",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as response:
                payload = json.load(response)
        except Exception as exc:
            fail(f"failed to query workflow runs: {exc}")

        page_runs = payload.get("workflow_runs")
        if not isinstance(page_runs, list):
            fail("GitHub response missing workflow_runs")
        result.extend(page_runs)
        if len(page_runs) < 100:
            break

    return result


def elect(
    runs: list[dict],
    current_run_id: int,
    title: str,
    handoff_from_run_id: int | None,
) -> tuple[bool, int]:
    candidates = {current_run_id}

    for run in runs:
        try:
            run_id = int(run.get("id"))
        except (TypeError, ValueError):
            continue
        if run_id <= 0:
            continue
        if run.get("display_title") != title:
            continue
        if run.get("status") not in ACTIVE_STATUSES:
            continue
        if handoff_from_run_id is not None and run_id == handoff_from_run_id:
            continue
        candidates.add(run_id)

    keeper = min(candidates)
    return keeper == current_run_id, keeper


def write_outputs(winner: bool, keeper: int) -> None:
    winner_text = "true" if winner else "false"
    print(f"winner={winner_text}")
    print(f"keeper_run_id={keeper}")

    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"winner={winner_text}\n")
            handle.write(f"keeper_run_id={keeper}\n")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--fixture")
    parser.add_argument("--run-id")
    parser.add_argument("--title")
    parser.add_argument("--handoff-run-id")
    args = parser.parse_args()

    current_id = positive_int(
        args.run_id or os.environ.get("GITHUB_RUN_ID", ""), "run id"
    )

    devbox_name = os.environ.get("DEVBOX_NAME", "devbox-01")
    state_branch = os.environ.get(
        "DEVBOX_STATE_BRANCH", "container_wordpress_2027"
    )
    title = args.title or os.environ.get(
        "DEVBOX_RUN_TITLE",
        f"Actions Server - {devbox_name} - {state_branch}",
    )

    raw_handoff = (
        args.handoff_run_id
        if args.handoff_run_id is not None
        else os.environ.get("DEVBOX_HANDOFF_FROM_RUN_ID", "")
    )
    handoff = positive_int(raw_handoff, "handoff run id") if raw_handoff else None

    fixture = args.fixture or os.environ.get("DEVBOX_ARBITER_FIXTURE_JSON", "")
    if fixture:
        runs = load_fixture(fixture)
    else:
        runs = fetch_runs(
            os.environ.get("GITHUB_API_URL", "https://api.github.com"),
            os.environ.get("GITHUB_REPOSITORY", ""),
            os.environ.get("DEVBOX_WORKFLOW_FILE", "actions-desktop.yml"),
            os.environ.get("GITHUB_TOKEN", ""),
        )

    winner, keeper = elect(runs, current_id, title, handoff)
    write_outputs(winner, keeper)

    if winner:
        print(f"Canonical Actions Server run elected: {current_id}")
    else:
        print(
            f"Duplicate Actions Server run rejected: {current_id}; "
            f"keeper={keeper}"
        )


if __name__ == "__main__":
    main()
