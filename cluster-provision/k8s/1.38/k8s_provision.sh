#!/bin/bash

# This file is part of the KubeVirt project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Copyright the KubeVirt Authors.

set -eux -o pipefail

KUBEVIRTCI_SHARED_DIR='/var/lib/kubevirtci'
source "${KUBEVIRTCI_SHARED_DIR}"/shared_vars.sh

for image_list in pre-pull-images extra-pre-pull-images; do
  if [[ ! -f /tmp/"${image_list}" ]]; then
    echo "[ERROR] ${image_list} list is missing" >&2
    exit 1
  fi
done

curl()( { set +x; } 2>/dev/null; command curl --fail-with-body --retry 2 -sSL "$@" )

get_k8s_closest_stable_version()
{
  local k8s_version

  k8s_version=${version}
  packages_version=${k8s_version}

  if [[ "${k8s_version}" == *@(alpha|beta|rc)* ]]; then
    k8s_minor_version=$(echo "${k8s_version}" | cut -d. -f2)
    packages_major_version=${k8s_version%%.*}
    packages_minor_version=$((k8s_minor_version - 1))
    packages_version="$(curl "https://dl.k8s.io/release/stable-${packages_major_version}.${packages_minor_version}.txt")"
  fi

  echo "${packages_version#v}"
}

replace_k8s_binaries()
{
  local binary bin_dir release arch

  bin_dir='/usr/bin'
  release="v${version}"
  arch="$(uname -m)"

  case "${arch}" in
    aarch64) arch=arm64;;
    x86_64)  arch=amd64;;
  esac

  for binary in kubeadm kubelet; do
    rm -f $({ set +x; } 2>/dev/null; unset -f "${binary}"; command -v "${binary}")

    curl --output-dir "${bin_dir}" \
      -RO "https://dl.k8s.io/release/${release}/bin/linux/${arch}/${binary}" \

    chmod +x "${bin_dir}/${binary}"
  done
}

pull_container_image_with_retry()
{
  local retry=0
  local max_retries=5
  local retry_after_seconds=3

  until [[ ${retry} -ge ${max_retries} ]]; do
    crictl pull "$@" && break
    retry=$((retry + 1))
    printf 'Retrying %s [%d/%d] in %d(s)\n' >&2 \
      "${FUNCNAME[0]}" "${retry}" "${max_retries}" "${retry_after_seconds}"
    sleep "${retry_after_seconds}"
  done

  if [[ ${retry} -ge ${max_retries} ]]; then
    echo "${FUNCNAME[0]} Failed after ${max_retries} attempts!" >&2
    exit 1
  fi
}

# CRI-O installation and configuration:
# - https://github.com/kubevirt/project-infra/blob/main/hack/mirror-crio.sh
CRIO_VERSION='1.38'
CRIO_CHANNEL='prerelease'
CRIO_REPO="isv_cri-o_${CRIO_CHANNEL}_v${CRIO_VERSION}"
curl -o "/etc/yum.repos.d/${CRIO_REPO}.repo" \
  "https://download.opensuse.org/repositories/isv:/cri-o:/${CRIO_CHANNEL}:/v${CRIO_VERSION}/rpm/isv:cri-o:${CRIO_CHANNEL}:v${CRIO_VERSION}.repo"
# stable versions are installed from the mirror instead of OBS
if [[ "${CRIO_CHANNEL}" == "stable" ]]; then
  sed -e "s|^baseurl=.*|baseurl=https://storage.googleapis.com/kubevirtci-crio-mirror/${CRIO_REPO}|" \
    -i /etc/yum.repos.d/"${CRIO_REPO}".repo
fi

dnf install -y cri-o

cat >/etc/containers/registries.conf.d/kubevirtci.conf <<EOF
unqualified-search-registries = [
  "registry.access.redhat.com",
  "registry.fedoraproject.org",
  "quay.io",
  "docker.io"
]

[[registry]]
location = "registry:5000"
insecure = true
EOF

systemctl enable --now crio

