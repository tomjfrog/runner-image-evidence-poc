# Runner Image Evidence POC

A simulated GitHub Actions builder image is built in a workflow, published to Artifactory with GitHub SLSA build provenance as JFrog Evidence, released through an AppTrust `DEV` to `PROD` lifecycle that is gated on that provenance, and then used as the job container in a consumer workflow after a verify job confirms it is a `TRUSTED_RELEASE` whose digest matches the lifecycle record.

The design is in [docs/spec/design.md](docs/spec/design.md). Read it first.

## Layout

| Path | Purpose |
| --- | --- |
| `.github/workflows/build-builder-image.yml` | Build, push, attest, create the Application Version |
| `.github/workflows/release-builder-image.yml` | Release to `PROD` through the gate |
| `.github/workflows/verify-builder-image.yml` | Reusable verify job; outputs the digest-pinned `image_ref` |
| `.github/workflows/consume-builder-image.yml` | Example consumer running a job inside the image |
| `images/builder-image/Dockerfile` | The simulated builder image (UID 1001) |
| `scripts/wait-for-evidence.sh` | Waits for provenance ingestion before release |
| `scripts/verify-release.sh` | The three verification checks |
| `infra/setup.sh` | Idempotent JFrog setup: project, repos, app, gate, puller |
| `infra/check-oidc.sh` | Read-only check that the existing GitHub OIDC integration can issue tokens to any `tomjfrog` repo |

## Status

Written from the spec; **nothing here has been run against `tomjpd2` yet**. Run the Step 0 checks (spec section "Step 0") before trusting it. Known unverified spots:

- `scripts/verify-release.sh`: the AppTrust REST path and the jq paths for release status and releasable sha256 (Step 0 check D). They are overridable by env var.
- `infra/setup.sh`: the lifecycle `promote_stages` value and stage keys (check C); the permission-target and token calls.
- OIDC: the POC reuses `github-oidc-integration` on `tomjpd2`, whose `default` mapping (claim `repository_owner=tomjfrog`) issues a 90-minute token as `tomj@jfrog.com`, a platform admin. All workflows share that identity (see "Things to know").

## Setup order

1. `infra/setup.sh --dry-run`, then `infra/setup.sh` (platform admin on the server in `SID`, default `tomjpd2`).
2. `infra/check-oidc.sh` to confirm the existing OIDC integration works for the org. Then set the repo settings (admin on this repo is enough):
   - variables: `JF_URL=https://tomjpd2.jfrog.io`, `JF_REGISTRY=tomjpd2.jfrog.io`
   - secret `OIDC_PROVIDER_NAME=github-oidc-integration`
   - secret `EVIDENCE_PRIVATE_KEY` and variable `EVIDENCE_KEY_ALIAS=builderimage-build` (from `jf evd gen-keys --key-alias=builderimage-build`; the public key is already in Trusted Keys)
   - secrets `BUILDERIMAGE_RELEASE_PULL_USER` and `BUILDERIMAGE_RELEASE_PULL_TOKEN` (printed by `infra/setup.sh`)
   - the `release` environment with required reviewers
3. Run the Step 0 checks and record notes in `docs/spikes/`.
4. Run **Build builder image**, then **Release builder image** with the new version, then **Consume builder image**.

## Negative checks

- **Missing provenance:** run *Build builder image* with `skip-attestation: true`, then *Release builder image* for that version with `skip-evidence-wait: true`. The `PROD` gate must reject it.
- **Not a trusted release:** run *Consume builder image* for a version that was never released. The verify job must fail before the container job starts.

## Things to know

- **One shared admin identity.** Every workflow's OIDC token maps to `tomj@jfrog.com`, a platform admin, so the build, release and verify workflows can all read and write the release repo. The spec's per-workflow separation and the "other principals get 403" tests do not hold in this POC, and the release gate is the only thing standing between a build and the release repo. Replace the mapping with per-workflow identities before relying on this as a control.
- Platform admins can read and write every repo. Nothing in Artifactory can exclude them.
- The puller token is the real access control on the release repo. The verify job is a second layer that a workflow author can skip.
- `REPO_TOKEN` in the consumer is a fallback until Step 0 check G shows the verifier can read the release repo's metadata with its own identity.
