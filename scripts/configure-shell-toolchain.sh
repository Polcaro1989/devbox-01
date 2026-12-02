#!/usr/bin/env bash
set -euo pipefail

# Keep the installed SDK discoverable in both login and non-login Bash shells.
[[ -x "$HOME/.dotnet-actions/dotnet" ]] || { echo 'Installed .NET SDK not found' >&2; exit 1; }
begin='# BEGIN DEVBOX DOTNET PATH'
end='# END DEVBOX DOTNET PATH'
login="$HOME/.profile"
for candidate in "$HOME/.bash_profile" "$HOME/.bash_login"; do
  if [[ -f "$candidate" ]]; then login="$candidate"; break; fi
done
for profile in "$HOME/.bashrc" "$login"; do
  [[ ! -L "$profile" ]] || { echo 'Refusing to replace a symlinked shell profile' >&2; exit 1; }
  [[ ! -e "$profile" || -f "$profile" ]] || exit 1
  tmp=$(mktemp "$HOME/.devbox-profile.XXXXXX")
  if [[ -f "$profile" ]]; then
    if ! awk -v b="$begin" -v e="$end" '$0==b {if (inside) exit 2; inside=1; next} $0==e {if (!inside) exit 2; inside=0; next} !inside {print} END {if (inside) exit 2}' "$profile" > "$tmp"; then
      rm -f "$tmp"; echo 'Malformed managed profile block' >&2; exit 1
    fi
  fi
  output=$(mktemp "$HOME/.devbox-profile.XXXXXX")
  {
    cat <<'PROFILE'
# BEGIN DEVBOX DOTNET PATH
if [ -x "$HOME/.dotnet-actions/dotnet" ]; then
  export DOTNET_ROOT="$HOME/.dotnet-actions"
  case ":$PATH:" in *":$DOTNET_ROOT:"*) ;; *) export PATH="$DOTNET_ROOT:$PATH" ;; esac
  case ":$PATH:" in *":$HOME/.dotnet/tools:"*) ;; *) export PATH="$PATH:$HOME/.dotnet/tools" ;; esac
fi
# END DEVBOX DOTNET PATH
PROFILE
    cat "$tmp"
  } > "$output"
  if [[ -f "$profile" ]]; then chmod --reference="$profile" "$output"; fi
  mv -f "$output" "$profile"
  rm -f "$tmp"
done
echo 'PASS: .NET shell profiles configured'
