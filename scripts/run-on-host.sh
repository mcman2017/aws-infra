#!/usr/bin/env bash
# run-on-host: run one Systems Manager document on the web host and wait.
#
#   scripts/run-on-host.sh DOCUMENT [TIMEOUT_SECONDS]
#
# This is the only way anything is told to do something on the host. There
# is no SSH. The documents take no parameters, so the caller chooses which
# of two scripts runs, never what the script does:
#
#   theclamlife-converge    apply the main branch of this repository now
#   theclamlife-site-sync   make every site match its channel parameters
#
# The host is found by its tags, and only instances whose agent is online
# are asked. During a replacement that can be two instances; both are asked
# and both must succeed.
set -euo pipefail

document=${1:?usage: run-on-host.sh DOCUMENT [TIMEOUT_SECONDS]}
timeout=${2:-1800}

# The API does not allow a tag filter together with any other kind of
# filter, so the tags select the instances and the query keeps the online ones.
online=$(aws ssm describe-instance-information \
  --filters Key=tag:Project,Values=theclamlife Key=tag:Role,Values=web \
  --query "InstanceInformationList[?PingStatus=='Online'].InstanceId" \
  --output text)
read -r -a instances <<<"$online"

if [[ "${#instances[@]}" -eq 0 || "${instances[0]}" == None ]]; then
  echo "run-on-host: no web host is online in Systems Manager" >&2
  exit 1
fi

command_id=$(aws ssm send-command \
  --document-name "$document" \
  --instance-ids "${instances[@]}" \
  --comment "run-on-host: $document" \
  --query Command.CommandId \
  --output text)
echo "run-on-host: sent $document to ${#instances[@]} instance(s), command $command_id"

result=0
for instance in "${instances[@]}"; do
  while true; do
    # Right after send-command the invocation may not exist yet. That error
    # is treated the same as "still pending".
    status=$(aws ssm get-command-invocation \
      --command-id "$command_id" \
      --instance-id "$instance" \
      --query Status \
      --output text 2>/dev/null || echo Pending)
    case "$status" in
      Pending | InProgress | Delayed) ;;
      *) break ;;
    esac
    if ((SECONDS >= timeout)); then
      status="still $status after $timeout seconds"
      break
    fi
    sleep 5
  done

  echo "----- $instance: $status"
  aws ssm get-command-invocation \
    --command-id "$command_id" \
    --instance-id "$instance" \
    --output json | jq -r '.StandardOutputContent, .StandardErrorContent' || true

  if [[ "$status" != Success ]]; then
    echo "run-on-host: $document did not succeed on $instance" >&2
    result=1
  fi
done

exit "$result"