packages_version=$(get_k8s_closest_stable_version)
# Add Kubernetes release repository:
# - https://blog.k8s.io/2023/08/15/pkgs-k8s-io-introduction/
cat >/etc/yum.repos.d/kubernetes.repo <<EOF
[kubernetes]
name=Kubernetes Release
baseurl=https://pkgs.k8s.io/core:/stable:/v${packages_version%.*}/rpm
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/v${packages_version%.*}/rpm/repodata/repomd.xml.key
EOF

# Install Kubernetes CNI.
dnf install --skip-broken --nobest --disableexcludes='kubernetes' -y \
  cri-tools \
  kubectl-"${packages_version}" \
  kubeadm-"${packages_version}" \
  kubelet-"${packages_version}" \
  kubernetes-cni

# In case the version is unstable the package manager recognizes only the closest stable version
# But it's unsafe using older kubeadm version than kubernetes version according to:
# https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/create-cluster-kubeadm/#kubeadm-s-skew-against-the-kubernetes-version
# The reason we install kubeadm using dnf is for the dependencies packages.
if [[ "${version}" != "${packages_version}" ]]; then
   replace_k8s_binaries
fi

kubeadm config images pull --kubernetes-version="${version}"

if [[ "${slim}" == false ]]; then
  # Pre pull all images from the lists
  for image in $(cat /tmp/pre-pull-images /tmp/extra-pre-pull-images); do
    pull_container_image_with_retry "${image}"
  done
fi

mkdir -p /provision

cni_manifest='/provision/cni.yaml'
cni_diff='/tmp/cni.diff'
cni_manifest_ipv6='/provision/cni_ipv6.yaml'
cni_ipv6_diff='/tmp/cni_ipv6.diff'
flannel_manifest='/etc/kubernetes/flannel.yaml'
flannel_diff='/tmp/flannel.diff'
flannel_manifest_ipv6='/etc/kubernetes/flannel_ipv6.yaml'
flannel_ipv6_diff='/tmp/flannel_ipv6.diff'
knp_manifest='/etc/kubernetes/knp.yaml'
knp_diff='/tmp/knp.diff'

cp /tmp/cni.do-not-change.yaml "${cni_manifest}"
mv /tmp/cni.do-not-change.yaml "${cni_manifest_ipv6}"
patch "${cni_manifest}" "${cni_diff}"
patch "${cni_manifest_ipv6}" "${cni_ipv6_diff}"

cp /tmp/flannel.do-not-change.yaml "${flannel_manifest}"
cp /tmp/flannel.do-not-change.yaml "${flannel_manifest_ipv6}"
patch "${flannel_manifest}" "${flannel_diff}"
patch "${flannel_manifest_ipv6}" "${flannel_ipv6_diff}"

cp /tmp/knp.do-not-change.yaml "${knp_manifest}"
patch "${knp_manifest}" "${knp_diff}"

cp /tmp/local-volume.yaml /provision/local-volume.yaml

# Create drop-in config files for kubelet
# https://kubernetes.io/docs/tasks/administer-cluster/kubelet-config-file/#kubelet-conf-d
kubelet_conf_d='/etc/kubernetes/kubelet.conf.d'
mkdir -p -m644 "${kubelet_conf_d}"

# Set our custom initializations to kubelet
kubevirt_kubelet_conf="${kubelet_conf_d}/50-kubevirt.conf"
cat >"${kubevirt_kubelet_conf}" <<EOF
kind: KubeletConfiguration
apiVersion: kubelet.config.k8s.io/v1beta1
cgroupDriver: systemd
failSwapOn: false
kubeletCgroups: /systemd/system.slice
EOF

cat >/etc/sysconfig/kubelet <<EOF
KUBELET_EXTRA_ARGS=--runtime-cgroups=/systemd/system.slice --config-dir=${kubelet_conf_d}
EOF

# Enable userfaultfd for CentOS to support post-copy live migration.
# For more info: https://github.com/openshift/machine-config-operator/pull/3724
echo 'vm.unprivileged_userfaultfd = 1' >/etc/sysctl.d/enable-userfaultfd.conf

