# Runner Image Evidence POC: Design Spec

Date: 2026-12-03
Status: Draft v5 (slimmed). Ready for handoff once open items 1 and 2 are answered and AppTrust is confirmed enabled on the instance (Step 0, check B). The larger v4 scope (Edge delivery, a second promotion scenario, a QA stage, extra evidence, a full negative-test matrix) is parked under "Later phases".

## Goal

Show one end-to-end chain for a first-party image used as the builder (job container) in a GitHub Actions workflow:

1. A GitHub Actions workflow builds a simulated builder image, publishes it to Artifactory, and attaches GitHub SLSA build provenance to it as JFrog Evidence. An AppTrust Application Version is created from that image.
2. The Application Version is promoted from `DEV` to `PROD`. A gate on that step checks that the SLSA build provenance is present on the version, and blocks the release if it is not.
3. A consumer GitHub Actions workflow runs a job inside the released image. Before the job starts, a verify job confirms that the version has release status `TRUSTED_RELEASE` and that the image digest it is about to pull is the same digest that went through the lifecycle. Only then does the container job start.

The POC is done when a reviewer can watch an image go from build to evidence to gated release to use in a job, and can see two failure cases stopped at the right point (see "Negative checks").

## Use case

The use case is certified builder images: the images used as job containers in CI runs must be provably the images that were built and gated with the right evidence. The concern is that the image a build runs in must really be the image that was built and passed its lifecycle policy. Open-source dependencies are out of scope. Self-hosted runners with Edge-delivered images are the longer-term topology and are parked under "Later phases"; this POC uses GitHub-hosted runners to avoid private network setup.

## Decisions

| Topic | Decision |
| --- | --- |
| Runner | GitHub-hosted (`ubuntu-latest`). The image is used as a job container (`jobs.<id>.container`) |
| GitHub | github.com, org `tomjfrog`, repo `tomjfrog/runner-image-evidence-poc` |
| Provenance | GitHub's `actions/attest-build-provenance` (Sigstore-signed SLSA v1), ingested onto the image. The same SLSA predicate is also attached to the Application Version, signed with one JFrog-managed key (`builderimage-build`), because the release gate only reads evidence on the version and the platform rejects Sigstore bundles there (confirmed on `tomjpd2`) |
| Release Bundles | Not used. Lifecycle is AppTrust Application Versions only |
| JFrog instance | `tomjpd2`, assumed to be `https://tomjpd2.jfrog.io` (open item 1) |
| JFrog project | Key `builderimage`, display name "Builder Image POC". All resources are prefixed `builderimage-` |
| AppTrust application | Key `builder-image`, display name "Builder Image" |
| Image name | `builder-image` is the Docker image name and the AppTrust application key |
| Version and tag | `1.0.<github.run_number>`, used as both the Docker tag and the Application Version, so a tag maps to exactly one version |
| OIDC | Reuse the existing integration `github-oidc-integration` on `tomjpd2` (provider GitHub, token issuer `tomjfrog`). Its `default` identity mapping matches `repository_owner=tomjfrog`, so any repo in the org gets a 90-minute (5400 s) token. No integration or mapping is created by this POC |
| Architecture | `linux/amd64` only |
| Lifecycle | `DEV` then `PROD`. `PROD` is the release stage, so "promote to PROD" is `jf at version-release` |

## Flow

```mermaid
flowchart LR
  Build["build-builder-image.yml"] -->|"push, digest X"| Dev[(builderimage-dev-local)]
  Build -->|"attest-build-provenance"| Evd["SLSA provenance evidence on X"]
  Build --> Ver["jf at version-create 1.0.N"]
  Ver --> DEV["Stage DEV"]
  DEV -->|"jf at version-release"| Gate{"PROD release gate: provenance present"}
  Gate -->|pass| Rel[(builderimage-release-local)]
  Gate -->|fail| Rej["Release rejected"]
  Rel --> Verify["consumer verify job"]
  Verify -->|"TRUSTED_RELEASE and digest match"| Job["container job pulls image at sha256 X"]
```

