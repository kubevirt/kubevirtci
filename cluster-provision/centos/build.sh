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

SCRIPT_DIR=$(realpath "$(dirname "${BASH_SOURCE[0]}")")

source "${SCRIPT_DIR}"/../../hack/detect_cri.sh
CRI_BIN=${CRI_BIN:-$(detect_cri)}

if [[ -n "${CENTOS_VERSION-}" ]]; then
  # Remove "centos" prefix if any
  CENTOS_VERSION=${CENTOS_VERSION#centos}
else
  CENTOS_VERSION='10'
fi

BUILDARCH=$(uname -m)
CENTOS_BUILD=$(cat "${SCRIPT_DIR}/version-cs${CENTOS_VERSION}")
IMAGE_REGISTRY='quay.io'
IMAGE_NAMESPACE='kubevirtci'
IMAGE_NAME=${IMAGE_REGISTRY}/${IMAGE_NAMESPACE}/centos${CENTOS_VERSION}

case "${CRI_BIN}" in
  buildah|podman) SQUASH_ARGS=(--squash);;
  *) SQUASH_ARGS=();;
esac

${CRI_BIN} build \
  --build-arg=BUILDARCH="${BUILDARCH}" \
  --build-arg=CENTOS_BUILD="${CENTOS_BUILD}" \
  --build-arg=CENTOS_VERSION="${CENTOS_VERSION}" \
  "${SQUASH_ARGS[@]}" \
  --tag="${IMAGE_NAME}" \
  "$@" "${SCRIPT_DIR}"
