# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
"""qa_guards.py - decides what belongs to the QA stack and what must be left alone.

Called by qa-stack.sh, never by hand. It only reads: Docker's answers arrive as
files or on standard input, and the verdict goes to standard output.

  subnets     --block CIDR              the QA networks' subnets, as KEY=VALUE
  host        --facts DIR ...           is anything else using QA's names, port,
                                        subnets or folder?
  config      ... < config.json         does the resolved compose config stay
                                        inside QA?
  terms       ... < config.json         does the API get exactly these two settings?
  fingerprint --facts DIR               every container that is not QA's
  others      --facts DIR               ids of running containers that are not QA's
  mine        --facts DIR KIND          ids of QA's containers or networks

Exit codes: 0 = fine, 1 = refused (one "REFUSED: " line per reason), 2 = the
question could not be answered. Anything unknown is refused.
"""
import argparse
import ipaddress
import json
import os
import re
import sys

PROJECT = "bv-qa"
L_PROJECT = "com.docker.compose.project"
L_WORKDIR = "com.docker.compose.project.working_dir"
L_SERVICE = "com.docker.compose.service"
L_HELPER = "bottlevault.qa.helper"
NAMES = {
    "postgres": "bv-qa-db",
    "backend": "bv-qa-api",
    "frontend": "bv-qa-web",
    "egress": "bv-qa-egress",
}
# Order matters: each network keeps its place in the block.
NETWORKS = ["edge", "internal", "proxy", "egress_out", "tunnel_out", "lan"]
# The live stack's defaults. Refused even when the live stack is down.
LIVE_EDGE = ipaddress.ip_network("172.29.252.0/24")

SERVICE_KEYS = {
    "cap_add", "cap_drop", "command", "configs", "container_name", "cpus", "depends_on", "dns",
    "entrypoint", "environment", "expose", "healthcheck", "hostname", "image", "init", "logging",
    "mem_limit", "mem_reservation", "memswap_limit", "networks", "pids_limit", "ports", "read_only",
    "restart", "security_opt", "shm_size", "stop_grace_period", "stop_signal", "tmpfs", "ulimits",
    "user", "volumes", "working_dir",
}
TOP_KEYS = {"name", "services", "networks", "configs"}
POSTGRES_CAPS = {"CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"}


class Refusals:
    def __init__(self):
        self.reasons = []

    def add(self, text):
        if text not in self.reasons:
            self.reasons.append(text)

    def finish(self):
        for reason in self.reasons:
            print("REFUSED: " + reason)
        return 1 if self.reasons else 0


def qa_block(text):
    block = ipaddress.ip_network(text)  # strict: host bits set is an error
    if block.version != 4 or block.prefixlen != 24 or not block.is_private:
        raise ValueError("the QA subnet must be a private IPv4 /24")
    if block.overlaps(LIVE_EDGE):
        raise ValueError("%s is the live stack's edge subnet" % LIVE_EDGE)
    return block


def split_block(block):
    return dict(zip(NETWORKS, block.subnets(new_prefix=27)))


def relation(path, root):
    """How PATH touches ROOT, or None. Both must be resolved already."""
    if path == root:
        return "is"
    if path.startswith(root.rstrip("/") + "/"):
        return "is inside"
    if root.startswith(path.rstrip("/") + "/"):
        return "contains"
    return None


# --- What is on this host ---------------------------------------------------------

def read_lines(facts, name):
    with open(os.path.join(facts, name), encoding="utf-8") as f:
        return [line for line in f.read().splitlines() if line.strip()]


def load(facts):
    return {name: [json.loads(line) for line in read_lines(facts, name + ".jsonl")]
            for name in ("containers", "networks", "volumes")}


def labels(item):
    return item.get("labels") or item.get("Labels") or {}


def is_mine(item):
    return labels(item).get(L_PROJECT) == PROJECT


def name_of(container):
    return container["name"].lstrip("/")


