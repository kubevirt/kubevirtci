#!/usr/bin/python3

"""Apply the PF module's requests outside the udev sandbox."""

import logging
import os
from pathlib import Path
import socket
import subprocess
from urllib.parse import urlencode
from urllib.request import urlopen


RESULT = Path("/sys/class/net/sriov0/vf_result")
MAC_HELPER = "/usr/libexec/kubevirtci-program-virtio-vf-mac"
VLAN_URL = "http://192.168.66.2:17401/vlan"


def apply_request(action, arg1, arg2):
    if action == "mac":
        # Leave time for the result before the module's 30-second deadline.
        subprocess.run(
            ["/usr/bin/timeout", "--kill-after=2s", "25s", MAC_HELPER, arg1, arg2],
            check=True,
        )
    elif action == "vlan":
        data = urlencode({"vf": int(arg1), "vlan": int(arg2)}).encode("ascii")
        with urlopen(VLAN_URL, data=data, timeout=5) as response:
            response.read()
    else:
        raise ValueError(f"unsupported VF action: {action}")


def handle_event(payload):
    fields = dict(
        field.split("=", 1)
        for field in payload.decode("utf-8", errors="replace").split("\0")
        if "=" in field
    )
    if fields.get("INTERFACE") != "sriov0" or "KUBEVIRT_CI_VF_SEQ" not in fields:
        return
    sequence = fields["KUBEVIRT_CI_VF_SEQ"]
    status = 1
    try:
        apply_request(
            fields["KUBEVIRT_CI_VF_ACTION"],
            fields["KUBEVIRT_CI_VF_ARG1"],
            fields["KUBEVIRT_CI_VF_ARG2"],
        )
        status = 0
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError):
        logging.exception("VF request %s failed", sequence)
    try:
        RESULT.write_text(f"{sequence} {status}\n")
    except OSError:
        logging.exception("Could not acknowledge VF request %s", sequence)


def notify_ready():
    address = os.environ.get("NOTIFY_SOCKET")
    if address:
        if address.startswith("@"):
            address = "\0" + address[1:]
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notification:
            notification.connect(address)
            notification.sendall(b"READY=1")


def main():
    logging.basicConfig(level=logging.INFO)
    # NETLINK_KOBJECT_UEVENT, kernel multicast group 1.
    with socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, 15) as events:
        events.bind((0, 1))
        notify_ready()
        while True:
            payload, (sender, _) = events.recvfrom(65536)
            if sender == 0:
                handle_event(payload)


if __name__ == "__main__":
    main()
