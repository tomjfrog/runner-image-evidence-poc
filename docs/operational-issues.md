# Operational Issues

Problems hit while building and running this POC, with cause, fix and what to do next time. Add new entries at the bottom.

## 1. Release gate blocked: "Missing evidence: https://slsa.dev/provenance/v1"

- **Symptom:** `jf apptrust version-release` failed the PROD gate even though the build had a GitHub SLSA attestation.
- **Cause:** The gate rule (template 1007) only reads evidence attached to the application, the application version, its sources, or the artifacts of that version. `actions/attest-build-provenance` writes a Sigstore attestation to GitHub and the OCI registry. It is not attached as JFrog evidence on the Application Version, so the gate could not see it.
- **Fix:** After `version-create`, the build workflow extracts the SLSA predicate from the attestation bundle (`.dsseEnvelope.payload | base64 -d | jq .predicate`). It then runs `jf evd create --application-key ... --application-version ... --predicate-type https://slsa.dev/provenance/v1` signed with a JFrog evidence key (`EVIDENCE_PRIVATE_KEY`, `EVIDENCE_KEY_ALIAS`).
- **Trade-off:** The evidence on the version is JFrog-key-signed, not Sigstore-signed. The Sigstore attestation is still published separately. The gate trusts the JFrog key.
- **Known warning:** `https://slsa.dev/provenance/v1` is not in the evidence categories config. This only produces a warning. The gate works once the evidence is on the version.

## 2. Evidence is asynchronous

- **Symptom:** A release started right after build could fail because the evidence was not yet queryable.
- **Fix:** `scripts/wait-for-evidence.sh` polls `jf evd get` before `version-release`. Use `skip-evidence-wait` only for debugging.

## 3. `jf api` output is not clean JSON

- **Symptom:** `jq: parse error` when piping `jf api` output.
- **Cause:** `jf api` prints extra non-JSON lines before the body.
- **Fix:** `scripts/jfapi.sh` returns only the JSON body and keeps the failure exit code.

## 4. `jf api` missing on the runner

- **Symptom:** `'jf api' is not a jf command`.
- **Cause:** `setup-jfrog-cli` installed an older CLI version.
- **Fix:** Pin `version: 2.135.0` on every `setup-jfrog-cli` step.

## 5. Flag syntax: `--server-id`

- **Symptom:** `flag provided but not defined` with `--server-id tomjpd2`.
- **Fix:** Use `--server-id=tomjpd2`.

## 6. AppTrust version read endpoint

- **Symptom:** `GET /apptrust/api/v1/applications/<app>/versions/<v>` returned 405.
- **Fix:** Use `/versions/<v>/content?include=releasables&limit=50`. It returns `release_status` and the releasables with their sha256.

## 7. macOS bash 3.2 and empty arrays

- **Symptom:** `extra[@]: unbound variable` when running `jfapi.sh` locally.
- **Fix:** Expand optional arrays as `${extra[@]+"${extra[@]}"}`.

## 8. Reusable workflow: `JF_URL` not visible to the verify step

- **Symptom:** Consumer `verify` job failed with exit code 1 right after `[PASS] Release status`. No `[FAIL]` line was printed.
- **Cause:** `JF_URL` was set as `env:` only on the `setup-jfrog-cli` step. `scripts/verify-release.sh` runs with `set -u` and reads `${JF_URL}` for the release-repo reads that use `REPO_TOKEN`. The variable was unset in that step, so the script died on an unbound variable. It passed locally because `JF_URL` was exported in the shell.
- **Fix:** Moved `JF_URL` to job-level `env` in `verify-builder-image.yml`.
- **Lesson:** A script that passes locally can fail in CI because of environment scope. Run scripts with a clean env (`env -i`) before relying on them in a workflow. Print the failing check name on error, for example with an `ERR` trap, so a silent exit is easier to diagnose.

## 9. Approval gate and the CLI

- **Symptom:** The `release` environment needs a reviewer, so `gh workflow run` does not finish by itself. My approval call also printed "expected an object but got: string".
- **Cause:** The error came from a `--jq` expression on the response. The approval itself succeeded.
- **Fix:** Approve in the UI, or call the pending-deployments API and ignore that response shape.

## 10. Shared admin OIDC identity (accepted for now)

- **Observation:** The existing org-wide mapping on tomjpd2 maps every workflow in `tomjfrog` to `tomj@jfrog.com`, a platform admin.
- **Impact:** Any workflow in the org can read and write the POC repositories. The trust model relies on digest pinning, release status, and the evidence check. It does not rely on who can write.
- **Mitigation:** The release repo is read-restricted to a puller user (`REPO_TOKEN`) for the consumer. Tighten with a per-repo mapping and a scoped user in a later iteration.

## 11. Old commits remain reachable after history rewrite

- **Observation:** History was rewritten and force-pushed to remove customer references. Old commits (`08dc9c8`, `27a6bd6`) can still be fetched by SHA on GitHub until GitHub garbage-collects them.
- **Action:** Contact GitHub Support to purge them if that matters.

## 12. Consumer job output not visible in the GitHub UI

- **Symptom:** The `run-in-image` job showed only "This job succeeded" with no steps or log. The raw log had the output. The jobs API (`/actions/runs/<id>/jobs`) returned HTTP 502 at the same time.
- **Cause:** A problem on the GitHub side. The step itself ran and printed its output.
- **Fix:** The step now writes `::notice::` annotations (image digest, container identity, tool versions) and a table to the step summary. Both show on the run page without opening the job log. Check-run annotations can also be read with `gh api repos/<repo>/check-runs/<id>/annotations`.