## 1. Build and attest

Workflow `build-builder-image.yml`, triggered by a push to `main` or manually. It has a boolean input `skip-attestation` (default false), used only by the negative check below.

Steps:

1. Check out the repo.
2. `jfrog/setup-jfrog-cli@v4` with OIDC (`oidc-provider-name`, `JF_URL`, `JF_PROJECT=builderimage`; no `oidc-audience`, because the existing integration has none). Job permissions: `contents: read`, `id-token: write`, `attestations: write`.
3. `docker/login-action` to the Artifactory registry host, using the `oidc-user` and `oidc-token` outputs of the setup step.
4. `docker/setup-buildx-action`, then `docker/build-push-action` with:
   - `platforms: linux/amd64`
   - `provenance: false` and `sbom: false`. Without these, buildx attaches its own attestations and pushes an image index (`list.manifest.json`) instead of a single manifest. The rest of the spec compares one manifest digest, so the push must produce a plain manifest.
   - `push: true` and tag `<registry>/builderimage-dev-local/builder-image:1.0.<run_number>`.
   - The action's `digest` output is the digest of record for the later steps. Step 0 check A confirms it equals the digest Artifactory reports for `manifest.json`.
5. Unless `skip-attestation` is true, `actions/attest-build-provenance` with `subject-name: oci://<registry>/builderimage-dev-local/builder-image` and `subject-digest: ${{ steps.build.outputs.digest }}`. The `oci://` prefix is required so JFrog parses the subject as an image.
6. `jf at version-create builder-image 1.0.<run_number> --source-type-packages="type=docker, name=builder-image, version=1.0.<run_number>, repo-key=builderimage-dev-local"`. This creates the Application Version from the image package. `version-create` also has `--skip-unassigned`, which per its help text promotes a new version to the first lifecycle stage automatically when all sources sit in repos mapped to that stage; otherwise the version is left unassigned. Step 0 check C decides whether it is needed.

7. Unless `skip-attestation` is true, attach the SLSA predicate to the Application Version: extract `.predicate` from the attestation bundle (`steps.attest.outputs.bundle-path`, field `dsseEnvelope.payload`, base64) and run `jf evd create --application-key builder-image --application-version <version> --predicate <file> --predicate-type https://slsa.dev/provenance/v1 --key <private key> --key-alias builderimage-build`. The private key is the repo secret `EVIDENCE_PRIVATE_KEY`; the alias is the repo variable `EVIDENCE_KEY_ALIAS`; the public key is in Trusted Keys (created with `jf evd gen-keys`). Verified against `jf evd create --help` and run successfully on `tomjpd2`.

How the evidence reaches JFrog: the `setup-jfrog-cli` post step (at the end of the job) finds the attestation files GitHub wrote and runs `jf evd create --sigstore-bundle <file> --provider-id github` for each, taking the subject from the bundle. The result is an evidence record on the image's `manifest.json` in `builderimage-dev-local` with predicate type `https://slsa.dev/provenance/v1`. Because the evidence is attached after the main steps, step 6 can run before it is ingested; the release gate, which runs later, is what needs it, and the release workflow waits for it (see section 2).

Command verification (per the JFrog CLI discovery rule): `jf at version-create`, `jf at version-release` and `jf evd create --sigstore-bundle` were checked against `jf ... --help` on jf 2.135.0 while writing this spec. Re-run `--help` for each before the first use in a workflow.

### The image

`images/builder-image/Dockerfile` is a deliberately small simulated builder: `ubuntu:24.04` (pulled through `builderimage-dockerhub-remote`) with `git`, `curl`, `jq`, `ca-certificates`, the JFrog CLI, and a non-root user `runner` (UID 1001). OCI labels record the source repository, commit and run URL. There are no structure tests, SBOM or scan in this POC.

## 2. Gate and release

Workflow `release-builder-image.yml`, manual dispatch with a `version` input, in a protected `release` GitHub environment.

