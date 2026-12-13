#!/usr/bin/python3

"""Apply nested VF VLAN requests to the provider's shared SR-IOV bridge."""

import ipaddress
import json
import logging
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs


PORT_LOCKS = {}


def run(*args, deadline=None):
    timeout = 2 if deadline is None else deadline - time.monotonic()
    if timeout <= 0:
        raise subprocess.TimeoutExpired(args, 0)
    return subprocess.run(
        args, check=True, capture_output=True, text=True, timeout=timeout,
    ).stdout


def port_vlans(port, deadline):
    entries = json.loads(run(
        "bridge", "-j", "vlan", "show", "dev", port, deadline=deadline,
    ))
    return [vlan for entry in entries for vlan in entry.get("vlans", [])]


def replace_port_vlans(port, current, wanted, deadline):
    for action, entries in (("del", current), ("add", wanted)):
        for entry in entries:
            vid = str(entry["vlan"])
            if "vlanEnd" in entry:
                vid += f'-{entry["vlanEnd"]}'
            flags = []
            if action == "add":
                if "PVID" in entry.get("flags", []):
                    flags.append("pvid")
                if "Egress Untagged" in entry.get("flags", []):
                    flags.append("untagged")
            run(
                "bridge", "vlan", action, "dev", port, "vid", vid, *flags,
                deadline=deadline,
            )


def set_port_vlan(port, vlan):
    # Serialize requests for the same tap, including any failure recovery.
    lock = PORT_LOCKS.setdefault(port, threading.Lock())
    if not lock.acquire(timeout=0.5):
        raise TimeoutError(f"VLAN update already in progress for {port}")
    try:
        # Fit the update and a separate recovery budget inside curl's 5s limit.
        deadline = time.monotonic() + 2
        previous = port_vlans(port, deadline)
        wanted = [{"vlan": vlan, "flags": ["PVID", "Egress Untagged"]}]
        if previous == wanted:
            return
        try:
            replace_port_vlans(port, previous, wanted, deadline)
        except (OSError, subprocess.SubprocessError):
            try:
                recovery_deadline = time.monotonic() + 2
                replace_port_vlans(
                    port, port_vlans(port, recovery_deadline), previous,
                    recovery_deadline,
                )
            except (OSError, subprocess.SubprocessError) as rollback_error:
                logging.exception("VLAN rollback failed for %s", port)
                raise RuntimeError(
                    f"VLAN update and rollback failed for {port}"
                ) from rollback_error
            raise
    finally:
        lock.release()


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/health":
            self.send_error(404)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok\n")

    def do_POST(self):
        if self.path != "/vlan":
            self.send_error(404)
            return
        try:
            source = ipaddress.ip_address(self.client_address[0])
            if source not in ipaddress.ip_network("192.168.66.0/24"):
                raise ValueError("request is not from the provider node network")
            node = int(str(source).split(".")[-1]) - 100
            if node < 2 or node > 99:
                raise ValueError("request is not from a worker node")
            length = int(self.headers.get("Content-Length", "0"))
            if length < 1 or length > 128:
                raise ValueError("invalid request size")
            params = parse_qs(self.rfile.read(length).decode("ascii"), strict_parsing=True)
            vf = int(params["vf"][0])
            vlan = int(params["vlan"][0])
            if vf < 0 or vf > 254 or vlan < 0 or vlan > 4094:
                raise ValueError("VF index or VLAN is out of range")
            port = f"sv{node:02d}vf{vf + 1}"
            set_port_vlan(port, vlan or 1)
        except (KeyError, ValueError, UnicodeError) as exc:
            self.send_error(400, str(exc))
            return
        except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
            logging.exception("Could not apply VF VLAN")
            self.send_error(500, str(exc))
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok\n")


if __name__ == "__main__":
    run("ip", "link", "set", "dev", "br-sriov", "type", "bridge", "vlan_filtering", "1")
    ThreadingHTTPServer(("192.168.66.2", 17401), Handler).serve_forever()