def host_ports(container):
    """Every host TCP port the container asks for, running or not."""
    found = set()
    for target, bindings in (container.get("ports") or {}).items():
        if not target.endswith("/tcp"):
            continue
        for binding in bindings or []:
            text = binding.get("HostPort") or ""
            if not text:
                continue
            first, _, last = text.partition("-")
            found.update(range(int(first), int(last or first) + 1))
    return found


def foreign_paths(facts):
    """(path, whose) for every host path something other than QA mounts."""
    for c in facts["containers"]:
        if is_mine(c):
            continue
        for mount in c.get("mounts") or []:
            source = mount.get("Source") or ""
            if source.startswith("/"):
                yield source, "container " + name_of(c)
    # A volume can be a bind mount in disguise (driver "local", o=bind).
    for v in facts["volumes"]:
        for value in (v.get("Options") or {}).values():
            if isinstance(value, str) and value.startswith("/"):
                yield value, "volume " + v["Name"]


def cmd_host(args):
    out = Refusals()
    facts = load(args.facts)
    block = qa_block(args.block)
    root = os.path.realpath(args.root) if args.root else None
    web_running = False

    for c in facts["containers"]:
        name = name_of(c)
        if not is_mine(c):
            if name.startswith(PROJECT + "-"):
                out.add("container %s exists but does not belong to the QA project" % name)
            if args.starting and args.port in host_ports(c):
                out.add("port %d belongs to container %s" % (args.port, name))
            continue
        if not name.startswith(PROJECT + "-"):
            out.add("container %s carries the QA project's label under another name" % name)
        if labels(c).get(L_HELPER) != "1":
            workdir = labels(c).get(L_WORKDIR, "")
            if not args.root or os.path.realpath(workdir) != os.path.join(root, "stack"):
                out.add("container %s belongs to another project called %s" % (name, PROJECT))
        if name == NAMES["frontend"] and c.get("status") == "running" and args.port in host_ports(c):
            web_running = True

    bridges = set()
    for n in facts["networks"]:
        mine = is_mine(n)
        if mine != n["Name"].startswith(PROJECT + "_"):
            out.add("network %s: its name and its project label disagree" % n["Name"])
        if mine:
            bridges.add("br-" + n["Id"][:12])
        if mine or not args.starting:
            continue
        for config in (n.get("IPAM") or {}).get("Config") or []:
            subnet = ipaddress.ip_network(config.get("Subnet") or "0.0.0.0/32", strict=False)
            if subnet.version == 4 and subnet.overlaps(block):
                out.add("the QA subnet %s overlaps network %s (%s)" % (block, n["Name"], subnet))

    for line in read_lines(args.facts, "routes.txt") if args.starting else []:
        words = line.split()
        if words[0] in ("unreachable", "blackhole", "prohibit", "broadcast", "local", "multicast", "unicast", "throw"):
            words = words[1:]
        if not words or words[0] == "default" or bridges.intersection(words):
            continue
        route = ipaddress.ip_network(words[0], strict=False)
        # A default route written as two halves covers everything and says nothing.
        if route.version == 4 and route.prefixlen > 1 and route.overlaps(block):
            out.add("the QA subnet %s overlaps this host's route %s" % (block, route))

    if args.starting and not web_running:
        for line in read_lines(args.facts, "listening.txt"):
            words = line.split()
            if len(words) > 3 and words[3].rpartition(":")[2] == str(args.port):
                out.add("port %d is already in use on this host" % args.port)

    if root:
        device = os.stat(root).st_dev if os.path.ismount(root) else None
        for path, whose in foreign_paths(facts):
            how = relation(os.path.realpath(path), root)
            if how:
                out.add("%s, mounted by %s, %s the QA folder" % (path, whose, how))
            elif device is not None and os.path.exists(path) and os.stat(path).st_dev == device:
                out.add("%s, mounted by %s, is on the QA dataset" % (path, whose))
    return out.finish()