**Gate.** One Unified Policy rule and one policy, both created once by `infra/setup.sh` using `jf api` against `/unifiedpolicy/api/v1/*` (there is no dedicated `jf` subcommand for Unified Policy; see the `jfrog-apptrust-gates` skill):

- Rule `builderimage-require-slsa-provenance`: rule template `1007`. Its rego (`GET /unifiedpolicy/api/v1/templates`) matches verified evidence of the predicate type on the application, the Application Version, the version's sources, or the version's own artifact subjects. It does not read evidence on the image package in the dev repo. Evidence on the Application Version is what this POC relies on, parameter `predicateType=https://slsa.dev/provenance/v1`. Do not use template `1003`, which validates but means something different. Template ids come from `GET /unifiedpolicy/api/v1/templates` (the `rule-templates` path in the skill returns 404 on `tomjpd2`), and confirm the predicate type is registered with `GET /evidence/api/v1/config/categories/` (trailing slash needed).
- Policy `builderimage-prod-release-gate`: action `certify_to_gate` on stage `PROD`, gate `release`, mode `block`, scope project `builderimage`, with the rule above.

**Release step.**

1. Wait until the provenance evidence for the image is visible (poll the evidence API for the digest, with a timeout). This closes the race with the post-job ingestion in section 1.
2. `jf at version-release builder-image <version> --promotion-type=copy --overwrite-strategy=disabled`. Per `jf at version-release --help`, `--sync` defaults to true, so the command waits for the result. `--overwrite-strategy=disabled` stops a release from replacing an existing path with different content.
3. On a rejected release the step fails and prints the gate's messages. The rejection is recorded on the Application Version.

When the gate passes, the image is copied to `builderimage-release-local` and the version's release status becomes `TRUSTED_RELEASE`. Step 0 check D confirms the exact status value and where the API reports it.

## 3. Consume and verify

Two workflows:

- `verify-builder-image.yml`, reusable (`workflow_call`). Inputs: `version`, and optional `registry_host` and `registry_repo` (defaulting to `tomjpd2.jfrog.io` and `builderimage-release-local`; nothing else hard-codes the host). Outputs: `image_ref` and `digest`.
- `consume-builder-image.yml`, an example consumer that calls the reusable workflow and then runs a job in the image.

The verify job authenticates with GitHub OIDC (the shared org-wide mapping, see "Principals") and reads the Application Version through the AppTrust REST API using `jf api`. `jf at` has no command that reads a version's status or contents, so REST is the only route. The checks, all fail-closed:

1. **Release status.** The Application Version's release status is exactly `TRUSTED_RELEASE`. `RELEASED` is not accepted in this POC, because it may allow a release that did not clear every gate (see "Known limits").
2. **Digest match.** The sha256 of the image releasable on the Application Version equals the sha256 of `builderimage-release-local/builder-image/<version>/manifest.json`. The first comes from the lifecycle record, the second from the repository. A mismatch means the image in the release repo is not the one that went through the lifecycle.
3. **Provenance present.** An evidence record of type `https://slsa.dev/provenance/v1` exists on that digest.

On success it writes a short table (check, expected, actual, result) to `$GITHUB_STEP_SUMMARY` and outputs `image_ref=<registry_host>/<registry_repo>/builder-image@sha256:<digest>` and the bare digest. The image reference is not a secret, so GitHub passes it between jobs.

The container job uses the output, never a tag:

```yaml
jobs:
  verify:
    uses: ./.github/workflows/verify-builder-image.yml
    with: { version: "1.0.42" }
  build:
    needs: verify
    runs-on: ubuntu-latest
    container:
      image: ${{ needs.verify.outputs.image_ref }}
      credentials:
        username: ${{ secrets.BUILDERIMAGE_RELEASE_PULL_USER }}
        password: ${{ secrets.BUILDERIMAGE_RELEASE_PULL_TOKEN }}
    steps:
      - run: test "$(id -u)" = 1001 && jf --version && git --version
```

