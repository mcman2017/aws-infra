#!/usr/bin/env bash
# converge: apply the infrastructure repository to this host.
#
# This is ansible-pull with two additions.
#
# A lock, so that the timer and an on-demand run never overlap. A second
# caller waits for the first and then runs anyway, because it may have been
# started for a newer commit.
#
# A memory of the last result. With "--if-changed" (the timer) the run is
# skipped when Git has nothing new, but only if the previous run succeeded.
# ansible-pull on its own would look at Git, see no change and never retry
# a run that failed halfway.
#
# Without arguments (the Systems Manager document theclamlife-converge) it
# always runs, which is also how a newly stored TLS certificate gets
# installed: that is a change in Parameter Store, not in Git.
set -euo pipefail

export HOME=/root
export ANSIBLE_NOCOLOR=1
# shellcheck source=/dev/null
source /etc/theclamlife/host.env
export AWS_REGION AWS_DEFAULT_REGION
: "${REPO_URL:?missing from /etc/theclamlife/host.env}"
: "${REPO_BRANCH:?missing from /etc/theclamlife/host.env}"

readonly STAMP=/var/lib/theclamlife/converged

exec 9>/run/lock/converge.lock
flock --timeout 1200 9

options=(
  --url "$REPO_URL"
  --checkout "$REPO_BRANCH"
  --directory /var/lib/ansible-pull
  # The comma makes this a list of one host, not the name of a file. Quoted,
  # because a bare comma inside an array reads as a separator typed by mistake.
  --inventory "localhost,"
  --clean
)
if [[ "${1:-}" == "--if-changed" && -e "$STAMP" ]]; then
  options+=(--only-if-changed)
fi

if ansible-pull "${options[@]}" ansible/local.yml; then
  touch "$STAMP"
else
  rm -f "$STAMP"
  exit 1
fi
