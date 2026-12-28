package cmd

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/alessio/shellescape"
	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/image"
	"github.com/docker/docker/api/types/mount"
	"github.com/docker/docker/api/types/volume"
	"github.com/docker/docker/client"
	"github.com/docker/docker/pkg/archive"
	"github.com/docker/go-connections/nat"
	"github.com/sirupsen/logrus"
	"github.com/spf13/cobra"
	containers2 "kubevirt.io/kubevirtci/cluster-provision/gocli/containers"

	"kubevirt.io/kubevirtci/cluster-provision/gocli/cmd/utils"
	"kubevirt.io/kubevirtci/cluster-provision/gocli/docker"
	"kubevirt.io/kubevirtci/cluster-provision/gocli/pkg/libssh"
)

// NewProvisionCommand provision given cluster
func NewProvisionCommand() *cobra.Command {

	provision := &cobra.Command{
		Use:   "provision",
		Short: "provision starts a given cluster",
		RunE:  provisionCluster,
		Args:  cobra.ExactArgs(1),
	}
	provision.Flags().StringP("memory", "m", "3096M", "amount of ram per node")
	provision.Flags().UintP("cpu", "c", 2, "number of cpu cores per node")
	provision.Flags().String("qemu-args", "", "additional qemu args to pass through to the nodes")
	provision.Flags().Bool("random-ports", false, "expose all ports on random localhost ports")
	provision.Flags().Bool("slim", false, "create slim provider (uncached images)")
	provision.Flags().Uint("vnc-port", 0, "port on localhost for vnc")
	provision.Flags().Uint("ssh-port", 0, "port on localhost for ssh server")
	provision.Flags().String("container-suffix", "", "use additional suffix for the provisioned container image")
	provision.Flags().String("phases", "linux,k8s", "phases to run, possible values: linux,k8s linux k8s")
	provision.Flags().StringArray("additional-persistent-kernel-arguments", []string{}, "additional persistent kernel arguments applied after provision")
	provision.Flags().String("image-repo", "quay.io/kubevirtci", "the registry to publish the images to")

	return provision
}