Because the reference ends in `@sha256:<digest>`, the container engine rejects any content that does not match the digest the verify job checked. This is what ties the verification to the image that actually runs. The credentials are a read-only token for `svc-builderimage-release-puller`, stored as a GitHub secret. GitHub OIDC cannot supply them: `container.credentials` is needed when the job starts, and GitHub drops job outputs that contain secrets, so an earlier job cannot mint and pass a token.

**Optional stronger identity check.** `gh attestation verify oci://<registry>/builderimage-release-local/builder-image@sha256:<digest> --owner tomjfrog` checks the Sigstore signature and that a workflow in this org built the image. It is "who it says it is" in the strongest sense, but it needs the image to be reachable from the runner and the attestation to be findable by digest. Include it only if Step 0 check E shows it works against Artifactory. If included, it is a fourth check in the table; if not, the SLSA evidence in JFrog and the digest match carry the claim.

## Platform objects

| Item | Value |
| --- | --- |
| Instance | `https://tomjpd2.jfrog.io` |
| Project | Key `builderimage` |
| Dev repo | `builderimage-dev-local` (Docker, local), assigned to the `DEV` stage |
| Release repo | `builderimage-release-local` (Docker, local), assigned to the `PROD` stage. Readable only by `svc-builderimage-release-puller` (plus platform admins). No anonymous access, not in any virtual repository, and excluded from any default "any local repository" permission target |
| Base image remote | `builderimage-dockerhub-remote` (Docker, remote to Docker Hub) |
| AppTrust application | `builder-image` in project `builderimage` |
| Lifecycle stages | `DEV` and `PROD` (a release stage). Stage keys are confirmed in Step 0 check C, since they may be project-prefixed |
| Gate | The rule and policy in section 2 |

### Principals

OIDC is not created by this POC. All three workflows exchange their GitHub token with the existing `github-oidc-integration`. Its `default` mapping (claim `repository_owner=tomjfrog`, scope `applied-permissions/user`, 5400 s) issues the token as the user `tomj@jfrog.com`, who is a platform admin on `tomjpd2`. `infra/check-oidc.sh` confirms this read-only.

| Principal | How it authenticates | Can do | Cannot do |
| --- | --- | --- | --- |
| Build, release and verify workflows (one shared identity) | GitHub OIDC, org-wide `default` mapping, user `tomj@jfrog.com` | Everything the user can do, which includes admin: deploy to and read any repo, create evidence, release Application Versions | Nothing the POC relies on. The workflows differ only in the steps they run |
| `svc-builderimage-release-puller` | Service user and scoped token, stored as a repo secret | Read `builderimage-release-local` | Anything else. This is the only credential in the POC that is actually scoped |

Consequences: the per-workflow separation, the "other principals get 403" tests and the "only the puller can read the release repo" claim do not hold while the shared admin identity is used, and `REPO_TOKEN` is unnecessary for the verifier because it can already read the repo. The release gate and the digest checks still work and are what the POC demonstrates. To make the access claims real, add per-workflow identity mappings (matching `repository` and `job_workflow_ref`) to the existing integration with scoped groups, in place of the org-wide one for this repo.

Step 0 check F records the permissions a non-admin release identity would need, so the per-workflow mappings can be added later.

## Step 0: checks to run before building

Each check ends in a short note in `docs/spikes/` and, where useful, captured JSON.

