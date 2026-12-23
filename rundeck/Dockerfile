# Rundeck (Community) に、このリポジトリの実行に要るもの (oc / helm / ansible / aws / jq / git など) を足したイメージ。
# 注意: ocpdeploy.sh setup (platform ステージ) は podman でロールを動かすため、このコンテナの中では動かない。
#       Rundeck から動かすのは、operators / disk / monitoring などのステージと、Playbook。
FROM rundeck/rundeck:6.4.1
USER root
ARG OC_URL=https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/openshift-client-linux.tar.gz
ARG HELM_VERSION=3.21.0
RUN apt-get update \
 && apt-get install -y --no-install-recommends bash curl jq git python3 python3-pip openssh-client ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && pip3 install --no-cache-dir ansible-core awscli pyyaml \
 && curl -fsSL "$OC_URL" | tar -xz -C /usr/local/bin oc kubectl \
 && curl -fsSL "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz" | tar -xz -C /tmp \
 && mv /tmp/linux-amd64/helm /usr/local/bin/helm && rm -rf /tmp/linux-amd64
# /repo は、ホストのユーザーの持ち物。git が、所有者の違いで、断らないようにする
RUN git config --system --add safe.directory '*'
USER rundeck
