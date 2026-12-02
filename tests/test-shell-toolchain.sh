#!/usr/bin/env bash
set -euo pipefail
script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/configure-shell-toolchain.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME/.dotnet-actions"
printf '#!/bin/sh\nprintf "fixture-dotnet\\n"\n' > "$HOME/.dotnet-actions/dotnet"
chmod +x "$HOME/.dotnet-actions/dotnet"
printf '# existing rc\ncase $- in *i*) ;; *) return;; esac\n' > "$HOME/.bashrc"
printf '# existing login\n' > "$HOME/.bash_profile"
bash "$script"
cp "$HOME/.bashrc" "$tmp/first-rc"
cp "$HOME/.bash_profile" "$tmp/first-profile"
bash "$script"
cmp "$tmp/first-rc" "$HOME/.bashrc"
cmp "$tmp/first-profile" "$HOME/.bash_profile"
grep -Fx '# existing rc' "$HOME/.bashrc"
grep -Fx '# existing login' "$HOME/.bash_profile"
for profile in .bashrc .bash_profile; do
  env -i HOME="$HOME" PATH=/usr/bin:/bin bash --noprofile --norc -c 'source "$HOME/$1"; test "$DOTNET_ROOT" = "$HOME/.dotnet-actions"; test "$(dotnet)" = fixture-dotnet' bash "$profile"
done
rm "$HOME/.dotnet-actions/dotnet"
if bash "$script"; then echo 'Missing SDK unexpectedly accepted' >&2; exit 1; fi
echo 'PASS: shell PATH, idempotence, existing profile preservation and missing SDK rejection'
