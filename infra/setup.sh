#!/usr/bin/env bash
# Provision the JFrog side of the POC (docs/spec/design.md, "Platform objects").
# Safe to re-run: every step checks for the object first.
#
# Needs platform admin on the target server. Uses `jf api` for REST calls and
# `jf apptrust` for the application (both checked against --help, jf 2.135.0).
#
# Usage: infra/setup.sh [--dry-run]
# Env:   SID          jf server id            [tomjpd2]
#        PROJECT      project key             [builderimage]
#        APP_KEY      AppTrust application    [builder-image]
#        PULLER_USER  read-only service user  [svc-builderimage-release-puller]
#        TOKEN_FILE   where a newly minted puller token is written
#                     [.local/release-puller.token]
#
# Not covered here (see infra/check-oidc.sh and the spec):
#   - GitHub OIDC: the POC reuses the existing github-oidc-integration
#   - Xray watch and policy
#   - Removing the release repo from the default "Anything" permission target
set -euo pipefail

SID="${SID:-tomjpd2}"
PROJECT="${PROJECT:-builderimage}"
APP_KEY="${APP_KEY:-builder-image}"
PULLER_USER="${PULLER_USER:-svc-builderimage-release-puller}"
TOKEN_FILE="${TOKEN_FILE:-.local/release-puller.token}"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

DEV_REPO="${PROJECT}-dev-local"
RELEASE_REPO="${PROJECT}-release-local"
REMOTE_REPO="${PROJECT}-dockerhub-remote"
RULE_NAME="${PROJECT}-require-slsa-provenance"
POLICY_NAME="${PROJECT}-prod-release-gate"
PREDICATE_TYPE="https://slsa.dev/provenance/v1"

api() { jf api --server-id "${SID}" "$@"; }
log() { printf '==> %s\n' "$*"; }
run() { # mutating call; honours --dry-run
  if [ "${DRY_RUN}" -eq 1 ]; then echo "[dry-run] $*"; else "$@"; fi
}
exists() { api "$1" >/dev/null 2>&1; } # GET succeeds (2xx)

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

# --- 0. Preconditions ---------------------------------------------------------
log "Checking AppTrust is enabled on ${SID}"
jf apptrust ping --server-id "${SID}"

# --- 1. Project ----------------------------------------------------------------
if exists "/access/api/v1/projects/${PROJECT}"; then
  log "Project ${PROJECT} exists"
else
  log "Creating project ${PROJECT}"
  run api -X POST /access/api/v1/projects -H "Content-Type: application/json" -d "$(jq -n --arg k "${PROJECT}" '{
    project_key: $k,
    display_name: "Builder Image POC",
    description: "Runner image evidence POC",
    admin_privileges: {manage_members: true, manage_resources: true,
      manage_security_assets: true, index_resources: true, allow_ignore_rules: true}
  }')"
fi

# --- 2. Repositories -----------------------------------------------------------
# Global lifecycle stages DEV and PROD are attached through the repo
# `environments` list (see the jfrog-lifecycle-stages skill).
create_repo() { # key json
  if exists "/artifactory/api/repositories/$1"; then
    log "Repository $1 exists"
  else
    log "Creating repository $1"
    run api -X PUT "/artifactory/api/repositories/$1" -H "Content-Type: application/json" -d "$2"
  fi
}

create_repo "${DEV_REPO}" "$(jq -n --arg k "${DEV_REPO}" --arg p "${PROJECT}" '{
  key: $k, projectKey: $p, rclass: "local", packageType: "docker",
  dockerApiVersion: "V2", environments: ["DEV"]}')"

create_repo "${RELEASE_REPO}" "$(jq -n --arg k "${RELEASE_REPO}" --arg p "${PROJECT}" '{
  key: $k, projectKey: $p, rclass: "local", packageType: "docker",
  dockerApiVersion: "V2", environments: ["PROD"]}')"

create_repo "${REMOTE_REPO}" "$(jq -n --arg k "${REMOTE_REPO}" --arg p "${PROJECT}" '{
  key: $k, projectKey: $p, rclass: "remote", packageType: "docker",
  url: "https://registry-1.docker.io/", enableTokenAuthentication: true,
  dockerApiVersion: "V2"}')"

# --- 3. Lifecycle ----------------------------------------------------------------
log "Setting project promote stages to DEV (global) and PROD (global release stage)"
run api -X PATCH "/access/api/v2/lifecycle/?project_key=${PROJECT}" \
  -H "Content-Type: application/json" \
  -d "$(jq -n --arg p "${PROJECT}" '{project_key: $p, promote_stages: ["DEV"]}')"
# PROD is the release stage and is not listed in promote_stages.
# Step 0 check C confirms the real stage keys (they may be project-prefixed).

# --- 4. AppTrust application -----------------------------------------------------
log "Creating AppTrust application ${APP_KEY} (ignored if it already exists)"
if [ "${DRY_RUN}" -eq 1 ]; then
  echo "[dry-run] jf apptrust app-create ${APP_KEY} --project=${PROJECT}"
else
  jf apptrust app-create "${APP_KEY}" --server-id "${SID}" --project="${PROJECT}" \
    --application-name="Builder Image" || log "app-create failed; assuming ${APP_KEY} already exists"
fi

