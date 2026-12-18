#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

require_file() {
  [[ -f "$1" ]] || fail "missing required file: $1"
}

require_literal() {
  local file="$1"
  local text="$2"
  grep -Fq -- "$text" "$file" || fail "$file is missing required text: $text"
}

# Regression guard: workflows that publish artifacts require explicit security review.
validate_workflows() (
  shopt -s nullglob
  local workflow
  for workflow in "$1"/*.yml "$1"/*.yaml; do
    case "${workflow##*/}" in
      actions-desktop.yml|ci.yml|pr-validation.yml) ;;
      *) return 1 ;;
    esac
    if grep -Eiq 'actions/upload-artifact|backup-export|export secrets' "$workflow"; then
      return 1
    fi
  done
  [[ -f "$1/actions-desktop.yml" && -f "$1/ci.yml" ]]
)

# Positive and negative fixtures exercise the guard without accessing any secrets.
(
  fixture="$(mktemp -d)"
  trap 'rm -rf "$fixture"' EXIT
  printf 'name: Actions Server\n' > "$fixture/actions-desktop.yml"
  printf 'name: CI\n' > "$fixture/ci.yml"
  validate_workflows "$fixture" || fail 'approved workflow fixture rejected'
  touch "$fixture/backup-export.yml"
  if validate_workflows "$fixture"; then
    fail 'unexpected workflow fixture was accepted'
  fi
  rm "$fixture/backup-export.yml"
  printf 'uses: actions/upload-artifact@v4\n' >> "$fixture/actions-desktop.yml"
  if validate_workflows "$fixture"; then
    fail 'artifact publishing fixture was accepted'
  fi
)
validate_workflows .github/workflows || fail 'unexpected workflow or unreviewed artifact publication'

# Regression guard: ensure every workflow YAML file stays valid and no block scalar breaks on unindented heredocs.
python3 -B - <<'PY' || fail 'workflow YAML syntax or block-scalar validation failed'
import glob
import re
import sys

BLOCK_HEADER_RE = re.compile(r'^(\s*(?:-\s+)?)([^:#\s][^:#]*?)\s*:\s*[|>][0-9+-]*\s*(?:#.*)?$')
VALID_OUTER_RE = re.compile(r'^(?:#|---\s*$|...\s*$|-\s+|-$|[A-Za-z0-9_.-]+\s*:(?:\s|$)|[\'"][^\'"]+[\'"]\s*:(?:\s|$))')


def check_workflow_yaml_text(path: str, text: str) -> None:
    lines = text.splitlines()
    in_block = False
    key_col = -1
    block_indent = None

    for lineno, raw in enumerate(lines, 1):
        if re.match(r'^ *\t', raw):
            raise ValueError(f'{path}:{lineno}: tab indentation is invalid in YAML')
        stripped = raw.strip()
        if not stripped:
            continue
        indent = len(raw) - len(raw.lstrip(' '))

        if in_block:
            if indent > key_col:
                if block_indent is None:
                    block_indent = indent
                elif indent < block_indent:
                    raise ValueError(
                        f'{path}:{lineno}: under-indented line inside block scalar '
                        f'(got {indent}, expected >= {block_indent})'
                    )
                continue
            in_block = False
            key_col = -1
            block_indent = None
            if not VALID_OUTER_RE.match(stripped):
                raise ValueError(
                    f'{path}:{lineno}: unexpected unindented/non-YAML line after block scalar: {stripped!r}'
                )

        if stripped.startswith('#'):
            continue
        match = BLOCK_HEADER_RE.match(raw)
        if match:
            in_block = True
            key_col = len(match.group(1))
            block_indent = None


try:
    check_workflow_yaml_text(
        '<negative-fixture>',
        'jobs:\n  s:\n    steps:\n      - run: |\n          python3 - <<\'PY\'\nimport json\nPY\n',
    )
    raise SystemExit('Negative YAML block-scalar fixture unexpectedly passed')
except ValueError:
    pass

try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

workflow_paths = sorted(glob.glob('.github/workflows/*.yml') + glob.glob('.github/workflows/*.yaml'))
if not workflow_paths:
    raise SystemExit('No workflow YAML files found')

for wf_path in workflow_paths:
    with open(wf_path, encoding='utf-8') as fh:
        content = fh.read()
    check_workflow_yaml_text(wf_path, content)
    if yaml is not None:
        parsed = yaml.safe_load(content)
        if not isinstance(parsed, dict):
            raise SystemExit(f'{wf_path}: top-level YAML must be a mapping')
        if wf_path.endswith('actions-desktop.yml'):
            on_block = parsed.get('on') if 'on' in parsed else parsed.get(True)
            if not isinstance(on_block, dict) or 'workflow_dispatch' not in on_block:
                raise SystemExit(f'{wf_path}: missing parsed workflow_dispatch trigger')
PY

