#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

before_bytes="$(df --output=avail -B1 / | tail -n1 | tr -d ' ')"

echo '== Disk before cleanup =='
df -h /

# GitHub-hosted images may provision a base-image swapfile. The devbox runs
# project workloads in containers and intentionally keeps the host lean, so disable
# and remove only this file-backed swap area on every fresh runner.
if swapon --show=NAME --noheadings 2>/dev/null | grep -Fxq '/swapfile'; then
  echo 'Disabling base-image /swapfile'
  sudo swapoff /swapfile
fi
if [[ -e /swapfile ]]; then
  echo 'Removing /swapfile'
  sudo rm -f /swapfile
fi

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
  /home/runner/.dotnet
  /home/runner/.rustup
  /home/runner/.cargo
  /home/runner/.nvm
  /home/runner/.composer
  /home/runner/.ghcup
  /usr/local/n
  /usr/local/share/powershell
  /opt/microsoft/powershell
  /usr/bin/pwsh
  /opt/microsoft/msedge
  /opt/google/chrome
  /usr/local/share/chromium
  /usr/bin/chromium-browser
  /usr/local/share/chromedriver-linux64
  /usr/local/share/gecko_driver
  /usr/local/share/edge_driver
  /opt/az
  /usr/local/aws-cli
  /usr/local/aws-sam-cli
  /usr/local/sessionmanagerplugin
  /usr/local/bin/aws
  /usr/local/bin/aws_completer
  /usr/local/bin/sam
  /opt/pipx
  /opt/pipx_bin
  /usr/local/share/vcpkg
  /usr/local/share/cmake-4.5
  /usr/local/bin/cmake
  /usr/local/bin/ctest
  /usr/local/bin/cpack
  /usr/local/bin/ccmake
  /usr/local/bin/cmake-gui
  /usr/local/bin/ninja
  /usr/local/bin/helm
  /usr/local/bin/minikube
  /usr/local/bin/kind
  /usr/local/bin/kustomize
  /usr/local/bin/packer
  /usr/local/bin/bicep
  /usr/local/bin/azcopy
  /usr/local/bin/stack
  /usr/local/bin/phpunit
  /usr/share/apache-maven-*
  /usr/share/gradle-*
  /usr/bin/mvn
  /usr/bin/gradle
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
    grep -E '^(php($|-)|php[0-9]|temurin-[0-9]+-jdk$|ruby($|-)|ruby[0-9]|libruby|rubygems-integration$|rake$|ri$|python3-pip($|-)|python3-venv$|python3\.[0-9]+-venv$|ant$|ant-optional$|azure-cli$|google-cloud-cli$|google-chrome-stable$|microsoft-edge-stable$|kubectl$|gh$|firefox$|build-essential$|gcc$|gcc-[0-9]+$|gcc-x86-64-linux-gnu$|g\+\+$|g\+\+-[0-9]+$|g\+\+-x86-64-linux-gnu$|clang-[0-9]+$|clang-format-[0-9]+$|clang-tidy-[0-9]+$|clang-tools-[0-9]+$|llvm-[0-9]+$|llvm-[0-9]+-dev$|llvm-[0-9]+-runtime$|llvm-[0-9]+-tools$|llvm-[0-9]+-linker-tools$|make$|maven$|gradle$|podman$|buildah$|skopeo$|mysql-client$|mysql-server$|postgresql-[0-9]+$|git-lfs$|git-ftp$|powershell$)' |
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