# --- 5. Release gate (Unified Policy) -----------------------------------------------
# Template 1007 = evidence of a given predicate type on a resource or its parent
# application. Not 1003 (see the jfrog-apptrust-gates skill).
log "Verifying predicate type ${PREDICATE_TYPE} is registered"
if ! api /evidence/api/v1/config/categories/ | grep -qF "${PREDICATE_TYPE}"; then
  echo "WARNING: ${PREDICATE_TYPE} not found in evidence categories; the rule may match nothing" >&2
fi

rule_id=$(api "/unifiedpolicy/api/v1/rules?name=${RULE_NAME}" 2>/dev/null \
  | jq -r --arg n "${RULE_NAME}" '[.items[]? | select(.name == $n)][0].id // empty')
if [ -z "${rule_id}" ]; then
  log "Creating rule ${RULE_NAME}"
  if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] POST /unifiedpolicy/api/v1/rules ${RULE_NAME}"; rule_id="<new>"
  else
    rule_id=$(api -X POST /unifiedpolicy/api/v1/rules -H "Content-Type: application/json" \
      -d "$(jq -n --arg n "${RULE_NAME}" --arg t "${PREDICATE_TYPE}" '{
        name: $n,
        description: "Blocks release unless SLSA build provenance evidence is present.",
        is_custom: true, template_id: "1007",
        parameters: [{name: "predicateType", value: $t}]}')" | jq -r '.id')
  fi
else
  log "Rule ${RULE_NAME} exists (${rule_id})"
fi

policy_id=$(api "/unifiedpolicy/api/v1/policies?projectKey=${PROJECT}" 2>/dev/null \
  | jq -r --arg n "${POLICY_NAME}" '[.items[]? | select(.name == $n)][0].id // empty')
if [ -z "${policy_id}" ]; then
  log "Creating policy ${POLICY_NAME} (PROD release gate, block)"
  run api -X POST /unifiedpolicy/api/v1/policies -H "Content-Type: application/json" \
    -d "$(jq -n --arg n "${POLICY_NAME}" --arg r "${rule_id}" --arg p "${PROJECT}" '{
      name: $n,
      description: "PROD release requires SLSA build provenance.",
      action: {type: "certify_to_gate", stage: {key: "PROD", gate: "release"}},
      enabled: true, mode: "block", rule_ids: [$r],
      scope: {type: "project", project_keys: [$p]}}')"
else
  log "Policy ${POLICY_NAME} exists (${policy_id})"
fi

# --- 6. Release puller: read-only on the release repo ---------------------------
if exists "/access/api/v2/users/${PULLER_USER}"; then
  log "User ${PULLER_USER} exists"
else
  log "Creating user ${PULLER_USER}"
  if [ "${DRY_RUN}" -eq 1 ]; then pw="<random>"; else pw="$(openssl rand -base64 24)"; fi
  run api -X POST /access/api/v2/users -H "Content-Type: application/json" \
    -d "$(jq -n --arg u "${PULLER_USER}" --arg pw "${pw}" '{
      username: $u, email: ($u + "@example.invalid"), password: $pw,
      admin: false, profile_updatable: false, disable_ui_access: true}')"
fi

PERM="${PROJECT}-release-read"
log "Applying permission target ${PERM}: READ on ${RELEASE_REPO} for ${PULLER_USER} only"
run api -X PUT "/artifactory/api/v2/security/permissions/${PERM}" \
  -H "Content-Type: application/json" \
  -d "$(jq -n --arg n "${PERM}" --arg r "${RELEASE_REPO}" --arg u "${PULLER_USER}" '{
    name: $n,
    repo: {repositories: [$r], "include-patterns": ["**"], "exclude-patterns": [],
           actions: {users: {($u): ["read"]}}}}')"

# The default "Anything" target can give `readers` read on every local repo.
if api /artifactory/api/v2/security/permissions/Anything 2>/dev/null \
   | jq -e '.repo.repositories // [] | index("ANY LOCAL")' >/dev/null 2>&1; then
  echo "WARNING: permission target 'Anything' covers ANY LOCAL, so it includes ${RELEASE_REPO}." >&2
  echo "         Remove 'ANY LOCAL' from it, or exclude ${RELEASE_REPO}, then re-check." >&2
fi

# Mint a token only when none has been written yet. Re-running never rotates it.
if [ -s "${TOKEN_FILE}" ]; then
  log "Puller token file ${TOKEN_FILE} exists; not minting another"
elif [ "${DRY_RUN}" -eq 1 ]; then
  echo "[dry-run] mint 30-day non-refreshable token for ${PULLER_USER}"
else
  log "Minting a 30-day, non-refreshable token for ${PULLER_USER} -> ${TOKEN_FILE}"
  mkdir -p "$(dirname "${TOKEN_FILE}")"
  umask 077
  api -X POST /access/api/v1/tokens -H "Content-Type: application/x-www-form-urlencoded" \
    -d "username=${PULLER_USER}&scope=applied-permissions/user&expires_in=2592000&refreshable=false&description=${PROJECT}-release-puller" \
    | jq -r '.access_token' > "${TOKEN_FILE}"
  cat <<EOF

Store the token as GitHub secrets (never commit it):
  gh secret set BUILDERIMAGE_RELEASE_PULL_USER  --repo tomjfrog/runner-image-evidence-poc --body ${PULLER_USER}
  gh secret set BUILDERIMAGE_RELEASE_PULL_TOKEN --repo tomjfrog/runner-image-evidence-poc < ${TOKEN_FILE}
EOF
fi

log "Done. Next: infra/check-oidc.sh, then the Step 0 checks in docs/spec/design.md."
