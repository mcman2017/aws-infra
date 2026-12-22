#!/usr/bin/env bash
# plan-summary: run "terraform plan" and put the result where a reviewer
# reads it, the job summary.
#
#   scripts/plan-summary.sh        (after "terraform init", from the repo root)
#
# The log gets the plan as Terraform prints it; GitHub masks the account ID
# and the secrets there. The job summary is a separate file that I do not
# trust to be masked the same way, so every run of twelve digits is blanked
# before the plan is copied into it. A twelve-digit number in a Terraform
# plan is an account ID or close enough.
set -euo pipefail

log=$(mktemp)

# Exit codes with -detailed-exitcode: 0 nothing to change, 2 changes, 1 error.
set +e
terraform -chdir=terraform plan -input=false -no-color -lock-timeout=120s -detailed-exitcode 2>&1 | tee "$log"
code=${PIPESTATUS[0]}
set -e

case "$code" in
  0) title="Terraform plan: no changes" ;;
  2) title="Terraform plan: changes to review" ;;
  *) title="Terraform plan failed" ;;
esac

# Mask first, then cut to a size the summary accepts. Cutting first could
# leave the front half of an account ID at the very end.
masked=$(mktemp)
sed -E 's/[0-9]{12}/************/g' "$log" >"$masked"

{
  echo "### $title"
  echo
  echo '```text'
  head -c 60000 "$masked"
  echo
  echo '```'
  if (($(wc -c <"$masked") > 60000)); then
    echo
    echo "The plan is longer than fits here. The job log has all of it."
  fi
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"

if [[ "$code" -ne 0 && "$code" -ne 2 ]]; then
  exit 1
fi
