# GitHub Actions execution environments: how a customer supplies VM or OCI images

Status: research note, written 2026-12-03 from the GitHub docs linked below. Re-check the linked pages before relying on plan, policy or availability details, because GitHub changes them.

Scope: github.com (commercial), not GitHub Enterprise Server.

## Summary

A job runs in one of four kinds of environment. Two are run by GitHub and two are run by the customer.

| Route | What the customer supplies | Who runs the host | What can be pinned for verification |
| --- | --- | --- | --- |
| 1. Container job | An OCI image, set in `jobs.<job_id>.container.image` | GitHub (a Linux VM) or the customer (a self-hosted Linux runner with Docker) | Image digest |
| 2. Custom larger-runner image | A VM image built by a GitHub `snapshot:` job | GitHub | Image name and version. The docs describe no digest |
| 3. Self-hosted VM | A full VM image the customer builds and registers | Customer | Whatever the customer builds and records |
| 4. ARC runner pod | An OCI image for the runner pod, used by Actions Runner Controller on Kubernetes | Customer (Kubernetes) | Image digest |

## 1. Container job (OCI image as the job environment)

- You set `jobs.<job_id>.container.image`. The image can come from any registry. `container.credentials` supplies the registry login, with the same values you would give `docker login` ([Running jobs in a container](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/run-jobs-in-a-container); [workflow syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax)).
- The host is still the runner VM. You control the userland only, not the kernel or the VM.
- Works on GitHub-hosted Linux runners (for example `ubuntu-latest`) and on self-hosted Linux runners with Docker.
- `container.options` cannot include `--network` or `--entrypoint`.
- The image can be pinned by digest (`image: registry/name@sha256:...`).
- The docs say Docker Hub rate limits apply to self-hosted runners, not to GitHub-hosted runners.

## 2. Custom VM images for GitHub-hosted larger runners

