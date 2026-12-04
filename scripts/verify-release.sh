#!/usr/bin/env bash
# Verify that an image version is a trusted release (spec section 3).
#
# Checks, all fail-closed:
#   1. Application Version release status == TRUSTED_RELEASE
#   2. releasable sha256 on the Application Version == manifest sha256 in the
#      release repo (and == the manifest sha256 of the dev image the evidence
#      is attached to)
#   3. SLSA provenance evidence exists on the dev image manifest
#
# On success writes `digest` and `image_ref` to $GITHUB_OUTPUT (if set) and a
# table to $GITHUB_STEP_SUMMARY (if set).
#
# Usage: verify-release.sh <version>
#
# Env (defaults in brackets):
#   REGISTRY_HOST  [tomjpd2.jfrog.io]          host used in image_ref
#   RELEASE_REPO   [builderimage-release-local]
#   DEV_REPO       [builderimage-dev-local]
#   IMAGE_NAME     [builder-image]
#   EXPECTED_STATUS [TRUSTED_RELEASE]
#   PREDICATE_TYPE [https://slsa.dev/provenance/v1]
#   REPO_TOKEN     optional access token used for the release-repo read in
#                  check 2 (Step 0 check G fallback); the OIDC identity is
#                  used when unset
#
# AppTrust REST (Step 0 check D, confirmed on tomjpd2 for a PRE_RELEASE version;
# the value for a released version is confirmed by the first release). Override
# without editing the script:
#   VERSION_API_PATH [/apptrust/api/v1/applications/${IMAGE_NAME}/versions/${version}/content?include=releasables&limit=50]
#   STATUS_JQ        [.release_status]
#   RELEASABLE_JQ    [sha256 of the first docker releasable]
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
jfapi="${here}/jfapi.sh"

version="${1:?usage: verify-release.sh <version>}"
registry_host="${REGISTRY_HOST:-tomjpd2.jfrog.io}"
release_repo="${RELEASE_REPO:-builderimage-release-local}"
dev_repo="${DEV_REPO:-builderimage-dev-local}"
image="${IMAGE_NAME:-builder-image}"
expected_status="${EXPECTED_STATUS:-TRUSTED_RELEASE}"
predicate_type="${PREDICATE_TYPE:-https://slsa.dev/provenance/v1}"

version_api_path="${VERSION_API_PATH:-/apptrust/api/v1/applications/${image}/versions/${version}/content?include=releasables&limit=50}"
status_jq="${STATUS_JQ:-.release_status}"
releasable_jq="${RELEASABLE_JQ:-[.releasables[]? | select(.package_type == \"docker\")][0].sha256 // empty}"

results=()
failed=0

record() { # name expected actual ok(0/1)
  local mark="PASS"; [ "$4" -eq 0 ] || { mark="FAIL"; failed=1; }
  results+=("| $1 | \`$2\` | \`$3\` | ${mark} |")
  echo "[${mark}] $1: expected=$2 actual=$3"
}

finish() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo "### Builder image verification: ${image} ${version}"
      echo "| Check | Expected | Actual | Result |"
      echo "| --- | --- | --- | --- |"
      printf '%s\n' "${results[@]}"
    } >> "${GITHUB_STEP_SUMMARY}"
  fi
  if [ "${failed}" -ne 0 ]; then
    echo "Verification FAILED for ${image} ${version}" >&2
    exit 1
  fi
}

# --- Check 1 and the lifecycle digest: Application Version ------------------
if ! version_json=$("${jfapi}" "${version_api_path}"); then
  record "Application Version readable" "reachable" "request failed" 1
  finish
fi
status=$(jq -r "${status_jq} // \"<missing>\"" <<<"${version_json}")
lifecycle_sha=$(jq -r "${releasable_jq}" <<<"${version_json}")
lifecycle_sha="${lifecycle_sha#sha256:}"

ok=1; [ "${status}" = "${expected_status}" ] && ok=0
record "Release status" "${expected_status}" "${status}" "${ok}"

# --- Check 2: digest match ---------------------------------------------------
storage_sha() { # <extra jf api args...> -- <repo/path>
  "${jfapi}" "$@" | jq -r '.checksums.sha256 // empty'
}

release_path="${release_repo}/${image}/${version}/manifest.json"
if [ -n "${REPO_TOKEN:-}" ]; then
  release_sha=$(storage_sha --url "${JF_URL}" --access-token "${REPO_TOKEN}" "/artifactory/api/storage/${release_path}" || true)
else
  release_sha=$(storage_sha "/artifactory/api/storage/${release_path}" || true)
fi
ok=1; [ -n "${lifecycle_sha}" ] && [ "${lifecycle_sha}" = "${release_sha}" ] && ok=0
record "Lifecycle digest == release repo digest" "${lifecycle_sha:-<none>}" "${release_sha:-<none>}" "${ok}"

dev_path="${dev_repo}/${image}/${version}/manifest.json"
dev_sha=$(storage_sha "/artifactory/api/storage/${dev_path}" || true)
ok=1; [ -n "${release_sha}" ] && [ "${release_sha}" = "${dev_sha}" ] && ok=0
record "Release digest == dev (evidence) digest" "${release_sha:-<none>}" "${dev_sha:-<none>}" "${ok}"

# --- Check 3: provenance evidence --------------------------------------------
ok=1
if ev=$(jf evd get --subject-repo-path "${dev_path}" --include-predicate --format json 2>/dev/null) \
   && grep -qF "${predicate_type}" <<<"${ev}"; then ok=0; fi
record "Provenance evidence on ${dev_path}" "${predicate_type}" "$([ "${ok}" -eq 0 ] && echo present || echo missing)" "${ok}"

finish

digest="sha256:${release_sha}"
image_ref="${registry_host}/${release_repo}/${image}@${digest}"
echo "Verified ${image_ref}"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  { echo "digest=${digest}"; echo "image_ref=${image_ref}"; } >> "${GITHUB_OUTPUT}"
fi
