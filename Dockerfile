# Project layer on top of the `workspace` image (ghcr.io/twin-digital/workspace), which
# provides the security hardening (no-sudo, the VS Code host-channel scrub, the IPC socket
# reaper), the credential consumer shims (devcred + the git/gh helpers +
# AWS_SHARED_CREDENTIALS_FILE), the keep-alive CMD, and the toolchains (aws-cli, gh, node/nvm,
# python, terraform, gnupg2, yq). Everything below is project-specific: pandoc, Claude Code,
# the tf/aws-get-account-id helpers, ansible, lastpass-cli, the home seed, and the lifecycle scripts.
FROM ghcr.io/twin-digital/workspace:latest

# Pinned tool versions (kept at the top so they're easy to see and bump).
ARG PANDOC_VERSION=3.8.3
ARG PANDOC_SHA256=c224fab89f827d3623380ecb7c1078c163c769c849a14ac27e8d3bfbb914c9b4

USER root

# pandoc
RUN curl -fsSL "https://github.com/jgm/pandoc/releases/download/${PANDOC_VERSION}/pandoc-${PANDOC_VERSION}-linux-amd64.tar.gz" -o /tmp/pandoc.tar.gz \
  && echo "${PANDOC_SHA256}  /tmp/pandoc.tar.gz" | sha256sum -c - \
  && tar xzf /tmp/pandoc.tar.gz --strip-components 1 -C /usr/local/ \
  && rm /tmp/pandoc.tar.gz

# lastpass-cli — secret-fetching tooling (fetch-secret / lpass) for the workspace. Build-time
# install as root: the container runs with no sudo and no-new-privileges, so nothing may
# apt-install at runtime.
RUN apt-get update \
  && apt-get --no-install-recommends -yqq install lastpass-cli \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

# Docker CLI — client only, no daemon. This workspace runs its Docker workloads against an
# external agent-domain engine over SSH (DOCKER_HOST, set in devcontainer.json), so it needs
# the client (plus the Buildx and Compose plugins — both client-side) but not dockerd or a host
# socket. Build-time as root from Docker's apt repo; the container is no-sudo/no-new-privileges.
RUN install -m0755 -d /etc/apt/keyrings \
  && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
  && chmod a+r /etc/apt/keyrings/docker.asc \
  && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo \"${VERSION_CODENAME}\") stable" \
       > /etc/apt/sources.list.d/docker.list \
  && apt-get update \
  && apt-get install -y --no-install-recommends docker-ce-cli docker-buildx-plugin docker-compose-plugin \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

# ansible — installed in an isolated venv
# (the base image's system Python is PEP 668 externally-managed) at /opt/ansible, with its
# console scripts symlinked onto PATH. Collections/roles are still resolved at run time from
# the infra repo (ansible.cfg roles_path + `ansible-galaxy install -r requirements.yml`).
#
# The venv also carries the Python libs that Ansible plugins import in-process — these must
# live in /opt/ansible, not the system Python: requests (community.general.proxmox dynamic
# inventory), boto3/botocore (amazon.aws.aws_ssm secret lookups), proxmoxer (newer proxmox
# inventory plugin).
RUN python3 -m venv /opt/ansible \
  && /opt/ansible/bin/pip install --no-cache-dir ansible boto3 botocore proxmoxer requests \
  && ln -s /opt/ansible/bin/ansible* /usr/local/bin/

# The unprivileged dev account. The username is configurable (--build-arg USERNAME=alice);
# uid/gid are pinned to 1000 and NOT overridable — the credential shelf vends 0600 files
# owned by uid 1000, so the consumer must run as 1000 to read them, and the workspace
# image's nvm dir is chowned to 1000. Renaming the user keeps that uid.
ARG USERNAME=vscode

# Drop the workspace image's pre-made users (uid >= 1000) and any residual sudoers grant
# files, then (re)create USERNAME as a plain, unprivileged account at uid/gid 1000.
RUN getent passwd \
    | awk -F: '($3 >= 1000) && ($1 != "nobody") {print $1}' \
    | xargs -r -n 1 userdel -r \
  && rm -rf /etc/sudoers.d/* \
  && if [ "${USERNAME}" != "root" ]; then \
       groupadd --gid 1000 "${USERNAME}" || true \
       && useradd -s /bin/bash -m -u 1000 -g 1000 "${USERNAME}"; \
     fi

# claude code — installed as the user (to ~/.local). Kept here, ahead of the frequently-
# edited COPY layers below, so a script change doesn't re-run this network install.
USER ${USERNAME}
RUN curl -fsSL https://claude.ai/install.sh | bash

# Node.js 26 beside the image's default Node.js 24, in the image's nvm dir (owned by uid 1000).
ARG NODE_26_VERSION=26.13.1
RUN . /usr/local/share/nvm/nvm.sh \
  && nvm install --no-progress "${NODE_26_VERSION}" \
  && nvm alias default 24 \
  && nvm cache clear
USER root

# ── Our files (edited more often; kept late so changes don't bust the cache above) ───────
COPY home/ /home/${USERNAME}/
# Lifecycle scripts (post-create/post-attach + their .d drop-ins) and gh-token-seed.
COPY scripts/container/ /usr/local/bin/
RUN find /usr/local/bin -type f -exec chmod +x {} \; \
  && chown -R "${USERNAME}:${USERNAME}" /home/${USERNAME}

# Pre-create dirs that get bind-mounted later (else Docker creates them root-owned at start).
USER ${USERNAME}
RUN mkdir -p /home/${USERNAME}/.claude /home/${USERNAME}/.config /home/${USERNAME}/.ssh \
  && chmod 700 /home/${USERNAME}/.ssh
