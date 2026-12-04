# jailed-claude: the jail's image. Written by jail.ps1; do not edit, run `jail.ps1 init`.
FROM node:22-bookworm-slim@sha256:be979e5523c76fa4d5ca4ebd3099078f220aa47ec39c48ad5b5df9314debd6eb

ARG CLAUDE_CODE_VERSION=2.1.336
# Docker's apt signing key, as published at https://docs.docker.com/engine/install/debian/
ARG DOCKER_APT_KEY_FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        aggregate ca-certificates curl dnsutils git gnupg iproute2 ipset iptables jq less \
        openssh-client procps python3 python3-venv sudo util-linux \
    && rm -rf /var/lib/apt/lists/*

# Docker CLI only: there is no daemon and no socket in the jail.
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
    && fingerprint="$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.asc \
        | awk -F: '$1 == "fpr" { print $10; exit }')" \
    && if [ "$fingerprint" != "$DOCKER_APT_KEY_FINGERPRINT" ]; then \
        echo "Docker apt key fingerprint is '$fingerprint', expected $DOCKER_APT_KEY_FINGERPRINT" >&2; \
        exit 1; \
    fi \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc]" \
        "https://download.docker.com/linux/debian bookworm stable" \
        > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends docker-ce-cli docker-compose-plugin \
    && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:0.13.12@sha256:9a080616fc96583cc7014041433121eec66b0e00d255a25b4d9ba81397716fbb \
    /uv /uvx /usr/local/bin/

RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && npm cache clean --force

COPY init-firewall.sh verify-jail.sh /usr/local/bin/
COPY allowed-domains.txt /etc/jail/allowed-domains.txt

# Line endings are LF everywhere; a carriage return here means a file was converted.
RUN cr="$(printf '\r')" \
    && if grep -l "$cr" /usr/local/bin/init-firewall.sh /usr/local/bin/verify-jail.sh \
        /etc/jail/allowed-domains.txt; then \
        echo 'The files above contain CR line endings; restore them with LF.' >&2; \
        exit 1; \
    fi \
    && chown root:root /usr/local/bin/init-firewall.sh /usr/local/bin/verify-jail.sh \
        /etc/jail/allowed-domains.txt \
    && chmod 0755 /usr/local/bin/init-firewall.sh /usr/local/bin/verify-jail.sh \
    && chmod 0644 /etc/jail/allowed-domains.txt \
    && echo 'node ALL=(root) NOPASSWD: /usr/local/bin/init-firewall.sh' > /etc/sudoers.d/jail-firewall \
    && chmod 0440 /etc/sudoers.d/jail-firewall \
    && visudo -cf /etc/sudoers.d/jail-firewall

RUN git config --system safe.directory /workspace \
    && install -d -o node -g node /home/node/.claude /commandhistory \
    && { \
        echo "alias yolo='claude --dangerously-skip-permissions'"; \
        echo 'export HISTFILE=/commandhistory/.bash_history'; \
        echo 'export PROMPT_COMMAND="history -a${PROMPT_COMMAND:+; $PROMPT_COMMAND}"'; \
    } >> /etc/bash.bashrc

ENV CLAUDE_CONFIG_DIR=/home/node/.claude \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    DISABLE_AUTOUPDATER=1 \
    GIT_TERMINAL_PROMPT=0 \
    SHELL=/bin/bash

USER node
WORKDIR /workspace
