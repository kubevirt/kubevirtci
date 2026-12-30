#!/usr/bin/env bash
set -euo pipefail

SCRIPT_PATH=$(dirname "$(realpath "$0")")
KUBEVIRTCI_PATH=${KUBEVIRTCI_PATH:-$(cd "$SCRIPT_PATH/../.." && pwd)}
if [ -z "${KUBEVIRT_PROVIDER:-}" ]; then
    echo 'KUBEVIRT_PROVIDER is not set' >&2
    exit 1
fi

ssh_to_node() {
    "${KUBEVIRTCI_PATH}/ssh.sh" "$@"
}

install_build_deps() {
    local node=$1

    ssh_to_node "$node" "if test -f /lib/modules/\$(uname -r)/build/Makefile && command -v gcc >/dev/null && command -v make >/dev/null && rpm -q elfutils-libelf-devel >/dev/null 2>&1; then exit 0; fi; sudo dnf install -y kernel-devel-\$(uname -r) gcc make elfutils-libelf-devel" || return
    ssh_to_node "$node" "test -f /lib/modules/\$(uname -r)/build/Makefile && command -v make && command -v gcc"
}

copy_module_source() {
    local node=$1
    local encoded

    encoded=$(tar -C "$SCRIPT_PATH" -cz configure_node.sh fake-nvidia-provider | base64 -w0)
    ssh_to_node "$node" "sudo rm -rf /tmp/vgpu-nvidia && sudo mkdir -p /tmp/vgpu-nvidia && printf '%s' '$encoded' | base64 -d | sudo tar xzf - -C /tmp/vgpu-nvidia"
}

if (( $# != 2 )); then
    echo "Usage: $0 {deps|copy|build|load|unload} node" >&2
    exit 2
fi

case "$1" in
    deps) install_build_deps "$2" ;;
    copy) copy_module_source "$2" ;;
    build|load|unload)
        ssh_to_node "$2" "bash /tmp/vgpu-nvidia/configure_node.sh '$1'"
        ;;
    *) echo "Unknown command: $1" >&2; exit 2 ;;
esac
