FROM nvcr.io/nvidia/base/ubuntu:noble-20251013

ARG CLAUDE_VERSION=2.1.291
ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    DISABLE_AUTOUPDATER=1

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl gh python3 iproute2 iptables nftables \
    openssh-sftp-server procps \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSL https://claude.ai/install.sh -o /tmp/install-claude.sh \
    && bash /tmp/install-claude.sh "$CLAUDE_VERSION" \
    && cp -L /root/.local/bin/claude /usr/local/bin/claude \
    && chmod 755 /usr/local/bin/claude \
    && rm -rf /root/.local /root/.claude /tmp/install-claude.sh
RUN groupadd -r supervisor && useradd -r -g supervisor -s /usr/sbin/nologin supervisor \
    && groupadd -r sandbox && useradd -r -g sandbox -d /sandbox -s /bin/bash sandbox \
    && mkdir -p /sandbox /etc/openshell && chown sandbox:sandbox /sandbox

COPY .agents/agents/labeler/bin/*.py /app/.agents/agents/labeler/bin/
COPY .agents/agents/labeler/skills /app/.agents/agents/labeler/skills
COPY .agents/agents/labeler/prompts /app/.agents/agents/labeler/prompts
COPY tasks/scripts/check_maintainer_approval.py tasks/scripts/stale_closure.py /app/tasks/scripts/
COPY .agents/agents/labeler/deploy/policy.yaml /etc/openshell/policy.yaml
RUN chmod -R a+rX /app && chmod -R a-w /app
WORKDIR /sandbox
USER sandbox
ENTRYPOINT ["/bin/bash"]
