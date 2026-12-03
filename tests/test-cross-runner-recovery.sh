#!/usr/bin/env bash
# Disposable, synthetic project recovery test. No real home, system data or secrets.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mode="$1"
dir="$(realpath -m "$2")"
mkdir -p "$dir"
export DEVBOX_STATE_PASSWORD=public-ci-fixture-only
export DEVBOX_STATE_BRANCH=qa
export DEVBOX_STATE_BACKEND=git
export DEVBOX_STATE_REMOTE_URL="$dir/state.git"
export PERSIST_LOCK_FILE="$dir/lock"
case "$mode" in
  save)
    test ! -e "$dir/state.git"
    mkdir -p "$dir/source/project" "$dir/source/.config"
    export PERSIST_ROOT="$dir/source"
    printf 'fixture-setting=true\n' > "$PERSIST_ROOT/.config/settings"
    printf '#!/bin/sh\nprintf "fixture-ok\\n"\n' > "$PERSIST_ROOT/project/run.sh"
    chmod 755 "$PERSIST_ROOT/project/run.sh"
    ln -s run.sh "$PERSIST_ROOT/project/link"
    python3 - "$PERSIST_ROOT/project/database.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT)")
    db.executemany("INSERT INTO items VALUES (?, ?)", [(1,"alpha"),(2,"beta")])
PY
    printf 'python3\nsqlite3\n' > "$PERSIST_ROOT/project/dependencies.txt"
    git init -q --bare "$DEVBOX_STATE_REMOTE_URL"
    bash "$root/scripts/save-git-state.sh"
    git --git-dir="$DEVBOX_STATE_REMOTE_URL" bundle create "$dir/state.bundle" refs/heads/qa
    (cd "$PERSIST_ROOT" && sha256sum .config/settings project/run.sh project/database.sqlite project/dependencies.txt) > "$dir/expected.sha256"
    cat /proc/sys/kernel/random/boot_id > "$dir/source.boot"
    ;;
  restore)
    test ! -e "$dir/source"
    test ! -e "$dir/state.git"
    test ! -e "$dir/restored"
    if [[ "${REQUIRE_DISTINCT_BOOT:-0}" == 1 ]]; then
      test "$(cat "$dir/source.boot")" != "$(cat /proc/sys/kernel/random/boot_id)"
    fi
    git clone --quiet --mirror "$dir/state.bundle" "$DEVBOX_STATE_REMOTE_URL"
    export PERSIST_ROOT="$dir/restored"
    bash "$root/scripts/restore-git-state.sh" --audit
    test ! -e "$PERSIST_ROOT"
    bash "$root/scripts/restore-git-state.sh"
    (cd "$PERSIST_ROOT" && sha256sum -c "$dir/expected.sha256")
    test "$(stat -c %a "$PERSIST_ROOT/project/run.sh")" = 755
    test "$(readlink "$PERSIST_ROOT/project/link")" = run.sh
    test "$(sh "$PERSIST_ROOT/project/run.sh")" = fixture-ok
    python3 - "$PERSIST_ROOT/project/database.sqlite" <<'PY'
import sqlite3, sys
with sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True) as db:
    assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
    assert db.execute("SELECT * FROM items ORDER BY id").fetchall() == [(1,"alpha"),(2,"beta")]
print("PASS: database integrity and rows")
PY
    echo 'PASS: project recovery on clean target'
    ;;
  *) exit 2 ;;
esac
