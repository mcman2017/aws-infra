#!/usr/bin/env bash
# site-sync: make /srv/sites match the channel parameters of every site.
#
# The sites are listed in /etc/theclamlife/sites.json, which Ansible writes
# from sites.yml. A channel (preview, live) is a Parameter Store value that
# holds a commit hash. For each channel of each site this script makes sure
# the release for that commit is on disk, then points the channel's symbolic
# link at it:
#
#   /srv/sites/<site>/releases/<sha>/      one folder per release, never edited
#   /srv/sites/<site>/preview -> releases/<sha>
#   /srv/sites/<site>/live    -> releases/<sha>
#   /srv/sites/<site>/meta/<channel>/deploy.json   what Caddy serves as /deploy.json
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
# release cannot be fetched, the channel keeps serving what it had, the other
# channels and sites are still brought up to date, and the script exits
# non-zero so the caller sees it.
#
# Any other step that fails (a link that cannot be made, a deploy.json that
# cannot be written) ends that site's turn at once. The other sites still get
# theirs, and the script exits non-zero.
#
# Each line that says "<site> <channel>: now serving <sha>" or "already
# serving <sha>" is printed only after both the link and deploy.json are in
# place. Ansible and the sites' deploy workflows read those lines.
set -euo pipefail

export HOME=/root
# shellcheck source=/dev/null
source /etc/theclamlife/host.env
export AWS_REGION AWS_DEFAULT_REGION
: "${INSTANCE_LAUNCHED_AT:?missing from /etc/theclamlife/host.env}"

readonly ROOT=/srv/sites
readonly SITES_FILE=/etc/theclamlife/sites.json
readonly PARAMETERS=/theclamlife/sites
readonly BUCKET_PARAMETER=/theclamlife/host/bucket
readonly KEEP=5

exec 9>/run/lock/site-sync.lock
flock 9

# The site being worked on and its folder. The loop at the end sets both
# before it calls anything below.
site=""
dir=""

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
# checked by hand: fetch calls this from "if", and bash ignores "set -e"
# inside a function called as a condition.
unpack() {
  local sha=$1 scratch=$2

  aws s3 cp "s3://$BUCKET/releases/$site/$sha.tar.gz" "$scratch/release.tar.gz" --only-show-errors || return 1
  mkdir "$scratch/tree" || return 1
  tar -xzf "$scratch/release.tar.gz" -C "$scratch/tree" --no-same-owner --no-same-permissions || return 1

  if [[ ! -f "$scratch/tree/index.html" ]]; then
    log "$site: release $sha has no index.html at its root; refusing it"
    return 1
  fi

  # Caddy follows symbolic links, and its container can read the TLS keys.
  # A link inside a release could therefore publish a key, or another site's
  # files. Releases hold plain files and directories; anything else is refused.
  if [[ -n "$(find "$scratch/tree" ! -type f ! -type d -print -quit)" ]]; then
    log "$site: release $sha contains something that is not a plain file or directory; refusing it"
    return 1
  fi

  chmod -R u=rwX,go=rX "$scratch/tree" || return 1
  touch "$scratch/tree" || return 1
}

# Make sure releases/<sha> exists. It appears under its final name only when
# it is complete, so a half-downloaded release is never served.
fetch() {
  local sha=$1 incoming

  if [[ -d "$dir/releases/$sha" ]]; then
    return 0
  fi

  incoming=$(mktemp -d "$dir/releases/.incoming.XXXXXX") || return 1
  if unpack "$sha" "$incoming" && mv -T "$incoming/tree" "$dir/releases/$sha"; then
    rm -rf "$incoming"
    log "$site: fetched release $sha"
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

  meta="$dir/meta/$channel/deploy.json"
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

# Point a channel at a release that is already on disk. The link first, then
# deploy.json: if the second step fails, deploy.json goes on naming the
# earlier commit, and a deploy that asks the site what it serves fails. The
# other order could report a commit that is not being served.
switch() {
  local channel=$1 sha=$2 deployed_at=$3 verb=already

  if [[ "$(readlink "$dir/$channel" 2>/dev/null || true)" != "releases/$sha" ]]; then
    ln -sfn "releases/$sha" "$dir/.$channel.next"
    mv -T "$dir/.$channel.next" "$dir/$channel"
    verb=now
  fi

  write_meta "$channel" "$sha" "$deployed_at"
  log "$site $channel: $verb serving $sha"
}

# Keep the releases in use, plus the newest few for a quick rollback.
# Anything older can always be fetched again from S3.
prune() {
  local in_use kept=0 release name

  in_use=" $(readlink "$dir/preview" 2>/dev/null || true) $(readlink "$dir/live" 2>/dev/null || true) "

  while IFS= read -r release; do
    name=${release##*/}
    if [[ "$in_use" == *" releases/$name "* ]]; then
      continue
    fi
    kept=$((kept + 1))
    if ((kept > KEEP)); then
      rm -rf "$release"
      log "$site: removed old release $name"
    fi
  done < <(find "$dir/releases" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
}

# Bring both channels of the current site up to date. Returns non-zero if
# either could not be. The steps here and in switch, write_meta and prune
# are not checked one by one: they rely on "set -e", so this function must
# never be called as a condition (see the loop at the end).
sync_site() {
  local channel answer sha set_at deployed_at failed=0

  install -d -m 0755 "$dir" "$dir/releases" "$dir/meta" "$dir/meta/preview" "$dir/meta/live"

  # Left behind only if an earlier run was killed halfway.
  rm -rf "$dir"/releases/.incoming.*

  for channel in preview live; do
    if ! answer=$(pointer "$PARAMETERS/$site/$channel"); then
      log "$site $channel: cannot read the channel parameter"
      failed=1
      continue
    fi
    read -r sha set_at <<<"$answer"

    if [[ "$sha" == none ]]; then
      log "$site $channel: nothing released yet"
      continue
    fi

    if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
      log "$site $channel: the parameter does not hold a commit hash; ignoring it"
      failed=1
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
      log "$site $channel: cannot tell when the parameter was last set; ignoring it"
      failed=1
      continue
    fi

    if fetch "$sha"; then
      switch "$channel" "$sha" "$deployed_at"
    else
      log "$site $channel: could not fetch $sha; still serving what it had"
      failed=1
    fi
  done

  prune
  return "$failed"
}

BUCKET=$(parameter "$BUCKET_PARAMETER")
readonly BUCKET

if ! names=$(jq -er 'keys[]' "$SITES_FILE"); then
  log "cannot read the list of sites from $SITES_FILE"
  exit 1
fi

status=0
while IFS= read -r site; do
  # The key is part of every path above. One that is not plain lower-case
  # letters and digits is refused, not cleaned up.
  if [[ ! "$site" =~ ^[a-z][a-z0-9]*$ ]]; then
    log "$site: not a usable site key; skipping it"
    status=1
    continue
  fi

  dir="$ROOT/$site"

  # Not "if ! sync_site": bash ignores "set -e" inside a function called as
  # a condition, and then a failed step would go unnoticed and the steps
  # after it would run anyway. In a subshell that is a plain command,
  # "set -e" holds, so the first failed step ends this site's turn. "set +e"
  # around it keeps that from ending the whole script, so the next site
  # still gets its turn.
  set +e
  (
    set -e
    sync_site
  )
  result=$?
  set -e
  if ((result != 0)); then
    log "$site: not brought fully up to date; the reason is above"
    status=1
  fi
done <<<"$names"

exit "$status"