# Needed for kubernetes service routing and dns
# https://github.com/kubernetes/kubernetes/issues/33798#issuecomment-250962627
modules=(bridge br_netfilter overlay)

for module in "${modules[@]}"; do
  modprobe "${module}"
  echo "${module}" >>/etc/modules-load.d/k8s.conf
done

cat >/etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables = 1
net.ipv4.ip_forward = 1
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.all.forwarding = 1
net.bridge.bridge-nf-call-ip6tables = 1
EOF
sysctl --system

# Delete conf files created by crio / podman
# so calico will create the interfaces by its own according the right configuration.
# See https://github.com/cri-o/cri-o/issues/2411#issuecomment-540006558
# It should happen before crio start, see https://github.com/cri-o/cri-o/issues/4276
# About podman see https://github.com/kubernetes/kubernetes/issues/107687
rm -f /etc/cni/net.d/*

systemctl daemon-reload
systemctl restart crio
systemctl enable kubelet --now

# configure additional settings for cni plugin
cat >/etc/NetworkManager/conf.d/001-calico.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:cali*;interface-name:tunl*
EOF

# Use dhclient to have expected hostname behaviour
cat >/etc/NetworkManager/conf.d/002-dhclient.conf <<EOF
[main]
dhcp=dhclient
EOF

echo 'net.netfilter.nf_conntrack_max = 1000000' >>/etc/sysctl.conf
sysctl --system

systemctl restart NetworkManager

kubeadm_patches_dir='/provision/kubeadm-patches'
mkdir -p "${kubeadm_patches_dir}"

static_pods=(kube-apiserver kube-controller-manager kube-scheduler etcd)

for pod in "${static_pods[@]}"; do

  cat >"${kubeadm_patches_dir}/${pod}.yaml" <<EOF
spec:
  securityContext:
    seLinuxOptions:
      type: spc_t
EOF

done

cat >"${kubeadm_patches_dir}"/add-security-context-deployment-patch.yaml <<EOF
spec:
  template:
    spec:
      securityContext:
        seLinuxOptions:
          type: spc_t
EOF

# audit log configuration
mkdir /etc/kubernetes/audit

audit_api_version='audit.k8s.io/v1'
cat >/etc/kubernetes/audit/adv-audit.yaml <<EOF
kind: Policy
apiVersion: ${audit_api_version}
rules:
  - level: Request
    users: [kubernetes-admin]
    resources:
      - group: kubevirt.io
        resources:
          - virtualmachines
          - virtualmachineinstances
          - virtualmachineinstancepresets
          - virtualmachineinstancemigrations
          - virtualmachineinstancereplicasets
    omitStages:
      - Panic
      - RequestReceived
      - ResponseStarted
EOF

# PSA configuration
cat >/etc/kubernetes/psa.yaml <<EOF
kind: AdmissionConfiguration
apiVersion: apiserver.config.k8s.io/v1
plugins:
  - name: PodSecurity
    configuration:
      kind: PodSecurityConfiguration
      apiVersion: pod-security.admission.config.k8s.io/v1
      defaults:
        enforce: privileged
        enforce-version: latest
        audit: restricted
        audit-version: latest
        warn: restricted
        warn-version: latest
      exemptions:
        usernames: []
        runtimeClasses: []
        # Hopefuly this will not be needed in future.
        # Add your favorite namespace to be ignored and your operator not broken
        # You also need to modify psa.sh
        namespaces:
          - cluster-network-addons
          - default
          - istio-operator
          - istio-system
          - kube-system
          - monitoring
          - nfs-csi
          - rook-ceph
          - sonobuoy
EOF

kubeadm_raw='/tmp/kubeadm.conf'
kubeadm_raw_ipv6='/tmp/kubeadm_ipv6.conf'
kubeadm_flannel_ipv6_raw='/tmp/kubeadm_flannel_ipv6.conf'
kubeadm_manifest='/etc/kubernetes/kubeadm.conf'
kubeadm_manifest_ipv6='/etc/kubernetes/kubeadm_ipv6.conf'
kubeadm_flannel_ipv6_manifest='/etc/kubernetes/kubeadm_flannel_ipv6.conf'

kubeadm_flannel_raw='/tmp/kubeadm_flannel.conf'
kubeadm_flannel='/etc/kubernetes/kubeadm_flannel.conf'

envsubst <"${kubeadm_raw}" >"${kubeadm_manifest}"
envsubst <"${kubeadm_raw_ipv6}" >"${kubeadm_manifest_ipv6}"

envsubst <"${kubeadm_flannel_raw}" >"${kubeadm_flannel}"
envsubst <"${kubeadm_flannel_ipv6_raw}" >"${kubeadm_flannel_ipv6_manifest}"

until ip address show dev eth0 | grep global | grep inet6; do sleep 1; done

if ! kubeadm init --config="${kubeadm_flannel}" -v5; then
  kubeadm reset --force
  rm -rf /etc/cni/net.d/* /var/lib/cni /var/lib/kubelet
  kubeadm init --config="${kubeadm_flannel}" -v5
fi

kubectl()( { set +x; } 2>/dev/null; command kubectl --kubeconfig='/etc/kubernetes/admin.conf' "$@" )

kubectl patch deployment coredns -n kube-system --patch-file="${kubeadm_patches_dir}/add-security-context-deployment-patch.yaml"
kubectl create -f "${flannel_manifest}"
kubectl create -f "${knp_manifest}"

# Wait at least for 8 pods
while [[ "$(kubectl get pods -n kube-system --no-headers | wc -l)" -lt 8 ]]; do
  echo 'Waiting for at least 8 pods to appear ...' >&2
  kubectl get pods -n kube-system
  sleep 10
done

# Wait until k8s pods are running
while [[ -n "$(kubectl get pods -n kube-system --no-headers | grep -Fv Running)" ]]; do
  echo 'Waiting for k8s pods to enter the Running state ...' >&2
  kubectl get pods -n kube-system | grep -Fv Running || true
  sleep 10
done

# Make sure all containers are ready
columns='NAME:metadata.name,STATUS:status.containerStatuses[*].ready'
while [[ -n "$(kubectl get pods -A --output=custom-columns="${columns}" --no-headers | grep -F false)" ]]; do
  echo "Waiting for all containers to become ready ..."
  kubectl get pods -A --output=custom-columns="${columns}"
  sleep 10
done

kubectl get pods -A

kubeadm reset --force
rm -rf /etc/cni/net.d/* /var/lib/cni /var/lib/kubelet

# Create SR-IOV udev rules
  cat >/etc/udev/rules.d/99-kubevirtci-sriov-net.rules <<EOF
ACTION=="add", SUBSYSTEM=="net", DRIVERS=="igb", NAME="sriov0"
EOF

# Create local-volume directories
for i in {1..10}; do
  mkdir -p /var/local/kubevirt-storage/local-volume/disk${i}
  mkdir -p /mnt/local-storage/local/disk${i}
  echo "/var/local/kubevirt-storage/local-volume/disk${i} /mnt/local-storage/local/disk${i} none defaults,bind 0 0" >>/etc/fstab
done
chmod -R 777 /var/local/kubevirt-storage/local-volume

# Setup selinux permissions to local volume directories.
chcon -R unconfined_u:object_r:svirt_sandbox_file_t:s0 /mnt/local-storage/

# copy kwok manifests
cp -rf /tmp/kwok /opt/

# Create a properly labelled tmp directory for testing
mkdir -p /var/provision/kubevirt.io/tests
chcon -t container_file_t /var/provision/kubevirt.io/tests
echo 'tmpfs /var/provision/kubevirt.io/tests tmpfs rw,context=system_u:object_r:container_file_t:s0 0 1' >>/etc/fstab

# Cleanup the existing NetworkManager profiles so the VM instances will come
# up with the default profiles. (Base VM image includes non default settings)
rm -f /etc/sysconfig/network-scripts/ifcfg-*
nmcli connection add con-name eth0 ifname eth0 type ethernet

# Remove machine-id, allowing unique ID/s for its instances
rm -f /etc/machine-id; touch /etc/machine-id
