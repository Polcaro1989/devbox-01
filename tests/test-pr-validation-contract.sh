#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
from pathlib import Path
ci = Path(".github/workflows/ci.yml").read_text()
pr_path = Path(".github/workflows/pr-validation.yml")
assert "workflow_call:" in ci, "CI must expose reusable workflow_call"
assert "pull_request:" not in ci, "Privileged/general CI must not automatically run on PRs"
assert pr_path.is_file(), "Required PR validation workflow missing"
pr = pr_path.read_text()
for snippet in (
    "pull_request:", "branches: [main]", "trust-gate:", "verified-ci:",
    "head.repo.full_name", "github.repository", "needs: trust-gate",
    "uses: ./.github/workflows/ci.yml", "contents: read",
):
    assert snippet in pr, f"Missing safe PR validation contract: {snippet}"
assert "pull_request_target:" not in pr
assert "secrets:" not in pr
assert pr.index("trust-gate:") < pr.index("verified-ci:")
assert "exit 1" in pr, "Untrusted forks must fail-closed"
print("PASS: same-repo PR full CI with read-only permissions and fork rejection")
PY