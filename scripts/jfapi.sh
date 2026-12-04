#!/usr/bin/env bash
# Wrapper around `jf api` that prints only the JSON response body on stdout.
#
# Depending on the jf version, `jf api` can interleave "[Info] Http Status"
# log lines with the body, which breaks `| jq`. This drops everything before
# the first line that starts a JSON document, and keeps the exit status of
# jf api (non-2xx exits 1). Raw output goes to stderr on failure.
#
# Usage: scripts/jfapi.sh <jf api args...>
# Env:   JF_SERVER_ID  optional; passed as --server-id (for local runs)
set -uo pipefail

extra=()
[ -n "${JF_SERVER_ID:-}" ] && extra=("--server-id=${JF_SERVER_ID}")
raw=$(jf api ${extra[@]+"${extra[@]}"} "$@" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ]; then
  printf '%s\n' "${raw}" >&2
  exit "${rc}"
fi
body=$(printf '%s\n' "${raw}" | sed -n '/^[[:space:]]*[{[]/,$p')
if [ -z "${body}" ]; then
  printf 'jfapi: no JSON body in response to jf api %s\n%s\n' "$*" "${raw}" >&2
  exit 1
fi
printf '%s\n' "${body}"
