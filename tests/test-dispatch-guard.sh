#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
guard="$root/scripts/check-dispatch-guard.py"
[[ -f "$guard" ]] || {
  echo "FAIL: missing dispatch guard: $guard" >&2
  exit 1
}

d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT

cat > "$d/runs.json" <<'JSON'
{
  "workflow_runs": [
    {
      "id": 1001,
      "display_title": "Actions Server :: devbox-01 :: container_wordpress_2027",
      "status": "in_progress",
      "conclusion": null,
      "created_at": "2026-12-07T19:00:00Z"
    },
    {
      "id": 1002,
      "display_title": "Actions Server :: devbox-01 :: container_wordpress_2027",
      "status": "queued",
      "conclusion": null,
      "created_at": "2026-12-07T19:00:10Z"
    },
    {
      "id": 1003,
      "display_title": "Actions Server :: devbox-02 :: container_vogue_2027",
      "status": "queued",
      "conclusion": null,
      "created_at": "2026-12-07T19:00:11Z"
    },
    {
      "id": 999,
      "display_title": "Actions Server :: devbox-01 :: container_wordpress_2027",
      "status": "completed",
      "conclusion": "success",
      "created_at": "2026-12-07T18:00:00Z"
    }
  ]
}
JSON

target_1='Actions Server :: devbox-01 :: container_wordpress_2027'
target_2='Actions Server :: devbox-02 :: container_vogue_2027'

out="$(python3 "$guard" --fixture "$d/runs.json" --run-id 1001 --title "$target_1")"
grep -Fq 'proceed=true' <<<"$out" || { echo "FAIL: oldest active run must proceed" >&2; exit 1; }

out="$(python3 "$guard" --fixture "$d/runs.json" --run-id 1002 --title "$target_1")"
grep -Fq 'proceed=false' <<<"$out" || { echo "FAIL: duplicate active run must be rejected" >&2; exit 1; }
grep -Fq 'keeper_run_id=1001' <<<"$out" || { echo "FAIL: duplicate must identify keeper run" >&2; exit 1; }

out="$(python3 "$guard" --fixture "$d/runs.json" --run-id 1003 --title "$target_2")"
grep -Fq 'proceed=true' <<<"$out" || { echo "FAIL: independent devbox must proceed" >&2; exit 1; }

cat > "$d/completed-only.json" <<'JSON'
{
  "workflow_runs": [
    {
      "id": 2000,
      "display_title": "Actions Server :: devbox-01 :: container_wordpress_2027",
      "status": "completed",
      "conclusion": "success",
      "created_at": "2026-12-07T18:00:00Z"
    },
    {
      "id": 2001,
      "display_title": "Actions Server :: devbox-01 :: container_wordpress_2027",
      "status": "queued",
      "conclusion": null,
      "created_at": "2026-12-07T20:00:00Z"
    }
  ]
}
JSON
out="$(python3 "$guard" --fixture "$d/completed-only.json" --run-id 2001 --title "$target_1")"
grep -Fq 'proceed=true' <<<"$out" || { echo "FAIL: completed history must not block new run" >&2; exit 1; }

if python3 "$guard" --fixture "$d/runs.json" --run-id invalid --title "$target_1" >/dev/null 2>&1; then
  echo "FAIL: invalid run id accepted" >&2
  exit 1
fi

echo 'PASS: duplicate workflow dispatches are rejected per logical devbox identity'
