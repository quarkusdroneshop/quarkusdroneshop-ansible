FROM --platform=linux/amd64 fedora:41

ENV LANG=en_US.UTF-8
ENV LC_ALL=en_US.UTF-8

# Base packages
RUN dnf -y update && \
    dnf install -y \
        glibc-langpack-en \
        bind-utils \
        openssl \
        openssh-clients \
        gawk \
        wget \
        curl \
        python3 \
        python3-pip \
        git \
        bash-completion \
        python3-jmespath \
        tar \
        gzip \
        unzip \
        which \
        findutils \
        ansible-core \
        --setopt=install_weak_deps=False && \
    dnf clean all && \
    rm -rf /var/cache/dnf

# OpenShift CLI install
RUN curl -OL \
    https://raw.githubusercontent.com/nmushino/openshift-4-deployment-notes/master/pre-steps/configure-openshift-packages.sh && \
    chmod +x configure-openshift-packages.sh && \
    bash ./configure-openshift-packages.sh --install

# kubernetes.core
RUN ansible-galaxy collection install kubernetes.core

RUN mkdir -p /opt/workspace && \
    git config --global user.email "demo@quarkus.io" && \
    git config --global user.name "Quarkus"

COPY . /opt/workspace
COPY files/env.variables /root/

WORKDIR /opt/workspace

CMD ["/opt/workspace/files/quickstart.sh"]