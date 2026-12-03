#!/usr/bin/env bash
# Poll until SLSA provenance evidence is visible on the image's manifest.json.
#
# The build workflow's evidence is ingested by the setup-jfrog-cli post-job
# step, so it can lag the end of the build run. This closes that race before
# the release gate runs.
#
# Usage: wait-for-evidence.sh <version>
# Env:   DEV_REPO (builderimage-dev-local), IMAGE_NAME (builder-image),
#        PREDICATE_TYPE (https://slsa.dev/provenance/v1),
#        EVIDENCE_TIMEOUT seconds (300), EVIDENCE_INTERVAL seconds (10)
set -euo pipefail

version="${1:?usage: wait-for-evidence.sh <version>}"
dev_repo="${DEV_REPO:-builderimage-dev-local}"
image="${IMAGE_NAME:-builder-image}"
predicate_type="${PREDICATE_TYPE:-https://slsa.dev/provenance/v1}"
timeout="${EVIDENCE_TIMEOUT:-300}"
interval="${EVIDENCE_INTERVAL:-10}"

subject="${dev_repo}/${image}/${version}/manifest.json"
deadline=$(( $(date +%s) + timeout ))

while :; do
  # jf evd get --subject-repo-path / --include-predicate / --format json
  # were checked against `jf evd get --help` (jf 2.135.0).
  if out=$(jf evd get --subject-repo-path "${subject}" --include-predicate --format json 2>/dev/null) \
     && grep -qF "${predicate_type}" <<<"${out}"; then
    echo "Found ${predicate_type} evidence on ${subject}"
    exit 0
  fi
  if [ "$(date +%s)" -ge "${deadline}" ]; then
    echo "Timed out after ${timeout}s waiting for ${predicate_type} on ${subject}" >&2
    exit 1
  fi
  echo "No ${predicate_type} evidence on ${subject} yet; retrying in ${interval}s"
  sleep "${interval}"
done
