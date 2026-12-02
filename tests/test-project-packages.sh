#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
parser=scripts/read-project-packages.sh
actual=$(bash "$parser" config/project-packages.txt)
expected=$(printf '%s\n' ca-certificates curl git unzip zip xz-utils jq build-essential pkg-config php-cli php-curl php-mbstring php-xml php-zip php-bcmath php-intl php-sqlite3 composer python3 python3-pip python3-venv)
[[ "$actual" == "$expected" ]]
printf '# comment\n\ncurl\npython3-venv' > "$tmp/valid"
[[ $(bash "$parser" "$tmp/valid") == $'curl\npython3-venv' ]]
for invalid in '--allow-unauthenticated' '/tmp/package.deb' 'curl-' 'curl+' 'curl=1' 'curl other' '$(id)' 'curl*' 'curl/candidate' ''; do
  printf 'git\n%s\n' "$invalid" > "$tmp/invalid"
  if [[ -z "$invalid" ]]; then : > "$tmp/invalid"; fi
  if bash "$parser" "$tmp/invalid" > "$tmp/out" 2>/dev/null; then echo 'Invalid manifest accepted' >&2; exit 1; fi
  [[ ! -s "$tmp/out" ]]
done
printf 'git\ngit\n' > "$tmp/invalid"
if bash "$parser" "$tmp/invalid" >/dev/null 2>&1; then exit 1; fi
echo 'PASS: project dependency manifest preserves baseline and rejects unsafe entries'
