# POC report (work in progress)

**Status as of 2026-12-03:** the happy path runs end to end on `tomjpd2`. The two negative checks in the spec have not been run yet, so the controls are shown to let a good image through but not yet shown to stop a bad one.

Design: [spec/design.md](spec/design.md). Problems hit along the way: [operational-issues.md](operational-issues.md).

## Where we are

| Step | Result | Evidence |
| --- | --- | --- |
| Step 0: provision with `infra/setup.sh`, check OIDC with `infra/check-oidc.sh` | Done | Project `builderimage`, repos, stages, application, gate rule and policy, puller user and token exist |
| Step 1: build, attest, create Application Version | Done | [Build run 47237424245](https://github.com/tomjfrog/runner-image-evidence-poc/actions/runs/47237424245) produced version `1.0.4` |
| Step 2: gate and release `DEV` to `PROD` | Done | [Release run 47235758977](https://github.com/tomjfrog/runner-image-evidence-poc/actions/runs/47235758977) was blocked (provenance not on the version); [release run 47237634103](https://github.com/tomjfrog/runner-image-evidence-poc/actions/runs/47237634103) passed after the fix |
| Step 3: verify and run in the released image | Done | [Consume run 47239853745](https://github.com/tomjfrog/runner-image-evidence-poc/actions/runs/47239853745) |
| Step 4: negative checks | Not started | |
| Step 4: final write-up | This file, in progress | |

Released version `1.0.4`:

- Release status `TRUSTED_RELEASE`, stage `PROD`
- Digest `sha256:10b4960ea27f0c1270a09fd31ecaf8abc46164caa1194ab8f93f2bf1b1eeda3c`
- In-image check: user `runner`, uid 1001, Ubuntu 24.04.5 LTS, JFrog CLI 2.136.0, git 2.43.0, jq 1.7

## What this shows so far

1. **A GitHub workflow can produce a governed artifact.** One push builds the image, publishes it to `builderimage-dev-local`, creates a Sigstore SLSA attestation, and registers an AppTrust Application Version from it. The workflows use short-lived OIDC tokens. The only stored JFrog credentials are the puller token and the evidence signing key.
2. **The AppTrust gate is actually evaluated.** The `PROD` gate rejected the first release because SLSA provenance was missing on the Application Version. It allowed the release once the provenance was attached there. It does not pass by default.
3. **The image that runs is the image that was released.** The verify job found the same sha256 in three places: the AppTrust lifecycle record for the version, `builderimage-dev-local`, and `builderimage-release-local`. The consumer then pulled the image by that digest. Digest pulls are content-addressed, so the container that ran is byte-for-byte the image that passed the gate.
4. **Consumers can make verification a precondition.** `run-in-image` only starts after `verify` passes. `verify` requires `TRUSTED_RELEASE`; `RELEASED` is not enough.

## Limits of what is shown

- **The gate checks that provenance exists, not what it says.** It looks for an evidence record of type `https://slsa.dev/provenance/v1` on the Application Version. It does not check the builder identity, source repo or branch inside it.
- **The gate trusts a JFrog key, not Sigstore directly.** The provenance on the Application Version is the Sigstore predicate re-signed with `EVIDENCE_PRIVATE_KEY`. Anyone who holds that secret could attach provenance that passes. The original Sigstore attestation stays on the image. `verify` only checks that it exists; it does not verify the signature.
- **The OIDC identity is broad.** Every workflow in the `tomjfrog` org gets a platform admin token on `tomjpd2`. Admins can write to the release repo, so "only AppTrust writes there" holds by convention, not by permission. This is acceptable only for a lab.
- **A consumer can skip `verify`.** The second layer is that the puller token can only read `builderimage-release-local`.
- **Provenance is the only evidence.** No scan, SBOM or policy evidence. In this POC, "trusted" means "built by our workflow and released through the gate". It does not mean "safe".

## Findings that matter for the design

- **The gate can't see evidence on the image.** The gate rule (template 1007) reads evidence on the application, the version, its sources, and the artifacts in the version. GitHub's attestation lives on the image, so it had to be bridged onto the Application Version with `jf evd create --application-key ... --application-version ...`. This is the main design change from the original spec. See [operational-issues.md](operational-issues.md), entry 1.
- **Most failures came from small CLI and API details.** Examples: the CLI version pin, `--server-id=` syntax, the AppTrust `/content` endpoint, `jf api` output, and environment variable scope in a reusable workflow. All are recorded in [operational-issues.md](operational-issues.md).

## Next steps

1. **Run the negative checks:**
   - Build with `skip-attestation: true`, then release that version. Expect the gate to block it, with no image in `builderimage-release-local`.
   - Run the consumer for a version that exists only in `DEV`. Expect `verify` to fail and `run-in-image` never to start.
2. **Finish this report** with the negative-check results and definitions of `RELEASED` and `TRUSTED_RELEASE`.
3. **Decide what a later iteration should tighten:**
   - make the gate check predicate content, such as the builder ID and source repo
   - verify the Sigstore signature in `verify`, not just its presence
   - narrow the OIDC mapping to this repo and `refs/heads/main`, with a scoped user
   - move the puller token to an environment secret
