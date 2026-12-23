# Semaphore UI に、このリポジトリの実行に要るもの (oc / helm / jq / git など) を足したイメージ。
# 注意: ocpdeploy.sh setup (platform ステージ) は podman でロールを動かすため、このコンテナの中では動かない。
#       Semaphore から動かすのは、operators / disk / monitoring などのステージと、Playbook。
FROM semaphoreui/semaphore:latest
USER root
ARG OC_URL=https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux.tar.gz
ARG HELM_VERSION=3.21.0
RUN apk add --no-cache bash curl jq git python3 py3-pip openssh-client coreutils \
 && curl -fsSL "$OC_URL" | tar -xz -C /usr/local/bin oc kubectl \
 && curl -fsSL "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz" | tar -xz -C /tmp \
 && mv /tmp/linux-amd64/helm /usr/local/bin/helm && rm -rf /tmp/linux-amd64 \
 && (pip install --no-cache-dir --break-system-packages kubernetes jmespath 2>/dev/null || pip install --no-cache-dir kubernetes jmespath) \
 && ansible-galaxy collection install kubernetes.core community.general
USER semaphore