func provisionCluster(cmd *cobra.Command, args []string) (retErr error) {
	var base string
	sshUser := libssh.GetSSHUser()
	packagePath := args[0]
	centosVersion := os.Getenv("PROVISION_CENTOS_VERSION")
	if centosVersion == "" {
		baseBytes, err := os.ReadFile(filepath.Join(packagePath, "base"))
		if err != nil {
			return fmt.Errorf("reading base file for provider %q: %w", packagePath, err)
		}
		baseName := strings.TrimSpace(string(baseBytes))
		centosVersion = strings.TrimPrefix(baseName, "centos")
	}
	imageRepo, err := cmd.Flags().GetString("image-repo")
	if err != nil {
		return err
	}

	centosScriptsPath := filepath.Join(packagePath, "..", "..", fmt.Sprintf("centos%s", centosVersion), "scripts")

	versionBytes, err := os.ReadFile(filepath.Join(packagePath, "version"))
	if err != nil {
		return err
	}
	version := strings.TrimSpace(string(versionBytes))

	phases, err := cmd.Flags().GetString("phases")
	if err != nil {
		return err
	}

	if strings.Contains(phases, "linux") {
		base = fmt.Sprintf("%s/centos%s", imageRepo, centosVersion)
	} else {
		k8sPath := fmt.Sprintf("%s/../", packagePath)
		// Select base-image file based on PROVISION_CENTOS_VERSION
		baseImageFile := "base-image"
		if centosVersion == "10" {
			baseImageFile = "base-image-centos10"
		}
		baseImageBytes, err := os.ReadFile(filepath.Join(k8sPath, baseImageFile))
		if err != nil {
			return err
		}
		base = strings.TrimSpace(string(baseImageBytes))
	}

	containerSuffix, err := cmd.Flags().GetString("container-suffix")
	if err != nil {
		return err
	}
	name := filepath.Base(packagePath)
	if len(containerSuffix) > 0 {
		name = fmt.Sprintf("%s-%s", name, containerSuffix)
	}
	prefix := fmt.Sprintf("k8s-%s-provision", name)
	target := fmt.Sprintf("%s/k8s-%s", imageRepo, name)
	scripts := filepath.Join(packagePath)

	if phases == "linux" {
		target = base + "-base"
	}

	memory, err := cmd.Flags().GetString("memory")
	if err != nil {
		return err
	}

	randomPorts, err := cmd.Flags().GetBool("random-ports")
	if err != nil {
		return err
	}

	slim, err := cmd.Flags().GetBool("slim")
	if err != nil {
		return err
	}

	portMap := nat.PortMap{}

	if err := utils.AppendTCPIfExplicit(portMap, utils.PortSSH, cmd.Flags(), "ssh-port"); err != nil {
		return err
	}
	if err := utils.AppendTCPIfExplicit(portMap, utils.PortVNC, cmd.Flags(), "vnc-port"); err != nil {
		return err
	}

	qemuArgs, err := cmd.Flags().GetString("qemu-args")
	if err != nil {
		return err
	}

	cpu, err := cmd.Flags().GetUint("cpu")
	if err != nil {
		return err
	}

	cli, err := client.NewClientWithOpts(client.FromEnv)
	if err != nil {
		return err
	}
	ctx := context.Background()

	stop := make(chan error, 10)
	containers, volumes, done := docker.NewCleanupHandler(cli, stop, cmd.OutOrStderr(), true)

	defer func() {
		stop <- retErr
		if err := <-done; err != nil {
			logrus.WithError(err).Warning("cluster cleanup failed")
		}
	}()

	go func() {
		interrupt := make(chan os.Signal, 1)
		signal.Notify(interrupt, os.Interrupt)
		<-interrupt
		stop <- fmt.Errorf("interrupt received, clean up")
	}()

	// Pull the base image
	err = docker.ImagePull(cli, ctx, base, image.PullOptions{})
	if err != nil {
		panic(err)
	}

	// Start dnsmasq
	dnsmasq, err := containers2.DNSMasq(cli, ctx, &containers2.DNSMasqOptions{
		ClusterImage:       base,
		SecondaryNicsCount: 0,
		RandomPorts:        randomPorts,
		PortMap:            portMap,
		Prefix:             prefix,
		NodeCount:          1,
	})
	if err != nil {
		return err
	}
	containers <- dnsmasq.ID

	err = copyDirectory(ctx, cli, dnsmasq.ID, centosScriptsPath, "/")
	if err != nil {
		return fmt.Errorf("failed copying centos scripts into dnsmasq container: %v", err)
	}
	if err := cli.ContainerStart(ctx, dnsmasq.ID, container.StartOptions{}); err != nil {
		return err
	}

	nodeName := nodeNameFromIndex(1)
	nodeNum := fmt.Sprintf("%02d", 1)

	vol, err := cli.VolumeCreate(ctx, volume.CreateOptions{
		Name: fmt.Sprintf("%s-%s", prefix, nodeName),
	})
	if err != nil {
		return err
	}
	volumes <- vol.Name
	registryVol, err := cli.VolumeCreate(ctx, volume.CreateOptions{
		Name: fmt.Sprintf("%s-%s", prefix, "registry"),
	})
	if err != nil {
		return err
	}

	if len(qemuArgs) > 0 {
		qemuArgs = "--qemu-args " + qemuArgs
	}
	node, err := cli.ContainerCreate(ctx, &container.Config{
		Image: base,
		Env: append([]string{
			fmt.Sprintf("NODE_NUM=%s", nodeNum),
		}, utils.ForwardEnv("PROW_JOB_ID", "CI")...),
		Volumes: map[string]struct{}{
			"/var/run/disk":     {},
			"/var/lib/registry": {},
		},
		Cmd: []string{"/bin/bash", "-c", fmt.Sprintf("/vm.sh --memory %s --cpu %s %s", memory, strconv.Itoa(int(cpu)), qemuArgs)},
	}, &container.HostConfig{
		Mounts: []mount.Mount{
			{
				Type:   "volume",
				Source: vol.Name,
				Target: "/var/run/disk",
			},
			{
				Type:   "volume",
				Source: registryVol.Name,
				Target: "/var/lib/registry",
			},
		},
		Privileged:  true,
		NetworkMode: container.NetworkMode("container:" + dnsmasq.ID),
	}, nil, nil, nodeContainer(prefix, nodeName))
	if err != nil {
		return err
	}
	containers <- node.ID

	err = copyDirectory(ctx, cli, node.ID, centosScriptsPath, "/")
	if err != nil {
		return fmt.Errorf("failed copying centos scripts into node container: %v", err)
	}
	if err := cli.ContainerStart(ctx, node.ID, container.StartOptions{}); err != nil {
		return err
	}

	// copy provider scripts
	err = copyDirectory(ctx, cli, node.ID, scripts, "/scripts")
	if err != nil {
		return err
	}

	// Wait for ssh.sh script to exist
	logrus.Info("Wait for ssh.sh script to exist")
	err = _cmd(cli, nodeContainer(prefix, nodeName), "while [ ! -f /ssh_ready ] ; do sleep 1; done", "checking for ssh.sh script")
	if err != nil {
		return err
	}

	err = waitForVMToBeUp(cli, prefix, nodeName)
	if err != nil {
		return err
	}

	envVars := fmt.Sprintf("version=%s slim=%t", version, slim)
	if strings.Contains(phases, "linux") {
		err = performPhase(cli, nodeContainer(prefix, nodeName), "/scripts/provision.sh", envVars)
		if err != nil {
			return err
		}
	}
	if strings.Contains(phases, "k8s") {
		// copy provider scripts
		err = copyDirectory(ctx, cli, node.ID, scripts, "/scripts")
		if err != nil {
			return err
		}
		err = _cmd(cli, nodeContainer(prefix, nodeName), fmt.Sprintf("if [ -f /scripts/extra-pre-pull-images ]; then scp -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -i vagrant.key -P 22 /scripts/extra-pre-pull-images %s@192.168.66.101:/tmp/extra-pre-pull-images; fi", sshUser), "copying /scripts/extra-pre-pull-images if existing")
		if err != nil {
			return err
		}
		err = _cmd(cli, nodeContainer(prefix, nodeName), fmt.Sprintf("if [ -f /scripts/pre-pull-images ]; then scp -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -i vagrant.key -P 22 /scripts/pre-pull-images %s@192.168.66.101:/tmp/pre-pull-images; fi", sshUser), "copying /scripts/pre-pull-images if existing")
		if err != nil {
			return err
		}

		err = _cmd(cli, nodeContainer(prefix, nodeName), fmt.Sprintf("ssh -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -i vagrant.key %s@192.168.66.101 'mkdir -p /tmp/ceph /tmp/cnao /tmp/nfs-csi /tmp/nodeports /tmp/prometheus /tmp/whereabouts /tmp/kwok'", sshUser), "Create required manifest directories before copy")
		if err != nil {
			return err
		}
		// Copy manifests to the VM
		err = _cmd(cli, nodeContainer(prefix, nodeName), fmt.Sprintf("scp -r -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -i vagrant.key -P 22 /scripts/manifests/* %s@192.168.66.101:/tmp", sshUser), "copying manifests to the VM")
		if err != nil {
			return err
		}

		err = performPhase(cli, nodeContainer(prefix, nodeName), "/scripts/k8s_provision.sh", envVars)
		if err != nil {
			return err
		}
	}

	// Remove the ~4 GiB libguestfs appliance cache left by vm.sh; the commit
	// below would otherwise capture it, duplicating the base image's copy.
	err = _cmd(cli, nodeContainer(prefix, nodeName), "rm -rf /var/tmp/.guestfs-* /tmp/.guestfs-*", "removing libguestfs appliance cache")
	if err != nil {
		return err
	}

	err = _cmd(cli, nodeContainer(prefix, nodeName), "rm /ssh_ready", "removing the ssh_ready mark")
	if err != nil {
		return err
	}

	err = _cmd(cli, nodeContainer(prefix, nodeName), "ssh.sh sudo systemd-run --on-active=10s --unit=delayed-shutdown shutdown -h now", "shutting down the node")
	if err != nil {
		return err
	}

	err = _cmd(cli, nodeContainer(prefix, nodeName), "rm /usr/local/bin/ssh.sh", "removing the ssh.sh script")
	if err != nil {
		return err
	}

	logrus.Info("waiting for the node to stop")
	waitCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	okChan, errChan := cli.ContainerWait(waitCtx, nodeContainer(prefix, nodeName), container.WaitConditionNotRunning)
	select {
	case <-okChan:
		logrus.Info("node stopped successfully")
	case err := <-errChan:
		if err != nil {
			return fmt.Errorf("error: waiting for the node to stop failed: %v", err)
		}
	case <-waitCtx.Done():
		return fmt.Errorf("error: timeout waiting for node to stop")
	}

	logrus.Info("preparing additional persistent kernel arguments after initial provision")
	additionalKernelArguments, err := cmd.Flags().GetStringArray("additional-persistent-kernel-arguments")
	if err != nil {
		return err
	}

	dir, err := os.MkdirTemp("", "gocli")
	if err != nil {
		return fmt.Errorf("failed creating a temporary directory: %v", err)
	}
	defer func() { _ = os.RemoveAll(dir) }()
	if err := os.WriteFile(filepath.Join(dir, "additional.kernel.args"), []byte(shellescape.QuoteCommand(additionalKernelArguments)), 0666); err != nil {
		return fmt.Errorf("failed creating additional.kernel.args file: %v", err)
	}
	if err := copyDirectory(ctx, cli, node.ID, dir, "/"); err != nil {
		return fmt.Errorf("failed copying additional kernel arguments into the container: %v", err)
	}

	logrus.Infof("Commiting the node as %s", target)
	_, err = cli.ContainerCommit(ctx, node.ID, container.CommitOptions{
		Reference: target,
		Comment:   "PROVISION SUCCEEDED",
		Author:    "gocli",
		Changes:   nil,
		Pause:     false,
		Config:    nil,
	})
	if err != nil {
		return fmt.Errorf("commiting the node failed: %v", err)
	}

	return nil
}