| ID | Question | Why it matters | If the answer is no |
| --- | --- | --- | --- |
| A | Is the GitHub attestation ingested and attached to `manifest.json` in `builderimage-dev-local`, and does the `digest` output of `build-push-action` equal the sha256 Artifactory shows and the digest Docker pulls by? | Everything downstream compares this digest | Use the digest read from Artifactory after push; use a repo-path subject for `jf evd create` |
| B | Is AppTrust enabled on `tomjpd2` (`jf at ping`), and does rule template `1007` see package evidence through the Application Version at the `PROD` release gate, and block when it is missing? | The gate is the center of step 2 | Run an evidence-presence check in the release workflow before `version-release`, and say in the report that the gate is then a script, not a platform control |
| C | How does a newly created version enter `DEV` (`--skip-unassigned` or an explicit `jf at version-promote`)? What are the real stage keys? | The version must be in `DEV` before release | Add the explicit promotion step to the build workflow |
| D | Which AppTrust REST endpoints and fields give release status and the releasable's sha256? Is the status value for a gated release exactly `TRUSTED_RELEASE`? | The verify job depends on them. `jf api docs search` needs the full CLI bundle, which the Homebrew build lacks, so use the official install or the REST docs | Adjust the verify checks to the fields that exist |
| E | Does `gh attestation verify` work for an image stored in Artifactory (reachable by digest from the runner)? | Optional fourth check | Drop it |
| F | What permissions does the release identity need for `version-release`? | Decides whether "nothing writes to the release repo directly" is true, or "only the release identity can" | Document it, and add a test that it cannot push to the release repo directly |
| G | Can the verifier read release status, releasable sha256 and evidence without read on the release repo? | Keeps the release repo readable by its puller only | The verify job uses the puller token |

## Negative checks

Only two, enough to show the controls work:

| Case | How to produce it | Expected result |
| --- | --- | --- |
| Missing provenance | Run the build with `skip-attestation: true`, then try to release that version | The release is rejected by the `PROD` gate; no image appears in `builderimage-release-local`; the rejection shows on the Application Version |
| Not a trusted release | Run the consumer for a version that exists only in `DEV` (or was rejected) | The verify job fails on release status or on the missing release path; the container job never starts |

## Acceptance criteria

- `infra/setup.sh` creates the project, repos, stages, application, rule, policy, service user and token, and a second run changes nothing.
- A push to `main` produces an image in `builderimage-dev-local`, SLSA provenance evidence on it visible in the JFrog UI, and an Application Version in `DEV`.
- `release-builder-image.yml` releases a version that has the provenance, and the version shows `TRUSTED_RELEASE` with the image in `builderimage-release-local`.
- The consumer workflow runs its job inside the image, pulled by digest, and the step summary shows every check passing.
- Both negative checks behave as listed.
- No long-lived JFrog credentials in the build, release or verify workflows. The only stored JFrog secret is the puller token.
- `verify-builder-image.yml` takes the registry host and repo as inputs; nothing else hard-codes the host.
- Step 0 notes exist for checks A to G.

## Known limits (accepted for this POC)

- **The verify job can be skipped.** A workflow author can leave it out. The real control is that the puller token only reaches `builderimage-release-local`, which only AppTrust release writes to. The verify job is a second layer.
- **Platform admins can read and write the release repo.** Nothing in Artifactory can exclude them. The README says so.
- **`RELEASED` versus `TRUSTED_RELEASE`.** The POC accepts only `TRUSTED_RELEASE`. If `RELEASED` means a release with a warned or waived gate, accepting it would weaken the guarantee. Define both statuses in the report.
- **Gate overrides** (waivers, project admins promoting around a gate) are not tested here.
- **Puller token scope.** The token is a repo secret. Any workflow in that repo can read it. Move it to an environment secret if the consumer and build live in one repo and the build workflow should not be able to read the release repo.
- **Branch protection carries the security.** The org-wide OIDC mapping trusts every workflow in every `tomjfrog` repo, as an admin user. Any repo in the org can obtain an admin token for `tomjpd2`, so this is acceptable only for a lab instance. Later, narrow it to this repo and `refs/heads/main`, and protect `main`, `.github/workflows/` and `infra/`.
- **Nothing about the image is proven beyond provenance.** There is no scan, SBOM or conformance evidence, and no check on vulnerabilities found after release.
- **A tag re-run** under the same `run_number` can push a different digest under the same dev tag. The digest comparison catches this at release time, but evidence from the first attempt would point at the old digest. Use a new run, not a re-run.

