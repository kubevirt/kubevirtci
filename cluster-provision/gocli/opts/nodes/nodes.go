package nodes

import (
	"fmt"
	"os"
	"regexp"
	"runtime"
	"strings"

	"github.com/Masterminds/semver/v3"
	"github.com/sirupsen/logrus"

	"kubevirt.io/kubevirtci/cluster-provision/gocli/opts/extranics"
	"kubevirt.io/kubevirtci/cluster-provision/gocli/pkg/libssh"
)

const (
	kubevirtProviderEnv = "KUBEVIRT_PROVIDER"
)

var versionRegex = regexp.MustCompile(`.*([0-9]+\.[0-9]+)`)

type nodesProvisioner struct {
	k8sVersion            string
	sshClient             libssh.Client
	singleStack           bool
	version               *semver.Version
	extraNICsConfig       extranics.Config
	topologyManagerPolicy string
	reservedSystemCPUs    string
}

func NewNodesProvisioner(k8sVersion string, sc libssh.Client, singleStack bool, extraNICsConfig extranics.Config, topologyManagerPolicy, reservedSystemCPUs string) *nodesProvisioner {
	submatches := versionRegex.FindStringSubmatch(k8sVersion)
	if len(submatches) != 2 {
		logrus.Infof("not a parseable semver contained in %q. Trying the %q environment variable", k8sVersion, kubevirtProviderEnv)
		kubevirtProvider, defined := os.LookupEnv(kubevirtProviderEnv)
		if !defined {
			logrus.Fatalf("not a parseable semver contained in %q and %q is not defined", k8sVersion, kubevirtProviderEnv)
		}
		submatches = versionRegex.FindStringSubmatch(kubevirtProvider)
		if len(submatches) != 2 {
			logrus.Fatalf("not a parseable semver contained in the %q environment variable", kubevirtProviderEnv)
		}
	}
	version, err := semver.NewVersion("v" + submatches[1])
	if err != nil {
		logrus.Fatalf("not a parseable semver contained in %q", k8sVersion)
	}
	return &nodesProvisioner{
		sshClient:             sc,
		singleStack:           singleStack,
		k8sVersion:            k8sVersion,
		version:               version,
		extraNICsConfig:       extraNICsConfig,
		topologyManagerPolicy: topologyManagerPolicy,
		reservedSystemCPUs:    reservedSystemCPUs,
	}
}

func (n *nodesProvisioner) Exec() error {
	var (
		nodeIP         = ""
		controlPlaneIP = "192.168.66.101"
	)

	if n.singleStack {
		controlPlaneIP = "[fd00::101]"
		nodeIP = "--node-ip=::"
	}

	kubeletCpuManagerArgs := " --cpu-manager-policy=static --kube-reserved=cpu=500m --system-reserved=cpu=500m"
	kubeletTopologyManagerArgs := ""
	kubeletReservedSystemCPUsArgs := ""
	if runtime.GOARCH == "s390x" {
		// CPU Manager and related features are not yet supported on s390x.
		kubeletCpuManagerArgs = ""
	} else {
		if n.topologyManagerPolicy != "" {
			kubeletTopologyManagerArgs = " --topology-manager-policy=" + n.topologyManagerPolicy
		}
		if n.reservedSystemCPUs != "" {
			kubeletReservedSystemCPUsArgs = " --reserved-cpus=" + n.reservedSystemCPUs
		}
	}
	cmds := []string{
		"source /var/lib/kubevirtci/shared_vars.sh",
		`timeout=30; interval=5; while ! hostnamectl | grep Transient; do echo "Waiting for dhclient to set the hostname from dnsmasq"; sleep $interval; timeout=$((timeout - interval)); [ $timeout -le 0 ] && exit 1; done`,
		`echo "KUBELET_EXTRA_ARGS=--cgroup-driver=systemd --runtime-cgroups=/systemd/system.slice --kubelet-cgroups=/systemd/system.slice --fail-swap-on=false ` + nodeIP + " " + n.featureGatesFlag() + kubeletCpuManagerArgs + kubeletTopologyManagerArgs + kubeletReservedSystemCPUsArgs + `" | tee /etc/sysconfig/kubelet > /dev/null`,
		"systemctl daemon-reload &&  service kubelet restart",
		"swapoff -a",
	}

	if !n.extraNICsConfig.Empty() {
		script, err := extranics.Script(n.extraNICsConfig)
		if err != nil {
			return err
		}
		cmds = append(cmds, script)
	}

	cmds = append(cmds,
		"until ip address show dev eth0 | grep global | grep inet6; do sleep 1; done",
		`timeout=60; interval=5; while ! systemctl status crio | grep -w "active"; do echo "Waiting for cri-o service to be ready"; sleep $interval; timeout=$((timeout - interval)); if [[ $timeout -le 0 ]]; then exit 1; fi; done`,
		"kubeadm join --token abcdef.1234567890123456 "+controlPlaneIP+":6443 --ignore-preflight-errors=all --discovery-token-unsafe-skip-ca-verification=true",
		"mkdir -p /var/lib/rook",
		"chcon -t container_file_t /var/lib/rook",
	)

	for _, cmd := range cmds {
		err := n.sshClient.Command(cmd)
		if err != nil {
			return fmt.Errorf("error executing %s: %s", cmd, err)
		}
	}
	return nil
}

func (n *nodesProvisioner) featureGatesFlag() string {
	featureGates := make(map[string]bool)

	// NodeSwap FG has been removed in k8s-v1.38.0-beta.0
	// - https://github.com/kubernetes/kubernetes/pull/143587
	v138beta, _ := semver.NewVersion("v1.38.0-beta.0")

	if (n.version.LessThan(v138beta)) {
		featureGates["NodeSwap"] = true
	}

	if len(featureGates) == 0 {
		return ""
	}

	// Convert FG map to "key=value" array
	flags := make([]string, 0, len(featureGates))
	for k, v := range featureGates {
		flags = append(flags, fmt.Sprintf("%s=%t", k, v))
	}

	return "--feature-gates=" + strings.Join(flags, ",")
}
