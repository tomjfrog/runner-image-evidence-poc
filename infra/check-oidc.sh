#!/usr/bin/env bash
# Read-only check that the existing GitHub OIDC integration on the server can
# issue a short-lived token to any repo in the tomjfrog GitHub org.
#
# The POC does not create an OIDC integration. Every workflow uses the
# integration named in the OIDC_PROVIDER_NAME secret (github-oidc-integration).
#
# Usage: infra/check-oidc.sh
# Env:   SID [tomjpd2], OIDC_NAME [github-oidc-integration], GH_ORG [tomjfrog]
set -euo pipefail

SID="${SID:-tomjpd2}"
OIDC_NAME="${OIDC_NAME:-github-oidc-integration}"
GH_ORG="${GH_ORG:-tomjfrog}"

api() { jf api --server-id "${SID}" "$@" 2>/dev/null | sed '/^[0-9:]* \[Info\]/d'; }

integration=$(api "/access/api/v1/oidc" | jq -c --arg n "${OIDC_NAME}" '.[] | select(.name == $n)')
[ -n "${integration}" ] || { echo "FAIL: OIDC integration ${OIDC_NAME} not found on ${SID}" >&2; exit 1; }

provider=$(jq -r '.provider_type' <<<"${integration}")
issuer=$(jq -r '.token_issuer' <<<"${integration}")
echo "Integration ${OIDC_NAME}: provider_type=${provider} token_issuer=${issuer}"
[ "${provider}" = "GitHub" ] && [ "${issuer}" = "${GH_ORG}" ] \
  || { echo "FAIL: not a GitHub integration for org ${GH_ORG}" >&2; exit 1; }

mapping=$(api "/access/api/v1/oidc/${OIDC_NAME}/identity_mappings" \
  | jq -c --arg o "${GH_ORG}" '[.[] | select(.claims.repository_owner == $o)][0] // empty')
[ -n "${mapping}" ] || { echo "FAIL: no identity mapping with claim repository_owner=${GH_ORG}" >&2; exit 1; }

echo "Org-wide mapping: $(jq -r '.name' <<<"${mapping}")"
echo "  username:   $(jq -r '.token_spec.username' <<<"${mapping}")"
echo "  scope:      $(jq -r '.token_spec.scope' <<<"${mapping}")"
echo "  expires_in: $(jq -r '.token_spec.expires_in' <<<"${mapping}") seconds"
echo "OK: any repo in ${GH_ORG} can obtain a token as that identity."
echo "NOTE: every workflow in the POC shares this one identity, so the per-workflow"
echo "      permission separation described in the spec does not apply."
