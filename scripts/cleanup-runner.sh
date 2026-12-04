#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

before_bytes="$(df --output=avail -B1 / | tail -n1 | tr -d ' ')"

echo '== Disk before cleanup =='
df -h /

# Keep only host infrastructure required by the devbox itself.
# Project runtimes/toolchains belong inside containers and are removed here
# so every fresh GitHub-hosted runner starts from the same minimal host state.
paths=(
  /usr/local/lib/android
  /usr/share/swift
  /opt/ghc
  /usr/local/.ghcup
  /opt/hostedtoolcache/CodeQL
  /opt/hostedtoolcache/Python
  /opt/hostedtoolcache/PyPy
  /opt/hostedtoolcache/Ruby
  /opt/hostedtoolcache/node
  /opt/hostedtoolcache/go
  /opt/hostedtoolcache/copilot-cli
  /opt/hostedtoolcache/Java_Temurin-Hotspot_jdk
  /usr/local/share/boost
  /usr/share/dotnet
  /usr/local/bin/node
  /usr/local/bin/npm
  /usr/local/bin/npx
  /usr/local/lib/node_modules
  /usr/bin/composer
)

for path in "${paths[@]}"; do
  if [[ -e "$path" ]]; then
    echo "Removing $path ($(sudo du -sh "$path" 2>/dev/null | awk '{print $1}' || echo unknown))"
    sudo rm -rf -- "$path"
  fi
done

# Remove APT-managed application runtimes while keeping the system Python
# interpreter used by persistence scripts.
installed_packages="$(dpkg-query -W -f='${binary:Package}\n' 2>/dev/null || true)"
runtime_packages="$(
  printf '%s\n' "$installed_packages" |
    grep -E '^(php($|-)|php[0-9]|temurin-[0-9]+-jdk$|ruby($|-)|ruby[0-9]|libruby|rubygems-integration$|rake$|ri$|python3-pip($|-)|python3-venv$|python3\.[0-9]+-venv$|ant$|ant-optional$)' |
    sort -u || true
)"

if [[ -n "$runtime_packages" ]]; then
  mapfile -t runtime_package_array <<<"$runtime_packages"
  echo "Purging ${#runtime_package_array[@]} host runtime package(s)"
  sudo apt-get purge -y "${runtime_package_array[@]}"
  sudo apt-get autoremove -y
fi

if command -v docker >/dev/null 2>&1; then
  docker system prune -af || true
fi

sudo apt-get clean
sudo rm -rf /var/cache/apt/archives/* /var/lib/apt/lists/*

after_bytes="$(df --output=avail -B1 / | tail -n1 | tr -d ' ')"
reclaimed_bytes=$((after_bytes - before_bytes))

printf 'Reclaimed: %s\n' "$(numfmt --to=iec-i --suffix=B "$reclaimed_bytes")"
echo '== Disk after cleanup =='
df -h /
