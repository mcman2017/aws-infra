#!/usr/bin/env bash
# wait-for-host: wait until the Auto Scaling group has settled on one host.
#
#   scripts/wait-for-host.sh GROUP [TIMEOUT_SECONDS]
#
# Settled means all of this at once: the group holds exactly one instance,
# that instance is InService and Healthy, EC2 says it is running, and no
# instance refresh is under way.
#
# An instance becomes InService only when its first-boot script has converged
# from Git, seen Caddy answer and taken the Elastic IP. So "settled" is also
# the answer to "is the new host serving", and the number this prints is the
# honest length of a rebuild: from now until the old host is gone.
#
# Used by the apply workflow after "terraform apply", and by hand in the
# rebuild drill (docs/runbooks/rebuild.md).
set -euo pipefail

group=${1:?usage: wait-for-host.sh GROUP [TIMEOUT_SECONDS]}
timeout=${2:-2400}

while true; do
  instances=$(aws autoscaling describe-auto-scaling-groups \
    --auto-scaling-group-names "$group" \
    --query 'AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState,HealthStatus]' \
    --output text)
  if [[ "$instances" == None ]]; then
    echo "wait-for-host: there is no Auto Scaling group named $group" >&2
    exit 1
  fi

  refreshes=$(aws autoscaling describe-instance-refreshes \
    --auto-scaling-group-name "$group" \
    --query 'InstanceRefreshes[].Status' \
    --output text)

  total=$(grep -c . <<<"$instances" || true)
  serving=$(grep -c "InService[[:space:]]Healthy" <<<"$instances" || true)
  active=$(grep -Eow 'Pending|InProgress|Baking|Cancelling|RollbackInProgress' <<<"$refreshes" | sort -u | paste -sd, - || true)

  if [[ "$total" -eq 1 && "$serving" -eq 1 && -z "$active" ]]; then
    # The group can need a minute to notice that an instance has been
    # terminated behind its back. EC2 knows at once, so ask EC2 as well.
    instance=$(cut -f1 <<<"$instances")
    state=$(aws ec2 describe-instances \
      --instance-ids "$instance" \
      --query 'Reservations[0].Instances[0].State.Name' \
      --output text 2>/dev/null || echo unknown)
    if [[ "$state" == running ]]; then
      echo "wait-for-host: settled after $SECONDS seconds: $instance is healthy and in service"
      exit 0
    fi
  fi

  if ((SECONDS >= timeout)); then
    echo "wait-for-host: not settled after $SECONDS seconds" >&2
    echo "$instances" >&2
    exit 1
  fi

  echo "wait-for-host: $SECONDS s: $serving of $total in service, refresh: ${active:-none}"
  sleep 20
done
