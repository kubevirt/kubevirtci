#!/usr/bin/python3

"""Apply nested VF VLAN requests to the provider's shared SR-IOV bridge."""

import ipaddress
import json
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def set_port_vlan(port, vlan):
    entries = json.loads(run("bridge", "-j", "vlan", "show", "dev", port))
    for entry in entries:
        for current in entry.get("vlans", []):
            run("bridge", "vlan", "del", "dev", port, "vid", str(current["vlan"]))
    run("bridge", "vlan", "add", "dev", port, "vid", str(vlan), "pvid", "untagged")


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
            run("ip", "link", "show", "dev", port)
            set_port_vlan(port, vlan or 1)
        except (KeyError, ValueError, UnicodeError, subprocess.CalledProcessError) as exc:
            self.send_error(400, str(exc))
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok\n")


if __name__ == "__main__":
    run("ip", "link", "set", "dev", "br-sriov", "type", "bridge", "vlan_filtering", "1")
    ThreadingHTTPServer(("192.168.66.2", 17401), Handler).serve_forever()
