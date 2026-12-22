#!/usr/bin/env bash
# site-sync: make /srv/site match the two channel parameters.
#
# A channel (preview, live) is a Parameter Store value that holds a commit
# hash. For each channel this script makes sure the release for that commit
# is on disk, then points the channel's symbolic link at it:
#
#   /srv/site/releases/<sha>/          one folder per release, never edited
#   /srv/site/preview -> releases/<sha>
#   /srv/site/live    -> releases/<sha>
#   /srv/site/meta/<channel>/deploy.json   what Caddy serves as /deploy.json
#
# deploy.json holds three things: the commit, when the channel parameter was
# last set (the deploy or the promotion) and when this instance was launched.
# A replacement host changes the third and leaves the first two alone.
#
# The link is replaced with a rename, so a request sees the old release or
# the new one, never half of each. Deploy and rollback are the same act:
# change the parameter, run this.
#
# Safe to run at any time and any number of times. A lock makes concurrent
# runs wait their turn. A channel that still says "none" is skipped. If a
# release cannot be fetched, the channel keeps serving what it had and the
# script exits non-zero so the caller sees it.
set -euo pipefail

export HOME=/root
# shellcheck source=/dev/null
source /etc/theclamlife/host.env
export AWS_REGION AWS_DEFAULT_REGION
: "${INSTANCE_LAUNCHED_AT:?missing from /etc/theclamlife/host.env}"

readonly SITE=/srv/site
readonly PARAMETERS=/theclamlife/site
readonly KEEP=5

exec 9>/run/lock/site-sync.lock
flock 9

log() {
  printf '%s\n' "$*"
}

parameter() {
  aws ssm get-parameter --name "$1" --query Parameter.Value --output text
}

# A channel pointer in one call: the commit it names and when it was last
# set, separated by a tab.
pointer() {
  aws ssm get-parameter --name "$1" --query 'Parameter.[Value,LastModifiedDate]' --output text
}

# Download and unpack one release into a scratch directory. Every step is
# checked by hand because "set -e" is off inside a function called from "if".
unpack() {
  local sha=$1 dir=$2

  aws s3 cp "s3://$BUCKET/releases/$sha.tar.gz" "$dir/release.tar.gz" --only-show-errors || return 1
  mkdir "$dir/tree" || return 1
  tar -xzf "$dir/release.tar.gz" -C "$dir/tree" --no-same-owner --no-same-permissions || return 1

  if [[ ! -f "$dir/tree/index.html" ]]; then
    log "release $sha has no index.html at its root; refusing it"
    return 1
  fi

  # Caddy follows symbolic links, and its container can read the TLS key.
  # A link inside a release could therefore publish that key. Releases hold
  # plain files and directories; anything else is refused.
  if [[ -n "$(find "$dir/tree" ! -type f ! -type d -print -quit)" ]]; then
    log "release $sha contains something that is not a plain file or directory; refusing it"
    return 1
  fi

  chmod -R u=rwX,go=rX "$dir/tree" || return 1
  touch "$dir/tree" || return 1
}

# Make sure releases/<sha> exists. It appears under its final name only when
# it is complete, so a half-downloaded release is never served.
fetch() {
  local sha=$1 incoming

  if [[ -d "$SITE/releases/$sha" ]]; then
    return 0
  fi

  incoming=$(mktemp -d "$SITE/releases/.incoming.XXXXXX") || return 1
  if unpack "$sha" "$incoming" && mv -T "$incoming/tree" "$SITE/releases/$sha"; then
    rm -rf "$incoming"
    log "fetched release $sha"
    return 0
  fi

  rm -rf "$incoming"
  return 1
}

# deploy.json is what the site's footer and the deploy workflows read.
# deployed_at is when the channel parameter was last set, not when this host
# switched to the release, so it stays the same across replacement hosts.
write_meta() {
  local channel=$1 sha=$2 deployed_at=$3 meta content

  meta="$SITE/meta/$channel/deploy.json"
  content=$(jq -n \
    --arg sha "$sha" \
    --arg deployed_at "$deployed_at" \
    --arg instance_launched_at "$INSTANCE_LAUNCHED_AT" \
    '{sha: $sha, deployed_at: $deployed_at, instance_launched_at: $instance_launched_at}')

  if [[ ! -f "$meta" || "$(cat "$meta")" != "$content" ]]; then
    printf '%s\n' "$content" >"$meta.next"
    mv -T "$meta.next" "$meta"
  fi
}

switch() {
  local channel=$1 sha=$2 deployed_at=$3

  if [[ "$(readlink "$SITE/$channel" 2>/dev/null || true)" == "releases/$sha" ]]; then
    log "$channel: already serving $sha"
  else
    ln -sfn "releases/$sha" "$SITE/.$channel.next"
    mv -T "$SITE/.$channel.next" "$SITE/$channel"
    log "$channel: now serving $sha"
  fi

  write_meta "$channel" "$sha" "$deployed_at"
}

# Keep the releases in use, plus the newest few for a quick rollback.
# Anything older can always be fetched again from S3.
prune() {
  local in_use kept=0 dir name

  in_use=" $(readlink "$SITE/preview" 2>/dev/null || true) $(readlink "$SITE/live" 2>/dev/null || true) "

  while IFS= read -r dir; do
    name=${dir##*/}
    if [[ "$in_use" == *" releases/$name "* ]]; then
      continue
    fi
    kept=$((kept + 1))
    if ((kept > KEEP)); then
      rm -rf "$dir"
      log "removed old release $name"
    fi
  done < <(find "$SITE/releases" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
}

BUCKET=$(parameter "$PARAMETERS/bucket")
readonly BUCKET

# Left behind only if an earlier run was killed halfway.
rm -rf "$SITE"/releases/.incoming.*

status=0
for channel in preview live; do
  if ! answer=$(pointer "$PARAMETERS/$channel"); then
    log "$channel: cannot read the channel parameter"
    status=1
    continue
  fi
  read -r sha set_at <<<"$answer"

  if [[ "$sha" == none ]]; then
    log "$channel: nothing released yet"
    continue
  fi

  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    log "$channel: the parameter does not hold a commit hash; ignoring it"
    status=1
    continue
  fi

  # The CLI prints the time as ISO 8601 with fractions of a second and an
  # offset. A CLI set to print what the service sent prints a count of
  # seconds instead, which date reads with an @ in front. Either way the
  # site gets whole seconds in UTC.
  if [[ "$set_at" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    set_at="@$set_at"
  fi
  if [[ -z "$set_at" ]] || ! deployed_at=$(date -u -d "$set_at" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null); then
    log "$channel: cannot tell when the parameter was last set; ignoring it"
    status=1
    continue
  fi

  if fetch "$sha"; then
    switch "$channel" "$sha" "$deployed_at"
  else
    log "$channel: could not fetch $sha; still serving what it had"
    status=1
  fi
done

prune
exit "$status"
