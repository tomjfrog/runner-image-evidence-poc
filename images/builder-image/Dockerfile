# Simulated builder image for the runner-image evidence POC.
#
# BASE_IMAGE is passed by the build workflow so the base is pulled through the
# Artifactory Docker remote (builderimage-dockerhub-remote), e.g.
#   tomjpd2.jfrog.io/builderimage-dockerhub-remote/ubuntu:24.04
ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}

ARG SOURCE_REPO=unknown
ARG SOURCE_COMMIT=unknown
ARG RUN_URL=unknown

LABEL org.opencontainers.image.title="builder-image" \
      org.opencontainers.image.source="${SOURCE_REPO}" \
      org.opencontainers.image.revision="${SOURCE_COMMIT}" \
      org.opencontainers.image.description="Simulated GitHub Actions builder image (POC)" \
      com.tomjfrog.poc.run-url="${RUN_URL}"

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq \
 && curl -fL https://install-cli.jfrog.io | sh \
 && rm -rf /var/lib/apt/lists/*

# UID 1001 matches the "runner" user on GitHub-hosted runners, so the job
# workspace the runner mounts into a container job is writable.
RUN useradd --uid 1001 --create-home --shell /bin/bash runner
USER runner
WORKDIR /home/runner