def cmd_fingerprint(args):
    facts = load(args.facts)
    rows = [(name_of(c), c["id"][:12], c["started"], c["image"], c["status"])
            for c in facts["containers"] if not is_mine(c)]
    for row in sorted(rows):
        print("\t".join(row))
    return 0


def cmd_others(args):
    print(" ".join(c["id"] for c in load(args.facts)["containers"] if not is_mine(c) and c["status"] == "running"))
    return 0


def cmd_mine(args):
    facts = load(args.facts)
    if args.kind == "networks":
        for n in facts["networks"]:
            if is_mine(n):
                print(n["Id"], n["Name"])
        return 0
    # Whoever uses the database stops before it.
    order = {"frontend": 0, "backend": 1, "egress": 2, "postgres": 3}
    mine = [c for c in facts["containers"] if is_mine(c)]
    mine.sort(key=lambda c: order.get(labels(c).get(L_SERVICE), 0))
    for c in mine:
        print(c["id"], name_of(c), labels(c).get(L_SERVICE, "helper"), c["status"])
    return 0


# --- What compose is about to create ----------------------------------------------

def check_service(out, key, svc, args, root):
    def no(text):
        out.add("service %s %s" % (key, text))

    for extra in sorted(set(k for k, v in svc.items() if v not in (None, [], {}, "", False)) - SERVICE_KEYS):
        no("uses '%s', which these scripts do not know" % extra)
    if svc.get("container_name") != NAMES.get(key):
        no("has the container name %s" % svc.get("container_name"))
    images = {
        "postgres": args.postgres_image,
        "backend": "ghcr.io/toastedcoffee/bottlevault-api:" + args.sha,
        "frontend": "ghcr.io/toastedcoffee/bottlevault-web:" + args.sha,
        "egress": "ghcr.io/toastedcoffee/bottlevault-egress:" + args.sha,
    }
    if svc.get("image") != images.get(key):
        no("runs the image %s" % svc.get("image"))
    if svc.get("restart") != "no":
        no("restarts by itself")
    if not int(svc.get("mem_limit") or 0):
        no("has no memory limit")
    extra_caps = set(svc.get("cap_add") or []) - (POSTGRES_CAPS if key == "postgres" else set())
    if extra_caps:
        no("adds the capabilities %s" % ", ".join(sorted(extra_caps)))
    if set(svc.get("security_opt") or []) - {"no-new-privileges:true"}:
        no("changes its security options")

    for v in svc.get("volumes") or []:
        if v.get("type") == "tmpfs":
            continue
        source = v.get("source") or ""
        if v.get("type") != "bind" or not source.startswith("/"):
            no("mounts the volume %s" % source)
        elif relation(os.path.realpath(source), os.path.join(root, "data")) not in ("is", "is inside"):
            no("mounts %s, which is outside the QA folder" % source)

    ports = [(p.get("host_ip"), str(p.get("published")), p.get("target"), p.get("protocol"))
             for p in svc.get("ports") or []]
    wanted = [(args.bind, str(args.port), 80, "tcp")] if key == "frontend" else []
    if ports != wanted:
        no("publishes other ports than the QA port: %s" % (ports,))