for file in \
  scripts/cleanup-runner.sh scripts/configure-github-git.sh scripts/start-actions-server.sh \
  scripts/machine-identity.sh scripts/connect-tailscale.sh scripts/stop-tailscale.sh scripts/request-session-stop.sh \
  scripts/state-common.sh scripts/save-git-state.sh scripts/restore-git-state.sh \
  scripts/state-session-loop.sh scripts/state-excludes.txt scripts/docker-engine-state.sh scripts/system-delta-state.sh \
  tests/test-git-state.sh tests/test-docker-engine-state.sh tests/test-docker-ephemeral-containers.sh tests/test-system-delta-state.sh tests/test-machine-identity.sh \
  tests/test_ported_persistence_units.py \
  .github/workflows/actions-desktop.yml .github/workflows/ci.yml \
  .gitignore; do
  require_file "$file"
done

for removed in Dockerfile docker-compose.yml compose.persistence.yml entrypoint.sh scripts/install-host.sh scripts/setup-actions-toolchain.sh; do
  if [[ -e "$removed" ]]; then
    fail "legacy unused artifact must stay removed: $removed"
  fi
done

if [[ -e scripts/start-actions-desktop.sh ]]; then
  fail 'graphical Actions Desktop launcher must be removed in SSH-only server mode'
fi
if [[ -e .devcontainer/devcontainer.json ]]; then
  fail 'Codespaces configuration must not exist in the final Actions Server implementation'
fi

require_literal .gitignore '.env'

WORKFLOW=.github/workflows/actions-desktop.yml
require_literal "$WORKFLOW" 'name: Actions Server'
require_literal "$WORKFLOW" 'contents: read'
require_literal "$WORKFLOW" "if: \${{ github.actor == 'Polcaro1989' || github.actor == 'github-actions[bot]' }}"
if grep -Fq -- 'contents: write' "$WORKFLOW"; then
  fail 'Actions Server GITHUB_TOKEN must not have contents write permission'
fi
require_literal "$WORKFLOW" 'workflow_dispatch:'
require_literal "$WORKFLOW" 'group: actions-server-v3-'
require_literal "$WORKFLOW" 'runs-on: ubuntu-latest'
require_literal "$WORKFLOW" 'timeout-minutes: 355'
require_literal "$WORKFLOW" 'SSH_PASSWORD: ${{ secrets.DESKTOP_PASSWORD }}'
require_literal "$WORKFLOW" 'TAILSCALE_AUTHKEY: ${{ secrets.TAILSCALE_AUTHKEY }}'
require_literal "$WORKFLOW" 'DEVBOX_STATE_REPO: ${{ github.repository }}-storage'
require_literal "$WORKFLOW" 'devbox_name:'
require_literal "$WORKFLOW" 'DEVBOX_STATE_TOKEN: ${{ secrets.DEVBOX_STATE_TOKEN }}'
require_literal "$WORKFLOW" 'DEVBOX_GIT_TOKEN: ${{ secrets.DEVBOX_GIT_TOKEN }}'
require_literal "$WORKFLOW" 'bash scripts/configure-github-git.sh'
require_literal "$WORKFLOW" 'run-name:'
require_literal "$WORKFLOW" 'correlation_id:'
require_literal "$WORKFLOW" 'DEVBOX_STATE_PASSWORD: ${{ secrets.DEVBOX_STATE_PASSWORD }}'
require_literal "$WORKFLOW" 'DEVBOX_STATE_BRANCH: ${{ inputs.state_branch }}'
if grep -Fq 'container_wordpress_2027' "$WORKFLOW"; then
  fail 'Actions Server workflow must not hardcode a WordPress fallback state_branch'
fi
if grep -Fiq 'macintosh' "$WORKFLOW"; then
  fail 'Actions Server workflow must not hardcode a local username'
fi
if grep -Fq 'Tailscale IPv4: $TAILSCALE_IP' "$WORKFLOW"; then
  fail 'Actions Server workflow must not print raw Tailscale IPv4 to public logs'
fi
require_literal scripts/connect-tailscale.sh '::add-mask::$TAILSCALE_IP'
require_literal "$WORKFLOW" 'DEVBOX_STATE_BACKEND: release'
require_literal "$WORKFLOW" "DEVBOX_STATE_COMMIT_RELEASE_POINTER: '1'"
require_literal "$WORKFLOW" "DEVBOX_CHECKPOINT_ENABLED: '1'"
require_literal "$WORKFLOW" "DEVBOX_CHECKPOINT_INTERVAL_SECONDS: '300'"
require_literal "$WORKFLOW" "DEVBOX_PREFINAL_CHECKPOINT_SECONDS: '60'"
require_literal "$WORKFLOW" "DEVBOX_CHECKPOINT_TIMEOUT_SECONDS: '1200'"
require_literal "$WORKFLOW" "DEVBOX_CHECKPOINT_SCRIPT: scripts/save-git-state.sh"
require_literal "$WORKFLOW" "DEVBOX_SESSION_SECONDS: \${{ inputs.session_seconds || '19800' }}"
require_literal "$WORKFLOW" 'DEVBOX_TEST_CYCLE:'
require_literal "$WORKFLOW" 'DEVBOX_INCREMENTAL_BACKEND:'
require_literal "$WORKFLOW" "DEVBOX_INCREMENTAL_RELEASE_ROTATION: '1'"
require_literal "$WORKFLOW" 'DEVBOX_DOCKER_HOT_SNAPSHOT:'
require_literal "$WORKFLOW" 'DEVBOX_STATE_RELEASE_TAG: devbox-state-'
require_literal "$WORKFLOW" 'persist-credentials: false'
require_literal "$WORKFLOW" "DEVBOX_NAME: \${{ inputs.devbox_name || 'devbox-01' }}"
require_literal "$WORKFLOW" 'DEVBOX_IDENTITY_ROOT: /home/runner/.devbox-identities/'
require_literal "$WORKFLOW" 'bash scripts/connect-tailscale.sh'
require_literal "$WORKFLOW" 'bash scripts/stop-tailscale.sh'
if grep -Fq 'uses: tailscale/github-action@' "$WORKFLOW"; then
  fail 'persistent devbox identity must not use the logout-on-post Tailscale GitHub Action'