## Later phases (not part of this POC)

Specified in v4 of this document (see git history), parked:

- **More evidence and gates:** SBOM, vulnerability scan result, conformance tests, base image lineage, a QA stage with a runner smoke test and a release approval, signed with JFrog-managed keys; a `check-evidence` evaluator driven by a versioned policy file.
- **Scenario 1:** a custom workflow gate with `jf rt docker-promote --copy=true` and a promotion record, compared side by side with AppTrust.
- **Lockdown and tests:** the full release-repo lockdown with its permission matrix, token rotation, a scheduled audit of every release repo, `mode: full` consumer checks, and the full negative-test matrix (wrong signer, wrong digest, moved tag, rollback, injected image, gate bypass).
- **Phase 2, Edge delivery** for self-hosted runners: Edge smart remote (expected to lose evidence), Distribution of the Application Version to an Edge (`jf at version-distribute`; expected to carry it), and optional repository federation. Includes the revocation and cached-copy questions. Expected behavior, to be verified on `tomjpd2`: evidence does not come through smart remotes, does come through distribution of application versions and through repository federation between Enterprise+ platforms; AppTrust Federation is planned for early 2027; Edge nodes are not part of Platform Federation.
- **Self-hosted runners and ARC,** with Kubernetes admission control as an enforcement point the workflow author cannot skip; replacing static puller tokens with a credential helper.
- **Multi-arch images** (the evidence subject becomes `list.manifest.json`), key custody in a KMS or HSM, and Xray-driven rebuilds.

Review findings from v4 to carry into any later phase: scenario 1's membership check is trivially true unless it also requires a promotion record for the digest; `jf docker scan` fails the build before a failed-scan evidence record exists; `jf at version-rollback` takes a required `<from-stage>` argument; the wrong-signer test needs its own signing path with no access to production keys; and negative-test builds need their own tag and version scheme because AppTrust versions are permanent.

## Proposed repo layout

Workflows must live at the root `.github/workflows/` of a repo, so the POC needs its own repo, `tomjfrog/runner-image-evidence-poc`.

```
runner-image-evidence-poc/
  .github/workflows/
    build-builder-image.yml
    release-builder-image.yml
    verify-builder-image.yml        # reusable, workflow_call
    consume-builder-image.yml
  images/builder-image/
    Dockerfile
  README.md
  scripts/
    verify-release.sh               # the three checks in section 3
    wait-for-evidence.sh            # poll used by the release workflow
  infra/
    setup.sh                        # idempotent: project, repos, stages, app, rule, policy, puller (supports --dry-run)
    check-oidc.sh                   # read-only: confirms the existing OIDC integration and org-wide mapping
  docs/
    spec/design.md
    spikes/                         # Step 0 notes and captured JSON
```

## Build order

1. **Step 0.** Run `infra/setup.sh` (or its parts by hand) and checks A to G.
2. **Step 1.** Dockerfile and `build-builder-image.yml`: image, attestation, Application Version in `DEV`.
3. **Step 2.** Gate and `release-builder-image.yml`.
4. **Step 3.** `verify-builder-image.yml` and `consume-builder-image.yml`.
5. **Step 4.** The two negative checks and a short write-up in `docs/poc-report.md`.

## Open items

1. **Instance URL.** Confirm `https://tomjpd2.jfrog.io`, or give the actual hostname.
2. **Admin for setup.** Who runs `infra/setup.sh` with platform admin rights on `tomjpd2`, and who has admin on the `tomjfrog/runner-image-evidence-poc` repo to set its variables, secrets and the `release` environment. No org admin or OIDC setup is needed, because the existing integration is reused.
3. **AppTrust on `tomjpd2`.** Confirm it is enabled for the POC (check B also tests this).
4. **Repo visibility.** `tomjfrog/runner-image-evidence-poc` is public. Public repos use the public Sigstore instance, so the signing record for each attestation is publicly visible. Confirm that is acceptable.
