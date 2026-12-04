#!/usr/bin/env bash
# Tailscale + Bit: a cloud worker in the pool of BIT_WORKER_POOL_TOKEN. Nothing else.
set -euo pipefail

[[ -n "${BIT_WORKER_POOL_TOKEN:-}" ]] || { echo "BIT_WORKER_POOL_TOKEN must be set" >&2; exit 1; }
LINUX_MACHINE_NAME="${LINUX_MACHINE_NAME:-bit}"

if [[ -n "${TAILSCALE_AUTH_KEY:-}" ]]; then
  echo "### Install Tailscale ###"
  if [[ "$(uname)" == Darwin ]]; then
    # Same as macos-run.sh: brew's tailscale has no service, so run the daemon ourselves.
    brew install tailscale coreutils  # coreutils: macOS has no `timeout` (brew names it gtimeout)
    sudo tailscaled --state=/var/lib/tailscale/tailscaled.state > /tmp/tailscaled.log 2>&1 &
    sleep 3
  else
    curl -fsSL https://tailscale.com/install.sh | sh
  fi
  sudo "$(command -v timeout || command -v gtimeout)" 60 tailscale up --authkey="$TAILSCALE_AUTH_KEY" --ssh --hostname="$LINUX_MACHINE_NAME" --accept-dns=false \
    && echo "Tailscale: $LINUX_MACHINE_NAME ($(tailscale ip -4))" \
    || echo "Failed to start Tailscale"
else
  echo "TAILSCALE_AUTH_KEY unset — skipping Tailscale"
fi

if [[ -n "${GH_TOKEN:-}" ]]; then
  echo "### Install + auth gh ###"
  command -v gh >/dev/null || { [[ "$(uname)" == Darwin ]] && brew install gh || { sudo apt-get update -qq && sudo apt-get install -y -qq gh; }; }
  # env -u: gh refuses to store a login while GH_TOKEN is set; XDG_CONFIG_HOME points at the runner's dir.
  echo "$GH_TOKEN" | env -u GH_TOKEN -u XDG_CONFIG_HOME gh auth login --with-token
  env -u GH_TOKEN -u XDG_CONFIG_HOME gh auth status
else
  echo "GH_TOKEN unset — skipping gh auth"
fi

echo "### Install Bit ###"
# The installer asks api.github.com anonymously, and shared runner IPs hit the 60/h limit (403).
# Resolve the version with the authed gh instead; empty → installer falls back to its own lookup.
if [[ -z "${BIT_VERSION:-}" ]] && command -v gh >/dev/null; then
  BIT_VERSION="$(gh release view --repo ahmed3mar/bit --json tagName -q .tagName 2>/dev/null || true)"
  [[ -n "$BIT_VERSION" ]] && export BIT_VERSION="${BIT_VERSION#v}"
fi
curl -fsSL https://raw.githubusercontent.com/ahmed3mar/bit/main/install.sh | sh
# ponytail: the installer may drop the binary in a user bin dir not on PATH yet.
export PATH="$HOME/.local/bin:$HOME/bin:/usr/local/bin:$PATH"
[[ -n "${GITHUB_PATH:-}" ]] && echo "$HOME/.local/bin" >> "$GITHUB_PATH"

echo "### Install the browser (bit browser) ###"
# The agents' `bit browser` runs a headless Chrome: an installed one, else bit downloads Google's into
# ~/.bit/browsers with the system libraries it lacks (through the runner's passwordless sudo).
# Here, so a task's first page doesn't wait; through a server of its own, stopped after: the worker
# runs its own. Not fatal: a bit without the command (before 0.0.9) just has no browser.
if bit server start >/dev/null && bit browser install; then :; else echo "No browser for the agents"; fi
bit server stop >/dev/null 2>&1 || true

if [[ -n "${E2E_POOL_TOKEN:-}" ]]; then
  echo "### Start e2e worker ###"
  # @marbit/* lives on the private registry. The literal ${NPM_TOKEN} is expanded
  # by npm at read time, so the token never lands on disk.
  if [[ -n "${NPM_TOKEN:-}" ]]; then
    printf '%s\n' '@marbit:registry=https://registry.marbit.dev/' \
      '//registry.marbit.dev/:_authToken=${NPM_TOKEN}' >> "$HOME/.npmrc"
  fi
  # Its own process next to the Bit worker.
  # From 0.2.0 it updates itself when e2e asks (artisan worker:update, or the console); a new box takes @latest.
  # ponytail: no drain/handoff; it dies with the VM. Add one if e2e runs get cut mid-test.
  nohup env E2E_API_URL="${E2E_API_URL:?E2E_API_URL unset}" E2E_POOL_TOKEN="$E2E_POOL_TOKEN" \
    npx -y @marbit/e2e-worker@latest > "$HOME/e2e-worker.log" 2>&1 < /dev/null &
  E2E_PID=$!
  sleep 15
  cat "$HOME/e2e-worker.log" || true
  kill -0 "$E2E_PID" # fail the step if the e2e worker already exited
fi

# The agents commit on their task branches; the runner has no git identity.
git config --global user.name "${BIT_GIT_NAME:-bit}"
git config --global user.email "${BIT_GIT_EMAIL:-bit@users.noreply.github.com}"

echo "### Start Bit worker ###"
# Registers its own worker in the pool; the workflow's last steps drain it and hand its tasks off.
# The installer put the worker plugin in place; the pool's Update all updates bit and it together.
nohup bit worker --cloud "${BIT_CLOUD_URL:-https://brain.ahmed3mar.com}" \
  --pool-token "$BIT_WORKER_POOL_TOKEN" --name "$LINUX_MACHINE_NAME" \
  --max-tasks "${BIT_WORKER_MAX_TASKS:-3}" \
  > "$HOME/bit-worker.log" 2>&1 < /dev/null &
WORKER_PID=$!
sleep 10
cat "$HOME/bit-worker.log" || true
kill -0 "$WORKER_PID" # fail the step if the worker already exited