func copyDirectory(ctx context.Context, cli *client.Client, containerID string, sourceDirectory string, targetDirectory string) error {
	srcInfo, err := archive.CopyInfoSourcePath(sourceDirectory, false)
	if err != nil {
		return err
	}

	srcArchive, err := archive.TarResource(srcInfo)
	if err != nil {
		return err
	}
	defer func() { _ = srcArchive.Close() }()

	dstInfo := archive.CopyInfo{Path: targetDirectory}

	dstDir, preparedArchive, err := archive.PrepareArchiveCopy(srcArchive, srcInfo, dstInfo)
	if err != nil {
		return err
	}
	defer func() { _ = preparedArchive.Close() }()

	err = cli.CopyToContainer(ctx, containerID, dstDir, preparedArchive, container.CopyToContainerOptions{AllowOverwriteDirWithFile: false})
	if err != nil {
		return err
	}
	return nil
}

func _cmd(cli *client.Client, container string, cmd string, description string) error {
	logrus.Info(description)
	success, err := docker.Exec(cli, container, []string{"/bin/bash", "-c", cmd}, os.Stdout)
	if err != nil {
		return fmt.Errorf("%s failed: %v", description, err)
	} else if !success {
		return fmt.Errorf("%s failed", cmd)
	}
	return nil
}

func performPhase(cli *client.Client, container string, script string, envVars string) error {
	err := _cmd(cli, container, fmt.Sprintf("test -f %s", script), "checking provision scripts")
	if err != nil {
		return err
	}

	return _cmd(cli, container,
		fmt.Sprintf("ssh.sh sudo %s /bin/bash < %s", envVars, script),
		fmt.Sprintf("provisioning the node (%s)", script))
}