Larger runners are GitHub-hosted VMs with more CPU, RAM and disk. Custom images are available only on Linux and Windows larger runners, and only on the GitHub Team and Enterprise Cloud plans ([Larger runners](https://docs.github.com/en/actions/concepts/runners/larger-runners); [GitHub-hosted runners](https://docs.github.com/en/actions/concepts/runners/github-hosted-runners)).

Prerequisites:

- Custom images are enabled in the organization or enterprise Actions policy. Enterprise owners set access and retention there.
- The user needs the owner or `CI/CD Admin` role, or a custom role with the organization custom-image permissions ([Using custom images](https://docs.github.com/en/actions/how-tos/manage-runners/larger-runners/use-custom-images)).

Steps:

1. **Create an image-generation runner.** Pick a platform (Linux x64, Linux ARM64 or Windows x64). Pick a base image: a GitHub-owned image, a clean OS, or an existing custom image. Tick "Enable this runner to generate custom images". Put it in a dedicated runner group.
2. **Generate the image.** Set `runs-on` to that runner and add the `snapshot` key to a job. It takes a name (`snapshot: my-image`) or a mapping (`image-name`, optional `version`, optional `if`). The image is created only when the job succeeds. Each successful run adds a version. Generation can take hours. GitHub recommends a weekly scheduled run.
3. **Create a consuming runner.** Choose the Custom tab, pick the image, and choose "Latest" or a pinned version. Pick a size with at least as much storage as the image. Assign a runner group. Then set `runs-on` in the workflow.

Versioning:

- The first generation creates version 1.0.0. Later runs bump the minor version (1.1.0, 1.2.0). A `version: 2.*` mapping creates a new major version if one does not exist. Patch versions are not supported. Wildcards are not supported when creating a runner.
- The latest run is tagged `latest`. Pinned runners do not update automatically. "Latest" runners do.
- Images built from another custom image inherit that base image's expiry clock.

Billing and security (from the same page):

- Jobs are billed at the larger runner's per-minute rate. Image storage is billed separately.
- Use dedicated runner groups for production image generation. Do not allow public repositories to use image-generation runners. Limit write access, because any branch can trigger generation.

What the docs do not describe: a way to upload an arbitrary VM disk or OCI image as a custom image. The documented sources are GitHub-provided images and existing custom images. Confirm with GitHub before relying on an upload path.

## 3. Self-hosted VM images

The customer builds the VM and installs the runner. GitHub's own images are built with Packer HCL2 templates in `actions/runner-images`, for Azure managed images. Those templates are a reference for a customer's own pipeline ([runner-images: create image and Azure resources](https://github.com/actions/runner-images/blob/main/docs/create-image-and-azure-resources.md)).

Registration and autoscaling:

- `./config.sh --url ... --token ... --ephemeral` registers a runner that GitHub removes after one job. The customer then wipes the VM.
- A just-in-time config from the REST API (`./run.sh --jitconfig ...`) does the same job with a single-use config.
- GitHub recommends ephemeral runners for autoscaling. Persistent runners are not recommended for autoscaling, because GitHub may still assign jobs to them while they are shut down.
- Forward runner logs externally when using ephemeral runners.

The customer owns patching, network placement and scaling.

Sources: [Self-hosted runners reference](https://docs.github.com/en/actions/reference/runners/self-hosted-runners); [Security hardening: just-in-time runners](https://docs.github.com/en/actions/reference/security/secure-use).

## 4. ARC runner pods (customer OCI image on Kubernetes)

Actions Runner Controller (ARC) runs runners as Kubernetes pods. The pod image is the customer's OCI image.

- Build the image from the runner binary and the Kubernetes container hooks. GitHub's example Dockerfile is in the concepts page. Set `RUNNER_VERSION` and `RUNNER_CONTAINER_HOOKS_VERSION`. The runner goes in `/home/runner/` and the hooks in `/home/runner/k8s`.
- In the `gha-runner-scale-set` Helm values, set `template.spec.containers` with a container named `runner`. The name must be `runner` or the runner will not connect to GitHub. Set `imagePullSecrets` for a private registry.
- `containerMode.type` is `dind` (default) or `kubernetes`. In `dind` mode, job containers run inside the runner pod. In `kubernetes` mode, the hooks create a separate pod per container job, service or Docker action. That mode needs persistent volumes with a dynamic provisioner.
- The ARC deployment page warns that customizing the runner image may be outside what GitHub Support can assist with, and may behave unexpectedly if configured incorrectly.

Sources: [Deploy runner scale sets](https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/deploy-runner-scale-sets); [ARC concepts](https://docs.github.com/en/actions/concepts/runners/actions-runner-controller); [runner-container-hooks](https://github.com/actions/runner-container-hooks).

## Implications for this POC

The POC (see [design.md](spec/design.md)) uses route 1. The consumer job sets `container.image` to a digest-pinned reference on `ubuntu-latest`, and the verify job checks that digest against the released Application Version.

Route 2 changes the picture:

- The docs describe no digest for a custom image version. The runner selects the image by name and version (`runs-on` plus image selection), not by digest.
- "Latest" auto-updates. A verifier would have to pin a version, and the pin would not be a content digest.
- Evidence and release gates attach to an OCI manifest digest in the spec. A VM image version has no documented equivalent. That is a design change to resolve before using route 2.

## Open questions

1. Can a customer upload an external VM image or disk as a custom image? The docs describe only GitHub-provided and existing custom bases.
2. Does a custom image version expose any content digest, attestation or SBOM that a verifier could check?
3. Which plans and policy settings apply to custom images, beyond the Team and Enterprise Cloud larger-runner requirement?
4. Does `container.image` digest pinning behave the same on larger runners as on standard runners? The docs read for this note did not cover it.

## References

- [GitHub-hosted runners](https://docs.github.com/en/actions/concepts/runners/github-hosted-runners)
- [Larger runners](https://docs.github.com/en/actions/concepts/runners/larger-runners)
- [Using custom images (larger runners)](https://docs.github.com/en/actions/how-tos/manage-runners/larger-runners/use-custom-images)
- [Running jobs in a container](https://docs.github.com/en/actions/how-tos/write-workflows/choose-where-workflows-run/run-jobs-in-a-container)
- [Workflow syntax: `jobs.<job_id>.container`](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax)
- [Self-hosted runners reference](https://docs.github.com/en/actions/reference/runners/self-hosted-runners)
- [Security hardening: just-in-time runners](https://docs.github.com/en/actions/reference/security/secure-use)
- [Deploy runner scale sets with ARC](https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/deploy-runner-scale-sets)
- [Actions Runner Controller concepts](https://docs.github.com/en/actions/concepts/runners/actions-runner-controller)
- [actions/runner-images: create image and Azure resources](https://github.com/actions/runner-images/blob/main/docs/create-image-and-azure-resources.md)
- [actions/runner-container-hooks](https://github.com/actions/runner-container-hooks)