def cmd_config(args):
    out = Refusals()
    config = json.load(sys.stdin)
    root = os.path.realpath(args.root)
    block = qa_block(args.block)
    if config.get("name") != PROJECT:
        out.add("the compose project is %s" % config.get("name"))
    # "x-" sections are notes to the reader: compose itself ignores them.
    for extra in sorted(set(k for k, v in config.items() if v and not k.startswith("x-")) - TOP_KEYS):
        out.add("the compose file has a '%s' section, which these scripts do not know" % extra)

    services = config.get("services") or {}
    wanted = set(args.services.split(","))
    for key in sorted(set(services) - wanted):
        out.add("service %s is not one QA may start" % key)
    for key in sorted(wanted - set(services)):
        out.add("service %s is missing" % key)
    for key, svc in sorted(services.items()):
        check_service(out, key, svc, args, root)

    networks = config.get("networks") or {}
    taken = []
    for key, net in sorted(networks.items()):
        net = net or {}
        if net.get("external"):
            out.add("network %s belongs to something else" % key)
        if net.get("name") != "%s_%s" % (PROJECT, key):
            out.add("network %s has the name %s" % (key, net.get("name")))
        if net.get("driver") not in (None, "bridge"):
            out.add("network %s uses the driver %s" % (key, net.get("driver")))
        if set(net.get("driver_opts") or {}) - {"com.docker.network.bridge.enable_ip_masquerade"}:
            out.add("network %s sets driver options" % key)
        if net.get("enable_ipv6"):
            out.add("network %s has IPv6, which has no QA range" % key)
        subnets = [c.get("subnet") for c in (net.get("ipam") or {}).get("config") or []]
        if args.sealed and not net.get("internal"):
            masquerade = (net.get("driver_opts") or {}).get("com.docker.network.bridge.enable_ip_masquerade")
            if key != "lan" or masquerade != "false":
                out.add("network %s has a way out, and QA holds personal data" % key)
        if len(subnets) != 1 or not subnets[0]:
            out.add("network %s has no fixed subnet" % key)
            continue
        subnet = ipaddress.ip_network(subnets[0])
        if not subnet.subnet_of(block) or any(subnet.overlaps(t) for t in taken):
            out.add("network %s has the subnet %s" % (key, subnet))
        taken.append(subnet)
    for key, svc in sorted(services.items()):
        if not svc.get("networks"):
            out.add("service %s is on no named network" % key)
        for net in svc.get("networks") or {}:
            if net not in networks:
                out.add("service %s joins the unknown network %s" % (key, net))

    for key, item in sorted((config.get("configs") or {}).items()):
        if set(k for k, v in item.items() if v) - {"name", "content"}:
            out.add("config %s is not written in the compose file itself" % key)
    return out.finish()


def cmd_terms(args):
    out = Refusals()
    env = json.load(sys.stdin)["services"]["backend"].get("environment") or {}
    for key, wanted in (("TERMS_URL", args.url), ("TERMS_VERSION", args.version)):
        if (env.get(key) or "") != wanted:
            out.add("the API would get %s=%s" % (key, env.get(key) or ""))
    return out.finish()


def cmd_subnets(args):
    parts = split_block(qa_block(args.block))
    for key, subnet in parts.items():
        print("NET_%s=%s" % (key.upper(), subnet))
    print("TUNNEL_IP=%s" % parts["edge"][10])
    return 0


def main():
    p = argparse.ArgumentParser(prog="qa_guards.py", allow_abbrev=False)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("subnets")
    s.add_argument("--block", required=True)
    s = sub.add_parser("host")
    s.add_argument("--facts", required=True)
    s.add_argument("--root", default="")
    s.add_argument("--port", type=int, required=True)
    s.add_argument("--block", required=True)
    s.add_argument("--starting", action="store_true")
    s = sub.add_parser("config")
    s.add_argument("--root", required=True)
    s.add_argument("--port", type=int, required=True)
    s.add_argument("--bind", required=True)
    s.add_argument("--block", required=True)
    s.add_argument("--sha", required=True)
    s.add_argument("--postgres-image", required=True)
    s.add_argument("--services", required=True)
    s.add_argument("--sealed", action="store_true")
    s = sub.add_parser("terms")
    s.add_argument("--url", required=True)
    s.add_argument("--version", required=True)
    s = sub.add_parser("fingerprint")
    s.add_argument("--facts", required=True)
    s = sub.add_parser("others")
    s.add_argument("--facts", required=True)
    s = sub.add_parser("mine")
    s.add_argument("--facts", required=True)
    s.add_argument("kind", choices=("containers", "networks"))
    args = p.parse_args()
    if getattr(args, "sha", None) and not re.fullmatch(r"[0-9a-f]{40}", args.sha):
        p.error("not a full commit SHA")
    try:
        return globals()["cmd_" + args.cmd](args)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        print("qa_guards: %s: %s" % (type(e).__name__, e), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
