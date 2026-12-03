#!/usr/bin/env bash
set -euo pipefail

STATE_BRANCH="${DEVBOX_STATE_BRANCH:-devbox-state}"
STATE_RELEASE_TAG="${DEVBOX_STATE_RELEASE_TAG:-devbox-state-latest}"
STATE_BACKEND="${DEVBOX_STATE_BACKEND:-auto}"
STATE_REPO="${DEVBOX_STATE_REPO:-}"
STATE_REMOTE_OVERRIDE="${DEVBOX_STATE_REMOTE_URL:-}"
STATE_TOKEN="${DEVBOX_STATE_TOKEN:-}"
STATE_PASSWORD="${DEVBOX_STATE_PASSWORD:-}"

state_require_env() {
  [[ -n "$STATE_PASSWORD" ]] || { echo 'DEVBOX_STATE_PASSWORD is required.' >&2; return 1; }

  if [[ -z "$STATE_REMOTE_OVERRIDE" ]]; then
    [[ -n "$STATE_REPO" ]] || { echo 'DEVBOX_STATE_REPO is required.' >&2; return 1; }
    [[ -n "$STATE_TOKEN" ]] || { echo 'DEVBOX_STATE_TOKEN is required.' >&2; return 1; }
  fi

  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    [[ -z "$STATE_TOKEN" ]] || echo "::add-mask::$STATE_TOKEN"
    echo "::add-mask::$STATE_PASSWORD"
  fi
}

state_remote_url() {
  if [[ -n "$STATE_REMOTE_OVERRIDE" ]]; then
    printf '%s\n' "$STATE_REMOTE_OVERRIDE"
  else
    printf 'https://github.com/%s.git\n' "$STATE_REPO"
  fi
}

state_prepare_git_auth() {
  local dir="$1"
  export GIT_TERMINAL_PROMPT=0

  if [[ -z "$STATE_TOKEN" ]]; then
    return 0
  fi

  local askpass="$dir/git-askpass.sh"
  cat > "$askpass" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  *Username*) printf '%s\n' 'x-access-token' ;;
  *Password*) printf '%s\n' "${DEVBOX_STATE_TOKEN:?DEVBOX_STATE_TOKEN is required}" ;;
  *) printf '\n' ;;
esac
EOF
  chmod 700 "$askpass"
  export GIT_ASKPASS="$askpass"
}

state_require_commands() {
  local missing=0
  local command_name
  for command_name in git tar zstd gpg sha256sum split flock; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
      echo "Missing required command: $command_name" >&2
      missing=1
    fi
  done
  (( missing == 0 ))
}

state_has_gh_api() {
  [[ -z "$STATE_REMOTE_OVERRIDE" && -n "$STATE_REPO" && -n "$STATE_TOKEN" ]] && command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1
}

state_probe_branch() {
  local repo_dir="$1"
  local output status

  set +e
  output="$(git -C "$repo_dir" ls-remote --exit-code --heads origin "refs/heads/$STATE_BRANCH" 2>&1)"
  status=$?
  set -e

  case "$status" in
    0) return 0 ;;
    2) return 2 ;;
    *)
      echo 'Unable to access the persistent state repository.' >&2
      [[ -z "$output" ]] || printf '%s\n' "$output" >&2
      return "$status"
      ;;
  esac
}

state_release_api_url() {
  printf 'https://%s/repos/%s/releases' "api.github.com" "$STATE_REPO"
}

state_release_json() {
  local out_file="$1"
  local url
  url="$(state_release_api_url)/tags/$STATE_RELEASE_TAG"
  local code
  code="$(curl -sS -o "$out_file" -w '%{http_code}' \
    -H "Authorization: Bearer $STATE_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$url")"
  printf '%s\n' "$code"
}

state_fetch_release_to_dir() {
  local dest_dir="$1"
  local rel_json="$dest_dir/release.json"
  local code
  code="$(state_release_json "$rel_json")"
  if [[ "$code" == "404" ]]; then
    return 2
  fi
  if [[ "$code" != "200" ]]; then
    echo "GitHub Release lookup failed with HTTP $code" >&2
    cat "$rel_json" >&2 || true
    return 1
  fi

  python3 - "$rel_json" "$dest_dir" "$STATE_TOKEN" <<'PYEOF'
import json, os, sys, urllib.request

rel_path, dest_dir, token = sys.argv[1:4]
with open(rel_path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

assets = data.get("assets") or []
if not assets:
    sys.exit(2)

for asset in assets:
    name = asset.get("name")
    url = asset.get("url")
    if not name or not url:
        continue
    req = urllib.request.Request(
        url,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/octet-stream",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    out_path = os.path.join(dest_dir, os.path.basename(name))
    with urllib.request.urlopen(req, timeout=120) as resp, open(out_path, "wb") as out:
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            out.write(chunk)
PYEOF
}

state_publish_release_from_dir() {
  local publish_dir="$1"
  local rel_json="$publish_dir/release_resp.json"
  local base_url rel_id upload_url code

  base_url="$(state_release_api_url)"
  code="$(state_release_json "$rel_json")"
  if [[ "$code" == "200" ]]; then
    rel_id="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["id"])' "$rel_json")"
    curl -sS -X DELETE \
      -H "Authorization: Bearer $STATE_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "${base_url}/${rel_id}" >/dev/null
  elif [[ "$code" != "404" ]]; then
    echo "GitHub Release pre-check failed with HTTP $code" >&2
    cat "$rel_json" >&2 || true
    return 1
  fi

  local create_json="$publish_dir/release_create.json"
  code="$(curl -sS -o "$create_json" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $STATE_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -d "{\"tag_name\":\"$STATE_RELEASE_TAG\",\"name\":\"$STATE_RELEASE_TAG\",\"body\":\"Automated encrypted devbox machine state snapshot\",\"draft\":false,\"prerelease\":false}" \
    "${base_url}")"

  if [[ "$code" != "201" ]]; then
    echo "GitHub Release creation failed with HTTP $code" >&2
    cat "$create_json" >&2 || true
    return 1
  fi

  upload_url="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["upload_url"].split("{",1)[0])' "$create_json")"

  python3 - "$publish_dir" "$upload_url" "$STATE_TOKEN" <<'PYEOF'
import os, sys, urllib.parse, urllib.request

publish_dir, upload_base, token = sys.argv[1:4]
files = sorted(
    f for f in os.listdir(publish_dir)
    if os.path.isfile(os.path.join(publish_dir, f)) and not f.startswith("release_")
)
if not files:
    raise RuntimeError("No snapshot files to upload to GitHub Release")

for fname in files:
    fpath = os.path.join(publish_dir, fname)
    with open(fpath, "rb") as fh:
        data = fh.read()
    q = urllib.parse.urlencode({"name": fname})
    url = f"{upload_base}?{q}"
    req = urllib.request.Request(
        url,
        data=data,
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/octet-stream",
            "Content-Length": str(len(data)),
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(req, timeout=300) as resp:
        if resp.status not in (200, 201):
            raise RuntimeError(f"Failed uploading asset {fname}: HTTP {resp.status}")
PYEOF
}

state_write_passphrase_file() {
  local file="$1"
  umask 077
  printf '%s\n' "$STATE_PASSWORD" > "$file"
  chmod 600 "$file"
}