#!/usr/bin/env bash
# Tests rotate-secret.sh against a fake gcloud. Touches no cloud resource.  Run: bash scripts/gcp/test.sh
# shellcheck disable=SC2016,SC2034,SC2329 # checks are eval'd strings on purpose
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/gcp-test.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "secrets versions add "*) cat >/dev/null; echo "projects/1/secrets/s/versions/3" ;;
  "secrets versions list "*) cat "$FX/versions.json" ;;
  "secrets versions destroy "*) ;;
  "run services list "*) [ -f "$FX/fail_services" ] && exit 1; cat "$FX/services.json" ;;
  "run services describe "*) cat "$FX/service.json" ;;
  "run services update "*) ;;
  "run jobs list "*) cat "$FX/jobs.json" ;;
  "run revisions describe "*) cat "$FX/revision.json" ;;
  *) echo "unexpected gcloud $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$tmp/bin/gcloud"
export PATH="$tmp/bin:$PATH"

host=us-east4-docker.pkg.dev/p/r
reset() {
  export FX="$tmp/fx"
  rm -rf "$FX"; mkdir "$FX"
  cat >"$FX/versions.json" <<'J'
[{"name":"projects/1/secrets/s/versions/3","state":"ENABLED"},
 {"name":"projects/1/secrets/s/versions/2","state":"ENABLED"},
 {"name":"projects/1/secrets/s/versions/1","state":"DISABLED"}]
J
  cat >"$FX/services.json" <<J
[{"metadata":{"name":"api","labels":{"cloud.googleapis.com/location":"us-east4"}},
  "spec":{"template":{"spec":{"containers":[{"image":"$host/api:new",
    "env":[{"name":"K","valueFrom":{"secretKeyRef":{"name":"s","key":"latest"}}}]}]}}},
  "status":{"traffic":[{"revisionName":"api-1","percent":100}]}}]
J
  cat >"$FX/revision.json" <<J
{"spec":{"containers":[{"image":"$host/api:new"}]},"status":{"imageDigest":"$host/api@sha256:aaa"}}
J
  cat >"$FX/jobs.json" <<J
[{"metadata":{"name":"migrate"},"spec":{"template":{"spec":{"template":{"spec":{"containers":[{"image":"$host/api@sha256:old"}]}}}}}}]
J
  echo '{"status":{"latestReadyRevisionName":"api-2","traffic":[{"percent":100,"latestRevision":true,"revisionName":"api-2"}]}}' >"$FX/service.json"
}

failures=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi; }
destroyed() { grep -o '^secrets versions destroy [0-9]*' "$FX/calls" | awk '{print $4}' | sort | tr '\n' ' '; }
rotate() { printf 'v' | bash "$here/rotate-secret.sh" s --project p "$@" >"$FX/out" 2>&1; }

reset; rotate --verify true
check "verified: older versions are destroyed, the new one is not" '[ "$(destroyed)" = "1 2 " ]'

reset; rotate --verify false; rc=$?
check "failed verification destroys nothing and exits non-zero" '[ $rc -ne 0 ] && [ -z "$(destroyed)" ] && grep -q "verification failed" "$FX/out"'

reset; rotate; rc=$?
check "no --verify: refuses before adding a version" '[ $rc -ne 0 ] && [ ! -f "$FX/calls" ] && grep -q "verify is required" "$FX/out"'

reset
sed -i.bak 's|"image":"[^"]*@sha256:old"|&,"env":[{"valueFrom":{"secretKeyRef":{"name":"s","key":"1"}}}]|' "$FX/jobs.json"
rotate --verify true
check "a version a job pins is kept" '[ "$(destroyed)" = "2 " ]'

reset
cat >"$FX/revision.json" <<'J'
{"metadata":{"annotations":{"run.googleapis.com/secrets":"alias:projects/9/secrets/s"}},
 "spec":{"volumes":[{"secret":{"secretName":"alias","items":[{"key":"2","path":"k"}]}}]}}
J
rotate --verify true
check "a version a serving revision mounts by alias is kept" '[ "$(destroyed)" = "1 " ]'

reset; touch "$FX/fail_services"; rotate --verify true; rc=$?
check "a failed lookup destroys nothing" '[ $rc -ne 0 ] && [ -z "$(destroyed)" ] && grep -q "cannot list Cloud Run services" "$FX/out"'

reset; rotate --roll api:us-east4 --verify true
check "--roll starts a new revision, then destroys" 'grep -q "^run services update api " "$FX/calls" && [ "$(destroyed)" = "1 2 " ]'

reset; echo '{"status":{"latestReadyRevisionName":"api-2","traffic":[{"percent":100,"revisionName":"api-1"}]}}' >"$FX/service.json"
rotate --roll api:us-east4 --verify true; rc=$?
check "--roll with pinned traffic destroys nothing" '[ $rc -ne 0 ] && [ -z "$(destroyed)" ] && grep -q "all traffic" "$FX/out"'

reset; rotate --prune-only --dry-run
check "--dry-run lists and destroys nothing" '[ -z "$(destroyed)" ] && grep -q "would destroy version 2" "$FX/out"'

echo
[ "$failures" -eq 0 ] && echo "all passed" || echo "$failures failed"
exit "$((failures > 0))"