fi
require_literal "$WORKFLOW" 'bash scripts/cleanup-runner.sh'
require_literal "$WORKFLOW" 'name: Install minimal host dependencies'
require_literal "$WORKFLOW" 'apt-get install -y --no-install-recommends git zstd gnupg curl python3'
for forbidden in 'dotnet-install.sh' 'dotnet --list-sdks' 'php --version' 'composer --version' 'pip3 --version' 'nvm install' 'node --version' 'npm --version'; do
  if grep -Fq "$forbidden" "$WORKFLOW"; then
    fail "Actions host bootstrap must not install project runtime/toolchain: $forbidden"
  fi
done
require_literal "$WORKFLOW" 'Prepare WSL-compatible workspace mount'
require_literal "$WORKFLOW" 'bash scripts/restore-git-state.sh'
require_literal "$WORKFLOW" 'name: Configure Git identity and GitHub authentication'
GIT_AUTH=scripts/configure-github-git.sh
for text in "git config --global user.name 'Polcaro1989'" "git config --global user.email 'fullstack695@gmail.com'" 'git config --global init.defaultBranch main' 'DEVBOX_GIT_TOKEN' 'devbox-github-token-' 'credential.https://github.com.helper' 'url."https://github.com/".insteadOf'; do
  require_literal "$GIT_AUTH" "$text"
done
require_literal "$WORKFLOW" 'bash scripts/start-actions-server.sh'
require_literal "$WORKFLOW" 'bash scripts/state-session-loop.sh'
require_literal "$WORKFLOW" 'sudo install -m 0755 scripts/request-session-stop.sh /usr/local/bin/devbox-stop'
require_literal "$WORKFLOW" 'printf '\''%s\n'\'' "$GITHUB_RUN_ID" > /tmp/devbox-current-run-id'
require_literal "$WORKFLOW" 'To stop gracefully, run: devbox-stop'
require_literal "$WORKFLOW" 'DEVBOX_FINAL_SAVE=1 bash scripts/save-git-state.sh'
require_literal "$WORKFLOW" 'DEVBOX_BASE_COMMIT_FILE: /tmp/devbox-base-commit'
require_literal "$WORKFLOW" 'DEVBOX_SAVE_RECEIPT_FILE=/tmp/devbox-final-save-receipt.json'
require_literal "$WORKFLOW" 'Audit final persistent state'
require_literal "$WORKFLOW" 'DEVBOX_AUDIT_MODE=verified bash scripts/restore-git-state.sh --audit'
require_literal "$WORKFLOW" '/tmp/devbox-session-ready'
require_literal "$WORKFLOW" 'touch /tmp/devbox-boot.marker'

