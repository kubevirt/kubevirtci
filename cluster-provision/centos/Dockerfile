FROM quay.io/centos/centos:stream9 AS base

ARG BUILDARCH=x86_64

RUN dnf -y install epel-release

RUN dnf -y install \
  --setopt=install_weak_deps='false' \
  --setopt=tsflags='nodocs' \
  bind-utils \
  dnsmasq \
  guestfs-tools \
  jq \
  iproute \
  iptables \
  iputils \
  openssh-clients \
  qemu-kvm-core \
  screen \
  socat \
  tcpdump \
  $(case "${BUILDARCH}" in \
      s390x) echo s390utils-core;; \
    esac \
  ) && \
  dnf clean all

FROM base AS imagedownload

ARG BUILDARCH
ARG CENTOS_BUILD
ARG CENTOS_VERSION

WORKDIR /

RUN set -eu -o pipefail; \
  echo "[INFO] CentOS Stream ${CENTOS_VERSION} Build ${CENTOS_BUILD}" >&2; \
  case "${BUILDARCH}" in \
    amd64) CENTOS_ARCH='x86_64';; \
    arm64) CENTOS_ARCH='aarch64';; \
    *)     CENTOS_ARCH=${BUILDARCH};; \
  esac; \
  image=CentOS-Stream-GenericCloud-${CENTOS_VERSION}-${CENTOS_BUILD}.${CENTOS_ARCH}.qcow2; \
  curl https://cloud.centos.org/centos/"${CENTOS_VERSION}-stream/${BUILDARCH}/images/${image}" \
    -sSLR -o box.qcow2 --fail-with-body --progress-meter --retry 2; \
  # Access virtual machine disk images directly by using LIBGUESTFS_BACKEND=direct, instead of libvirt
  LIBGUESTFS_BACKEND='direct' virt-get-kernel --add='box.qcow2' --output='/'

FROM base AS nodecontainer

ARG BUILDARCH

WORKDIR /

COPY --chmod=600 vagrant.key /vagrant.key

ARG DOCKERIZE_VERSION=v0.16.0

RUN set -eu -o pipefail; \
  case "${BUILDARCH}" in \
    aarch64) DOCKERIZE_ARCH='arm64';; \
    x86_64)  DOCKERIZE_ARCH='amd64';; \
    *)       DOCKERIZE_ARCH=${BUILDARCH};; \
  esac; \
  release=dockerize-linux-${DOCKERIZE_ARCH}-${DOCKERIZE_VERSION}.tar.gz; \
  tarball=dockerize-${DOCKERIZE_VERSION}.tar.gz; \
  curl https://github.com/jwilder/dockerize/releases/download/"${DOCKERIZE_VERSION}/${release}" \
    -sSLR -o "${tarball}" --fail-with-body --progress-bar --retry 2; \
  tar -xf "${tarball}" dockerize; rm "${tarball}"; chmod +x dockerize; \
  mv -v dockerize /usr/local/bin/

COPY --from=imagedownload /box.qcow2 box.qcow2
COPY --from=imagedownload /vmlinuz-* /vmlinuz
COPY --from=imagedownload /initramfs-* /initrd.img

COPY scripts/* /
