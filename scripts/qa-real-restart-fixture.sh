#!/usr/bin/env bash
# Live ATDD fixture: real SQLite data in Docker named volume + running container.
# Enabled only for explicitly opted-in short-cycle QA workflow dispatches.
set -Eeuo pipefail
mode="${1:?seed or verify}"
name="${DEVBOX_NAME:?DEVBOX_NAME required}"
branch="${DEVBOX_STATE_BRANCH:?DEVBOX_STATE_BRANCH required}"
[[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]{0,62}$ ]] || exit 2
git check-ref-format --branch "$branch" >/dev/null
[[ "${DEVBOX_QA_FIXTURE:-0}" == 1 && "${DEVBOX_SESSION_SECONDS:-}" =~ ^[1-9][0-9]?$ ]] || {
  echo 'Real QA fixture is permitted only in explicitly marked short-cycle sessions.' >&2
  exit 2
}
[[ "$branch" =~ ^qa- && "$name" =~ ^devbox-qa- ]] || {
  echo 'Real QA fixtures require dedicated QA state branches and identities.' >&2
  exit 2
}
volume="devbox_qa_${name//-/_}"
container="devbox-qa-${name#devbox-qa-}"
marker_dir="/home/runner/.devbox-qa"
marker="$marker_dir/fixture.txt"
mkdir -p "$marker_dir"
case "$mode" in
  seed)
    if [[ -e "$marker" ]] || docker container inspect "$container" >/dev/null 2>&1; then
      echo 'QA fixture already exists; refusing to overwrite.' >&2; exit 1
    fi
    docker volume create "$volume" >/dev/null
    docker run --rm -e "QA_NAME=$name" -e "QA_BRANCH=$branch" \
      -v "$volume:/data" python:3.13-alpine python -c '
import os, sqlite3
conn=sqlite3.connect("/data/recovery.db")
conn.execute("CREATE TABLE marker (id INTEGER PRIMARY KEY, name TEXT NOT NULL, branch TEXT NOT NULL)")
conn.execute("INSERT INTO marker VALUES (1, ?, ?)",(os.environ["QA_NAME"],os.environ["QA_BRANCH"]))
conn.commit()
assert conn.execute("PRAGMA integrity_check").fetchone()==("ok",)
conn.close()
'
    # --init forwards termination signals; the application also explicitly
    # commits to graceful SIGTERM to prevent Docker SIGKILL/exit 137.
    docker run -d --init --name "$container" -v "$volume:/data" \
      python:3.13-alpine python -c 'import signal,sys,time; signal.signal(signal.SIGTERM,lambda *_:sys.exit(0)); time.sleep(18000)' >/dev/null
    test "$(docker inspect --format '{{.State.Running}}' "$container")" == true
    printf '%s\n%s\n%s\n' "$name" "$branch" "$volume" > "$marker"
    echo 'PASS: real SQLite transaction and running Docker container seeded in dedicated QA state.'
    ;;
  verify)
    [[ -f "$marker" && "$(sed -n '1p' "$marker")" == "$name" && \
      "$(sed -n '2p' "$marker")" == "$branch" && \
      "$(sed -n '3p' "$marker")" == "$volume" ]] || {
      echo 'QA marker was not restored in the correct state branch.' >&2; exit 1
    }
    test "$(docker inspect --format '{{.State.Running}}' "$container")" == true
    docker volume inspect "$volume" >/dev/null
    docker run --rm -e "QA_NAME=$name" -e "QA_BRANCH=$branch" \
      -v "$volume:/data:ro" python:3.13-alpine python -c '
import os, sqlite3
conn=sqlite3.connect("file:/data/recovery.db?mode=ro", uri=True)
assert conn.execute("PRAGMA integrity_check").fetchone()==("ok",)
assert conn.execute("SELECT id, name, branch FROM marker").fetchone()==(
  1,os.environ["QA_NAME"],os.environ["QA_BRANCH"])
conn.close()
'
    echo 'PASS: real restarted runner restored the exact SQLite row, named volume, active container and branch identity.'
    ;;
  *) echo 'Usage: qa-real-restart-fixture.sh seed|verify' >&2; exit 2 ;;
esac
