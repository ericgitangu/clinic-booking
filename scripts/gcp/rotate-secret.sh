#!/usr/bin/env bash
# Adds a Secret Manager version and destroys the superseded ones, but only after
# the new version is verified. Destroying cannot be undone, so every doubt keeps
# the old versions.
#
#   printf '%s' "$VALUE" | scripts/gcp/rotate-secret.sh SECRET --project P \
#       [--account A] [--roll SERVICE:REGION]... --verify 'COMMAND'
#
#   --prune-only   add nothing; the new version was added elsewhere (Terraform)
#   --roll         start a new revision so instances read the new value first
#   --verify       must exit 0 for anything to be destroyed; NEW_VERSION is set
#   --dry-run      with --prune-only: list what would be destroyed
#
# Never destroyed: the new version, anything newer, and any version number a
# Cloud Run service (template, serving or tagged revision) or job pins.
set -euo pipefail

die() { echo "rotate-secret: $*" >&2; exit 1; }

secret="" project="" account="" verify="" prune_only=0 dry_run=0 rolls=""
while [ $# -gt 0 ]; do
  case "$1" in
    --project) project="${2:?}"; shift 2 ;;
    --account) account="${2:?}"; shift 2 ;;
    --verify) verify="${2:?}"; shift 2 ;;
    --roll) rolls="$rolls ${2:?}"; shift 2 ;;
    --prune-only) prune_only=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    -*) die "unknown option $1" ;;
    *) [ -z "$secret" ] || die "one secret per run"; secret="$1"; shift ;;
  esac
done
[ -n "$secret" ] && [ -n "$project" ] || die "usage: rotate-secret.sh SECRET --project P --verify 'CMD'"
[ -n "$verify" ] || [ "$dry_run" = 1 ] || die "--verify is required: old versions are only destroyed after it passes"
[ "$dry_run" = 0 ] || [ "$prune_only" = 1 ] || die "--dry-run needs --prune-only"

g() {
  gcloud "$@" --project="$project" --billing-project="$project" ${account:+--account="$account"}
}

if [ "$prune_only" = 0 ]; then
  [ ! -t 0 ] || die "pipe the new value on stdin"
  # The value goes straight from stdin to gcloud; this script never holds it.
  added="$(g secrets versions add "$secret" --data-file=- --format='value(name)')" || die "could not add a version"
  new="${added##*/}"
else
  new="$(g secrets versions list "$secret" --format=json |
    jq -r '[.[] | select((.state | ascii_downcase) == "enabled") | .name | split("/") | last | tonumber] | max // empty')" ||
    die "could not list versions"
fi
case "$new" in '' | *[!0-9]*) die "could not tell which version is new; nothing destroyed" ;; esac
echo "rotate-secret: $secret newest version is $new"

keep_old() { die "$* - old versions of $secret are kept"; }

if [ "$dry_run" = 0 ]; then
  for target in $rolls; do
    svc="${target%%:*}" region="${target#*:}"
    [ "$svc" != "$region" ] || keep_old "--roll wants SERVICE:REGION, got $target"
    g run services update "$svc" --region="$region" --update-labels="secret-rotated=$(date +%s)" --quiet ||
      keep_old "new revision of $svc did not become ready"
    # With pinned traffic the old revision still serves, so a check of the
    # service URL would say nothing about the new value.
    g run services describe "$svc" --region="$region" --format=json |
      jq -e '.status as $s | $s.traffic | any(.percent == 100 and (.latestRevision == true or .revisionName == $s.latestReadyRevisionName))' >/dev/null ||
      keep_old "$svc does not send all traffic to the new revision"
  done
  NEW_VERSION="$new" bash -c "$verify" || keep_old "verification failed"
fi

# Numeric versions of this secret referenced anywhere in one resource document.
pins_in() {
  jq -r --arg s "$secret" '
    ([.. | objects | ."run.googleapis.com/secrets"? // empty | split(",")[] | split(":")
      | {key: .[0], value: (.[1] | split("/") | last)}] | from_entries) as $alias
    | (.. | objects | .secretKeyRef? // empty | select(($alias[.name] // .name) == $s) | .key),
      (.. | objects | .secret? | objects | select(($alias[.secretName] // .secretName) == $s) | (.items // [])[] | .key)
    | select(test("^[0-9]+$"))'
}

# Any failed lookup stops here: an unseen pin must not be destroyed.
services="$(g run services list --platform=managed --format=json)" || keep_old "cannot list Cloud Run services"
jobs="$(g run jobs list --format=json)" || keep_old "cannot list Cloud Run jobs"
pins="$(printf '%s' "$services" | pins_in)" || keep_old "cannot read service secret references"
pins="$pins
$(printf '%s' "$jobs" | pins_in)" || keep_old "cannot read job secret references"

revisions="$(printf '%s' "$services" | jq -r '.[]
  | (.metadata.labels["cloud.googleapis.com/location"]) as $region
  | [.status.traffic[]?.revisionName // empty] | unique[] | "\(.) \($region)"')" ||
  keep_old "cannot read service revisions"
while read -r rev region; do
  [ -n "$rev" ] || continue
  doc="$(g run revisions describe "$rev" --region="$region" --format=json </dev/null)" ||
    keep_old "cannot describe revision $rev"
  pins="$pins
$(printf '%s' "$doc" | pins_in)" || keep_old "cannot read revision $rev"
done <<EOF
$revisions
EOF

old="$(g secrets versions list "$secret" --format=json |
  jq -r --argjson new "$new" '.[] | select((.state | ascii_downcase) != "destroyed")
    | .name | split("/") | last | tonumber | select(. < $new)')" || keep_old "cannot list versions"

for v in $old; do
  if grep -qx "$v" <<<"$pins"; then
    echo "rotate-secret: keeping version $v, Cloud Run pins it"
  elif [ "$dry_run" = 1 ]; then
    echo "rotate-secret: would destroy version $v"
  else
    g secrets versions destroy "$v" --secret="$secret" --quiet >/dev/null || die "could not destroy version $v"
    echo "rotate-secret: destroyed version $v"
  fi
done