cleanup_line=$(grep -nF 'bash scripts/cleanup-runner.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
restore_line=$(grep -nF 'bash scripts/restore-git-state.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
git_config_line=$(grep -nF 'name: Configure Git identity and GitHub authentication' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
tailscale_line=$(grep -nF 'bash scripts/connect-tailscale.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
server_line=$(grep -nF 'bash scripts/start-actions-server.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
loop_line=$(grep -nF 'bash scripts/state-session-loop.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
tailscale_stop_line=$(grep -nF 'bash scripts/stop-tailscale.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
save_line=$(grep -nF 'bash scripts/save-git-state.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
audit_line=$(grep -nF 'bash scripts/restore-git-state.sh --audit' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
restart_line=$(grep -nF 'bash scripts/restart-actions-server.sh' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
baseline_line=$(grep -nF 'touch /tmp/devbox-boot.marker' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
if [[ -z "$cleanup_line" || -z "$restore_line" ]] || ! (( cleanup_line < restore_line )); then
  fail 'runner cleanup must happen before persistent state restore'
fi
if [[ -z "$restore_line" || -z "$git_config_line" || -z "$tailscale_line" || -z "$server_line" || -z "$loop_line" ]] || ! (( restore_line < git_config_line && git_config_line < tailscale_line && tailscale_line < server_line && server_line < loop_line )); then
  fail 'restore, Git configuration, Tailscale, SSH, and checkpoint session loop are in the wrong order'
fi
if [[ -z "$baseline_line" ]] || ! (( server_line < baseline_line && baseline_line < loop_line )); then
  fail 'system delta baseline must be created after SSH setup and before the user session loop'
fi
if [[ -z "$tailscale_stop_line" || -z "$save_line" || -z "$audit_line" || -z "$restart_line" ]] || ! (( loop_line < tailscale_stop_line && tailscale_stop_line < save_line && save_line < audit_line && audit_line < restart_line )); then
  fail 'Tailscale identity must be quiesced before save, final audit must follow save, and automatic restart must happen only after final audit'
fi

if grep -Eq '^[[:space:]]*schedule:' "$WORKFLOW"; then
  fail 'Actions Server must not have a scheduled trigger'
fi
require_literal "$WORKFLOW" 'actions: write'
require_literal "$WORKFLOW" 'bash scripts/restart-actions-server.sh'
require_literal "$WORKFLOW" 'GITHUB_TOKEN: ${{ github.token }}'
require_literal "$WORKFLOW" 'if: ${{ success() }}'
if grep -Eq 'start-actions-desktop|noVNC|cloudflared|graphical desktop|DESKTOP_URL' "$WORKFLOW"; then
  fail 'Actions Server workflow must not start the old graphical desktop stack'
fi
if grep -Eiq 'R2_|cloudflarestorage|Backblaze|B2_' "$WORKFLOW"; then
  fail 'Actions Server persistence must use the private Git state repository, not R2/B2'
fi

CLEANUP=scripts/cleanup-runner.sh
for text in \
  'df -h /' \
  'swapoff /swapfile' \
  'rm -f /swapfile' \
  '/usr/local/lib/android' \
  '/opt/ghc' \
  '/usr/local/.ghcup' \
  '/opt/hostedtoolcache/CodeQL' \
  '/opt/hostedtoolcache/node' \
  '/opt/hostedtoolcache/Python' \
  '/opt/hostedtoolcache/PyPy' \
  '/opt/hostedtoolcache/Ruby' \
  '/opt/hostedtoolcache/go' \
  '/opt/hostedtoolcache/copilot-cli' \
  '/usr/local/bin/node' \
  '/usr/local/lib/node_modules' \
  '/usr/bin/composer' \
  '/home/runner/.dotnet' \
  '/home/runner/.rustup' \
  '/home/runner/.cargo' \
  '/home/runner/.nvm' \
  '/home/runner/.composer' \
  '/home/runner/.ghcup' \
  '/usr/local/n' \
  '/usr/local/share/powershell' \
  '/opt/microsoft/powershell' \
  '/opt/microsoft/msedge' \
  '/opt/google/chrome' \
  '/usr/local/share/chromium' \
  '/opt/az' \
  '/usr/local/aws-cli' \
  '/usr/local/aws-sam-cli' \
  '/opt/pipx' \
  '/opt/pipx_bin' \
  '/usr/local/share/vcpkg' \
  '/usr/local/share/cmake-4.5' \
  '/usr/local/bin/helm' \
  '/usr/local/bin/minikube' \
  '/usr/local/bin/kind' \
  '/usr/local/bin/kustomize' \
  '/usr/local/bin/packer' \
  '/usr/local/bin/bicep' \
  '/usr/local/bin/azcopy' \
  '/usr/local/bin/stack' \
  '/usr/local/bin/phpunit' \
  '/usr/share/apache-maven-*' \
  '/usr/share/gradle-*' \
  '/usr/bin/mvn' \
  '/usr/bin/gradle' \
  'apt-get purge -y' \
  'python3-pip' \
  'python3-venv' \
  'temurin-' \
  'docker system prune -af' \
  'apt-get clean'
do
  require_literal "$CLEANUP" "$text"
done
for runtime_marker in 'azure-cli$' 'google-cloud-cli$' 'google-chrome-stable$' 'microsoft-edge-stable$' 'kubectl$' 'gh$' 'firefox$' 'gcc$' 'g\+\+$' 'clang-[0-9]+$' 'llvm-[0-9]+$' 'make$' 'maven$' 'gradle$' 'podman$' 'buildah$' 'skopeo$' 'mysql-client$' 'mysql-server$' 'postgresql-[0-9]+$' 'git-lfs$' 'git-ftp$'; do
  require_literal "$CLEANUP" "$runtime_marker"
done
for protected in '/usr/bin/python3' '/usr/bin/docker' '/usr/bin/git' '/usr/local/bin/tailscale'; do
  if grep -Fq "rm -rf -- $protected" "$CLEANUP"; then
    fail "cleanup must preserve core host infrastructure: $protected"
  fi
done

SERVER_SCRIPT=scripts/start-actions-server.sh
for text in 'openssh-server' 'SSH_PASSWORD' 'tailscale ip -4' 'chpasswd' 'PasswordAuthentication yes' 'PermitRootLogin no' 'AllowUsers runner' 'ListenAddress $TAILSCALE_IP' 'sshd -D -e' 'ACTIONS_SERVER_SMOKE' 'systemctl stop ssh.service ssh.socket' 'pkill -x sshd'; do
  require_literal "$SERVER_SCRIPT" "$text"
done
for forbidden in Xvfb xfce4 noVNC novnc x11vnc websockify ttyd nginx cloudflared fluxbox; do
  if grep -Fiq "$forbidden" "$SERVER_SCRIPT"; then
    fail "SSH-only server script must not contain graphical/web desktop dependency: $forbidden"
  fi
done

STATE_COMMON=scripts/state-common.sh
for text in 'DEVBOX_STATE_TOKEN' 'DEVBOX_STATE_PASSWORD' 'GIT_ASKPASS' 'x-access-token' 'DEVBOX_STATE_REMOTE_URL' 'ls-remote --exit-code' 'state_publish_release_from_dir' 'state_fetch_release_to_dir' 'GIT_CONFIG_GLOBAL=/dev/null'; do
  require_literal "$STATE_COMMON" "$text"
done
if grep -Fq 'https://x-access-token:' "$STATE_COMMON"; then
  fail 'Git state token must not be embedded in a remote URL'
fi

auth_test_dir="$(mktemp -d)"
(
  export HOME="$auth_test_dir/home"
  mkdir -p "$HOME" "$auth_test_dir/askpass"
  git config --global url."git@github.com:".insteadOf 'https://github.com/'
  git config --global --get-regexp '^url\..*\.insteadof$' >/dev/null || fail 'test setup did not create HTTPS-to-SSH rewrite'
  export DEVBOX_STATE_TOKEN='test-only-token'
  export DEVBOX_STATE_PASSWORD='test-only-password'
  export DEVBOX_STATE_REPO='owner/repo'
  source "$STATE_COMMON"
  state_prepare_git_auth "$auth_test_dir/askpass"
  [[ "${GIT_CONFIG_GLOBAL:-}" == '/dev/null' ]] || fail 'state Git auth must ignore user global Git config'
  if git config --get-regexp '^url\..*\.insteadof$' >/dev/null 2>&1; then
    fail 'state Git auth still sees the user HTTPS-to-SSH rewrite'
  fi
)
rm -rf "$auth_test_dir"

SYSTEM_DELTA=scripts/system-delta-state.sh
for text in 'system-delta-v2.tar.zst' 'DEVBOX_SYSTEM_BASELINE_MARKER' '-cnewer' 'runner-cache' 'etc/hosts' 'etc/shadow'; do
  require_literal "$SYSTEM_DELTA" "$text"
done

STATE_SAVE=scripts/save-git-state.sh
for text in 'flock -w "${DEVBOX_LOCK_WAIT_SECONDS:-1200}"' 'bash "$SCRIPT_DIR/system-delta-state.sh" save' 'tar --zstd' 'gpg --batch' 'sha256sum' 'split -b' 'checkout -q --orphan' 'push -q origin' 'manifest.sha256' 'content.sha256' '2100000000' 'apt-packages.txt' 'write_save_receipt' 'Concurrent remote state update detected' 'DEVBOX_BASE_COMMIT_FILE' 'DEVBOX_DB_LOGICAL_BACKUP'; do
  require_literal "$STATE_SAVE" "$text"
done
verify_line=$(grep -nF -- '--decrypt "$encrypted"' "$STATE_SAVE" | head -n1 | cut -d: -f1 || true)
push_line=$(grep -nF 'push -q origin' "$STATE_SAVE" | head -n1 | cut -d: -f1 || true)
if grep -Fq -- '--force' "$STATE_SAVE"; then
  fail 'validated snapshots must never force-push over historical state commits'
fi
if [[ -z "$verify_line" || -z "$push_line" ]] || ! (( verify_line < push_line )); then
  fail 'new state must be decrypted/verified before the fast-forward push'
fi

STATE_RESTORE=scripts/restore-git-state.sh
require_literal "$STATE_RESTORE" 'bash "$SCRIPT_DIR/system-delta-state.sh" restore'
for text in 'manifest.sha256' 'content.sha256' 'verify_digest "$payload_dir/manifest.sha256" "$encrypted"' 'verify_digest "$payload_dir/content.sha256" "$archive"' 'sha256sum "$file"' 'gpg --batch' 'archive_options=(--zstd)' 'tar "${archive_options[@]}" -tf' 'tar "${archive_options[@]}" -xpf' 'tar "${archive_options[@]}" --compare' 'No persistent state branch or release found' '--xattrs-include=' 'DEVBOX_EXPECT_COMMIT' 'rotating-audit-verified' 'DEVBOX_BASE_COMMIT_FILE'; do
  require_literal "$STATE_RESTORE" "$text"
done

STATE_LOOP=scripts/state-session-loop.sh
for text in 'DEVBOX_SESSION_SECONDS:-19800' 'DEVBOX_SESSION_CONTROL_DIR:-/tmp' 'devbox-stop-requested-$RUN_ID' 'devbox-session-end-reason-$RUN_ID' 'request_run_id' 'trap on_signal INT TERM'; do
  require_literal "$STATE_LOOP" "$text"
done
STOP_REQUEST=scripts/request-session-stop.sh
for text in 'devbox-current-run-id' 'devbox-stop-requested-$run_id' 'mv -f "$tmp_file" "$stop_file"' 'Graceful stop requested for run $run_id'; do
  require_literal "$STOP_REQUEST" "$text"
done
# Scheduler must invoke a bounded periodic save but never attempt a
# second final save. Final persistence remains the workflow's responsibility.
require_literal "$STATE_LOOP" 'DEVBOX_CHECKPOINT_ENABLED'
require_literal "$STATE_LOOP" 'DEVBOX_CHECKPOINT_INTERVAL_SECONDS:-3600'
require_literal "$STATE_LOOP" 'DEVBOX_CHECKPOINT_TIMEOUT_SECONDS:-1200'
require_literal "$STATE_LOOP" 'DEVBOX_FINAL_SAVE=0 timeout'
require_literal "$STATE_LOOP" 'CHECKPOINT_SCRIPT'
if grep -Fq 'DEVBOX_FINAL_SAVE=1' "$STATE_LOOP"; then
  fail 'session loop must not publish the final snapshot twice'
fi
require_literal "$WORKFLOW" 'DEVBOX_SESSION_STARTED_AT='
ready_clock_line=$(grep -nF 'echo "DEVBOX_SESSION_STARTED_AT=$(date +%s)"' "$WORKFLOW" | head -n1 | cut -d: -f1 || true)
if [[ -z "$ready_clock_line" ]] || ! (( server_line < ready_clock_line && ready_clock_line < loop_line )); then
  fail 'session duration must start only after SSH server is available'
fi
require_literal "$WORKFLOW" 'Final persistent state save'
RESTART=scripts/restart-actions-server.sh
for text in 'deadline' 'actions/workflows/' 'dispatches' 'GITHUB_TOKEN' 'GITHUB_REPOSITORY' 'GITHUB_REF_NAME' '"devbox_name"' '"state_branch"'; do
  require_literal "$RESTART" "$text"
done

EXCLUDES=scripts/state-excludes.txt
for text in \
  './work' './_work' './_actions' './_temp' \
  './.nvm' './.dotnet' './.dotnet-actions' './.composer' './.cargo' './.rustup' \
  './.npm' './.cache/pip' './.local/share/pnpm' './.ghcup' './actions-runner' './tailscaled.log'
do
  require_literal "$EXCLUDES" "$text"
done
for forbidden in node_modules dist .venv; do
  if grep -Fxq "$forbidden" "$EXCLUDES" || grep -Fxq "./$forbidden" "$EXCLUDES"; then
    fail "project state must remain persistent: $forbidden"
  fi
done
require_literal "$STATE_SAVE" '--anchored --exclude-from="$EXCLUDES_FILE"'
require_literal "$STATE_SAVE" 'docker_capture_mode=save'
require_literal "$STATE_SAVE" 'docker-engine-state.sh" "$docker_capture_mode"'
require_literal "$STATE_SAVE" 'DEVBOX_DOCKER_HOT_SNAPSHOT'
require_literal "$STATE_SAVE" 'DEVBOX_INCREMENTAL_BACKEND'
require_literal "$STATE_SAVE" 'DEVBOX_FULL_DOCKER_STATE'
require_literal "$STATE_SAVE" 'active-services.txt'
require_literal "$SYSTEM_DELTA" 'for rel_root in usr/local opt etc root srv var/local var/spool/cron var/lib'
require_literal "$STATE_RESTORE" 'persisted_active_services'
require_literal "$STATE_RESTORE" 'persisted_active_services=()'
require_literal "$STATE_RESTORE" '${#persisted_active_services[@]}'
if grep -Fq '${#persisted_active_services[@]:-' "$STATE_RESTORE"; then
  fail 'array length expansion must not use default-value syntax'
fi
(
  set -u
  persisted_active_services=()
  (( ${#persisted_active_services[@]} == 0 )) || fail 'empty service array length regression'
  persisted_active_services=(mysql.service)
  (( ${#persisted_active_services[@]} == 1 )) || fail 'populated service array length regression'
)
require_literal "$WORKFLOW" '/tmp/devbox-service-baseline.txt'
require_literal "$STATE_RESTORE" 'docker-engine-state.sh" restore'
require_literal "$STATE_RESTORE" '.devbox-system-state/docker-engine/engine.tar.zst'
require_literal scripts/docker-engine-state.sh 'running-containers.txt'
require_literal scripts/docker-engine-state.sh 'forced-containers.txt'
require_literal scripts/docker-engine-state.sh 'DEVBOX_DOCKER_STOP_TIMEOUT:-120'
require_literal scripts/docker-engine-state.sh 'restart_previously_running'
require_literal scripts/docker-engine-state.sh 'is_docker_missing_object_error'
require_literal scripts/docker-engine-state.sh 'HostConfig.AutoRemove'
if grep -Eq '(^|/)\.git($|/)' "$EXCLUDES"; then
  fail '.git directories must not be excluded from persistent state'
fi

CI=.github/workflows/ci.yml
require_literal "$CI" 'server-smoke:'
require_literal "$CI" 'ACTIONS_SERVER_SMOKE: 1'
require_literal "$CI" 'SSH_PASSWORD: ci-smoke-only-not-a-real-secret'
require_literal "$CI" 'TAILSCALE_IP: 127.0.0.1'
require_literal "$CI" 'SSH_PORT: 2222'
require_literal "$CI" 'bash scripts/start-actions-server.sh'
require_literal "$CI" 'bash tests/test-git-state.sh'
require_literal "$CI" 'bash tests/test-machine-identity.sh'
require_literal "$CI" 'bash tests/test-docker-engine-state.sh'
require_literal "$CI" 'bash tests/test-docker-ephemeral-containers.sh'
if grep -Eq '^[[:space:]]*pull_request:' "$CI"; then
  fail 'public devbox CI must not execute automatically on pull requests'
fi
if grep -Fq 'desktop-smoke:' "$CI"; then
  fail 'CI must use the SSH server smoke test instead of the old desktop smoke test'
fi
if grep -Eq 'Polcaro1989/Repository-|brunch_2027' "$CI"; then
  fail 'CI must not contain legacy backup-audit repository/branch references'
fi
require_literal "$CI" 'python3 -B -m unittest discover -s tests -p "test_*.py" -v'

if grep -R --exclude='.env.example' --exclude='test-config.sh' -E 'DEVBOX_SSH_PASSWORD=[^$<{[:space:]][^[:space:]]{8,}' . >/dev/null 2>&1; then
  fail 'a concrete DEVBOX_SSH_PASSWORD appears to be committed'
fi
if grep -R --exclude='test-config.sh' -E 'tskey-auth-[A-Za-z0-9_-]+' . >/dev/null 2>&1; then
  fail 'a concrete Tailscale auth key appears to be committed'
fi
if grep -R --exclude='test-config.sh' -E '(github_pat_[A-Za-z0-9_]{20,}|ghp_[A-Za-z0-9]{20,})' . >/dev/null 2>&1; then
  fail 'a concrete GitHub token appears to be committed'
fi

# Regression & progression guard: persisted APT sources must never restore broken NO_PUBKEY entries.
require_literal "$STATE_COMMON" 'state_extract_apt_signed_by_paths()'
require_literal "$STATE_COMMON" 'state_apt_source_keyrings_present()'
require_literal "$STATE_SAVE" 'state_extract_apt_signed_by_paths'
require_literal "$STATE_SAVE" 'usr-share-keyrings'
require_literal "$STATE_RESTORE" 'state_apt_source_keyrings_present'
require_literal "$STATE_RESTORE" 'usr-share-keyrings'
require_literal "$STATE_RESTORE" 'Skipping persisted APT source $base because its signing key is missing.'

(
  tmp_apt="$(mktemp -d)"
  trap 'rm -rf "$tmp_apt"' EXIT
  # shellcheck source=../scripts/state-common.sh
  source "$ROOT_DIR/scripts/state-common.sh"

  mkdir -p "$tmp_apt/etc/apt/keyrings" "$tmp_apt/usr/share/keyrings"

  cat > "$tmp_apt/xpra.sources" <<'EOF'
Types: deb
URIs: https://xpra.org/
Suites: resolute
Components: main
Architectures: amd64
Signed-By: /usr/share/keyrings/xpra.asc
EOF

  extracted="$(state_extract_apt_signed_by_paths "$tmp_apt/xpra.sources")"
  [[ "$extracted" == "/usr/share/keyrings/xpra.asc" ]] || fail "unexpected .sources Signed-By extraction: $extracted"

  # Regression: missing signing key must fail validation instead of breaking apt-get update.
  if state_apt_source_keyrings_present "$tmp_apt/xpra.sources" "$tmp_apt"; then
    fail 'missing /usr/share/keyrings/xpra.asc must be rejected'
  fi

  # Empty key file must also be rejected.
  : > "$tmp_apt/usr/share/keyrings/xpra.asc"
  if state_apt_source_keyrings_present "$tmp_apt/xpra.sources" "$tmp_apt"; then
    fail 'empty signing key file must be rejected'
  fi

  # Progression: populated key restores cleanly.
  printf 'dummy-key\n' > "$tmp_apt/usr/share/keyrings/xpra.asc"
  state_apt_source_keyrings_present "$tmp_apt/xpra.sources" "$tmp_apt" || fail 'valid /usr/share/keyrings/xpra.asc must pass'

  # Multi-path .sources + legacy .list + inline PGP block handling.
  cat > "$tmp_apt/multi.sources" <<'EOF'
Types: deb
URIs: https://example.invalid/
Suites: resolute
Components: main
Signed-By: /etc/apt/keyrings/one.gpg, /etc/apt/keyrings/two.asc
EOF
  printf 'k1\n' > "$tmp_apt/etc/apt/keyrings/one.gpg"
  if state_apt_source_keyrings_present "$tmp_apt/multi.sources" "$tmp_apt"; then
    fail 'multi-path .sources with missing second key must be rejected'
  fi
  printf 'k2\n' > "$tmp_apt/etc/apt/keyrings/two.asc"
  state_apt_source_keyrings_present "$tmp_apt/multi.sources" "$tmp_apt" || fail 'multi-path .sources with both keys must pass'

  cat > "$tmp_apt/inline.sources" <<'EOF'
Types: deb
URIs: https://example.invalid/
Suites: resolute
Components: main
Signed-By:
 -----BEGIN PGP PUBLIC KEY BLOCK-----
 /9j/not-a-file-path
 -----END PGP PUBLIC KEY BLOCK-----
EOF
  inline_paths="$(state_extract_apt_signed_by_paths "$tmp_apt/inline.sources")"
  [[ -z "$inline_paths" ]] || fail "inline PGP Signed-By must not extract paths: $inline_paths"
  state_apt_source_keyrings_present "$tmp_apt/inline.sources" "$tmp_apt" || fail 'inline PGP Signed-By should pass without external file'

  cat > "$tmp_apt/demo.list" <<'EOF'
deb [arch=amd64 signed-by=/etc/apt/keyrings/demo.gpg] https://example.invalid/ stable main
EOF
  if state_apt_source_keyrings_present "$tmp_apt/demo.list" "$tmp_apt"; then
    fail 'legacy .list with missing signed-by key must be rejected'
  fi
  printf 'k3\n' > "$tmp_apt/etc/apt/keyrings/demo.gpg"
  state_apt_source_keyrings_present "$tmp_apt/demo.list" "$tmp_apt" || fail 'legacy .list with present signed-by key must pass'

  # Regression: system-delta restore placing xpra.sources without key must be sanitized.
  mkdir -p "$tmp_apt/etc/apt/sources.list.d"
  cp "$tmp_apt/xpra.sources" "$tmp_apt/etc/apt/sources.list.d/xpra.sources"
  cat > "$tmp_apt/etc/apt/sources.list.d/ubuntu.sources" <<'EOF'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: resolute
Components: main
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
  cat > "$tmp_apt/etc/apt/sources.list.d/good.sources" <<'EOF'
Types: deb
URIs: https://good.example.invalid/
Suites: resolute
Components: main
Signed-By: /etc/apt/keyrings/good.asc
EOF
  printf 'good-key\n' > "$tmp_apt/etc/apt/keyrings/good.asc"
  rm -f "$tmp_apt/usr/share/keyrings/xpra.asc"

  state_sanitize_apt_sources_dir "$tmp_apt/etc/apt/sources.list.d" "$tmp_apt"
  [[ ! -e "$tmp_apt/etc/apt/sources.list.d/xpra.sources" ]] || fail 'broken xpra.sources must be removed after system-delta restore'
  [[ -f "$tmp_apt/etc/apt/sources.list.d/ubuntu.sources" ]] || fail 'ubuntu.sources must stay intact'
  [[ -f "$tmp_apt/etc/apt/sources.list.d/good.sources" ]] || fail 'good.sources with present key must stay intact'
)

require_literal "$STATE_COMMON" 'state_sanitize_apt_sources_dir()'
require_literal "$STATE_RESTORE" 'state_sanitize_apt_sources_dir /etc/apt/sources.list.d'
require_literal "$SERVER_SCRIPT" 'state_sanitize_apt_sources_dir /etc/apt/sources.list.d'

delta_restore_line=$(grep -nF 'bash "$SCRIPT_DIR/system-delta-state.sh" restore' "$STATE_RESTORE" | head -n1 | cut -d: -f1 || true)
sanitize_restore_line=$(grep -nF 'state_sanitize_apt_sources_dir /etc/apt/sources.list.d' "$STATE_RESTORE" | head -n1 | cut -d: -f1 || true)
if [[ -z "$delta_restore_line" || -z "$sanitize_restore_line" ]] || ! (( delta_restore_line < sanitize_restore_line )); then
  fail 'restore-git-state.sh must sanitize APT sources AFTER system-delta-state.sh restore'
fi

sanitize_server_line=$(grep -nF 'state_sanitize_apt_sources_dir /etc/apt/sources.list.d' "$SERVER_SCRIPT" | head -n1 | cut -d: -f1 || true)
apt_update_server_line=$(grep -nF 'sudo apt-get update' "$SERVER_SCRIPT" | head -n1 | cut -d: -f1 || true)
if [[ -z "$sanitize_server_line" || -z "$apt_update_server_line" ]] || ! (( sanitize_server_line < apt_update_server_line )); then
  fail 'start-actions-server.sh must sanitize APT sources BEFORE sudo apt-get update'
fi

echo 'PASS: Actions Server SSH and Git/Release-backed persistence configuration contract satisfied'
