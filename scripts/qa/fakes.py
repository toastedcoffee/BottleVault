# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
"""fakes.py - stand-ins for docker, zfs and others, for the QA script's tests only.

  python3 fakes.py STATE_DIR TOOL ARGS...

STATE_DIR holds the pretend host: docker.json, zfs.json, routes.txt,
listening.txt. Every call is appended to calls.log. A file named kill-at, with
"before REGEX" or "after REGEX", kills the process in the file pid (with
SIGKILL) around the first call that matches, to test runs that are cut short. A
file named hook, with "REGEX" on the first line and a shell command below it, runs
that command once, after the first call that matches.

The pretend zfs copies folders, so snapshots and rollbacks really work. Unknown
commands and flags are an error: a flag the script must never use is not here.
"""
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

STATE = sys.argv[1]
TOOL = sys.argv[2]
ARGS = sys.argv[3:]


def path(name):
    return os.path.join(STATE, name)


def load(name):
    with open(path(name), encoding="utf-8") as f:
        return json.load(f)


def save(name, value):
    with open(path(name) + ".new", "w", encoding="utf-8") as f:
        json.dump(value, f, indent=1)
    os.replace(path(name) + ".new", path(name))


def fail(text, code=1):
    print("fake %s: %s" % (TOOL, text), file=sys.stderr)
    sys.exit(code)


def maybe_kill(when):
    try:
        with open(path("kill-at"), encoding="utf-8") as f:
            moment, pattern = f.read().strip().split(" ", 1)
    except FileNotFoundError:
        return
    if moment == when and re.search(pattern, " ".join([TOOL] + ARGS)):
        os.remove(path("kill-at"))
        with open(path("pid"), encoding="utf-8") as f:
            os.kill(int(f.read()), signal.SIGKILL)
        if when == "before":
            sys.exit(137)


def maybe_hook():
    try:
        with open(path("hook"), encoding="utf-8") as f:
            pattern, command = f.read().split("\n", 1)
    except FileNotFoundError:
        return
    if re.search(pattern, " ".join([TOOL] + ARGS)):
        os.remove(path("hook"))
        subprocess.run(["sh", "-c", command], check=True)


# --- docker -----------------------------------------------------------------------

def compose_config():
    """The real compose resolves the real files: that needs no Docker daemon."""
    args = ARGS[:ARGS.index("config" if "config" in ARGS else "up")]
    with open(path("real-docker"), encoding="utf-8") as f:
        real = f.read().strip()
    done = subprocess.run([real] + args + ["config", "--format", "json"], stdout=subprocess.PIPE)
    if done.returncode:
        sys.exit(done.returncode)
    return json.loads(done.stdout)


def compose_up(d):
    c = compose_config()
    project = c["name"]
    workdir = ARGS[ARGS.index("--project-directory") + 1]
    for net in c["networks"].values():
        if not any(n["Name"] == net["name"] for n in d["networks"]):
            d["networks"].append({
                "Id": hashlib.sha256(net["name"].encode()).hexdigest(), "Name": net["name"],
                "Labels": {"com.docker.compose.project": project},
                "IPAM": {"Config": [{"Subnet": x["subnet"]} for x in net["ipam"]["config"]]}})
    for key, svc in c["services"].items():
        name = svc["container_name"]
        d["containers"] = [x for x in d["containers"] if x["name"] != "/" + name]
        ports = {}
        for p in svc.get("ports", []):
            ports["%d/tcp" % p["target"]] = [{"HostIp": p["host_ip"], "HostPort": p["published"]}]
        d["containers"].append({
            "id": hashlib.sha256((name + str(time.time())).encode()).hexdigest(), "name": "/" + name,
            "image": svc["image"], "status": "running", "started": str(time.time()), "ports": ports,
            "mounts": [{"Type": "bind", "Source": v["source"]} for v in svc.get("volumes", [])],
            "environment": svc.get("environment") or {},
            "labels": {"com.docker.compose.project": project, "com.docker.compose.service": key,
                       "com.docker.compose.project.working_dir": workdir}})


def fake_docker():
    d = load("docker.json")
    a = ARGS
    fmt = a[a.index("--format") + 1] if "--format" in a else ""
    if a[:2] in (["ps", "-aq"], ["ps", "-q"]):
        want = [x[len("label="):].split("=", 1) for x in a if x.startswith("label=")]
        for c in d["containers"]:
            if all(c["labels"].get(k) == v for k, v in want) and (a[1] == "-aq" or c["status"] == "running"):
                print(c["id"])
    elif a[:3] == ["inspect", "--type", "container"]:
        for i in a[5:]:
            c = next((c for c in d["containers"] if i in (c["id"], c["name"][1:])), None)
            if not c:
                fail("no such container " + i)
            if fmt.startswith('{"id":'):
                print(json.dumps(c))
            elif fmt == "{{.Image}}":
                print(c["image"])
            elif fmt.startswith("{{.State.Status}}"):
                print(c["status"] + " healthy")
            else:
                fail("unknown format", 2)
    elif a[:2] in (["network", "ls"], ["volume", "ls"]):
        for x in d[a[0] + "s"]:
            print(x["Id"] if a[0] == "network" else x["Name"])
    elif a[:2] in (["network", "inspect"], ["volume", "inspect"]):
        for i in a[4:]:
            print(json.dumps(next(x for x in d[a[0] + "s"] if i in (x.get("Id"), x["Name"]))))
    elif a[:2] == ["network", "rm"] and len(a) == 3:
        d["networks"] = [n for n in d["networks"] if n["Id"] != a[2]]
        save("docker.json", d)
    elif a[:1] == ["stop"] and len(a) == 2:
        for c in d["containers"]:
            if c["id"] == a[1]:
                c["status"] = "exited"
        save("docker.json", d)
    elif a[:1] == ["rm"] and len(a) == 2 and not a[1].startswith("-"):
        d["containers"] = [c for c in d["containers"] if c["id"] != a[1]]
        save("docker.json", d)
    elif a[:2] == ["image", "inspect"]:
        # An image that is here is known by its digest too.
        digests = {"sha256:live": "cd", "postgres:16-alpine": "ab"}
        known = d["images"] + ["postgres@sha256:" + digests[i] * 32 for i in d["images"] if i in digests]
        if a[-1] not in known:
            fail("no such image")
        if "RepoDigests" in fmt:
            print("postgres@sha256:" + ("cd" if a[-1] == "sha256:live" else "ab") * 32)
    elif a[:2] == ["pull", "-q"]:
        if "dead" in a[2]:
            fail("manifest unknown")
        d["images"].append(a[2])
        save("docker.json", d)
    elif a[:1] == ["run"] and "unzip" in a:
        with open(path("schema"), encoding="utf-8") as f:
            print("db/migration/V1__a.sql\ndb/migration/V%s__b.sql" % f.read().strip())
    elif a[:1] == ["exec"] and a[2] == "psql":
        with open(path("schema"), encoding="utf-8") as f:
            print(f.read().strip())
    elif a[:1] == ["compose"] and "version" in a:
        print("2.33.0")
    elif a[:1] == ["compose"] and "config" in a:
        print(json.dumps(compose_config()))
    elif a[:1] == ["compose"] and "up" in a:
        compose_up(d)
        save("docker.json", d)
    elif a[:3] == ["stats", "--no-stream", "--format"]:
        for i in a[4:]:
            if any(c["id"] == i for c in d["containers"]):
                print("%s / 512MiB" % d.get("uses", "100MiB"))
    elif a[:1] == ["version"]:
        print("27.5.1")
    elif a[:1] == ["info"]:
        print("/")
    elif a[:1] == ["logs"]:
        print("a log line")
    elif a[:1] == ["exec"] and "wget" in a:
        fail("no route")
    elif a[:1] in (["exec"], ["kill"], ["run"]):
        pass
    else:
        fail("unknown command: " + " ".join(a), 2)


# --- zfs ----------------------------------------------------------------------------

def fake_zfs():
    z = load("zfs.json")
    sets, snaps = z["datasets"], z["snapshots"]
    a = ARGS
    target = a[-1]

    def need(name):
        if name not in sets:
            fail("cannot open '%s': dataset does not exist" % name)

    def of(name):
        return [s for s in snaps if s["name"].startswith(name + "@")]

    if a == ["version"]:
        print("zfs-fake")
    elif a == ["list", "-H", "-t", "filesystem", "-o", "name,type,mounted,mountpoint", target]:
        need(target)
        s = sets[target]
        print("\t".join([target, s.get("type", "filesystem"), s.get("mounted", "yes"), s["mountpoint"]]))
    elif a == ["list", "-H", "-o", "name", "-r", "-t", "filesystem,volume", target]:
        need(target)
        print("\n".join(sorted(n for n in sets if n == target or n.startswith(target + "/"))))
    elif a == ["list", "-H", "-t", "snapshot", "-o", "name", "-s", "createtxg", "-d", "1", target]:
        need(target)
        for s in of(target):
            print(s["name"])
    elif a == ["list", "-H", "-o", "name", target]:
        need(target)
        print(target)
    elif a == ["get", "-H", "-o", "value,source", a[4] if len(a) > 4 else "", target]:
        need(target)
        name = target
        while name:
            value = sets.get(name, {}).get("props", {}).get(a[4])
            if value:
                print(value + "\t" + ("local" if name == target else "inherited from " + name))
                return
            name = name.rpartition("/")[0]
        print("-\t-")
    elif a == ["get", "-H", "-p", "-o", "value", "available", target]:
        need(target)
        print(z.get("available", 50 << 30))
    elif a[0] == "set" and len(a) == 3:
        need(target)
        key, value = a[1].split("=", 1)
        sets[target].setdefault("props", {})[key] = value
        save("zfs.json", z)
    elif a[0] == "snapshot" and len(a) == 2:
        need(target.split("@")[0])
        if any(s["name"] == target for s in snaps):
            fail("dataset already exists")
        z["count"] = z.get("count", 0) + 1
        copy = path("snap%d" % z["count"])
        # A running database adds and removes files meanwhile: copy until nothing is missing.
        for _ in range(20):
            shutil.rmtree(copy, ignore_errors=True)
            if subprocess.run(["cp", "-a", sets[target.split("@")[0]]["mountpoint"], copy]).returncode == 0:
                break
            time.sleep(0.5)
        else:
            fail("could not copy the folder")
        snaps.append({"name": target, "copy": copy})
        save("zfs.json", z)
    elif a[0] == "rollback" and len(a) == 2:
        name = target.split("@")[0]
        need(name)
        mine = of(name)
        if not mine or target not in [s["name"] for s in mine]:
            fail("no such snapshot")
        if mine[-1]["name"] != target:
            fail("cannot rollback to '%s': more recent snapshots or bookmarks exist" % target)
        root = sets[name]["mountpoint"]
        for entry in os.listdir(root):
            full = os.path.join(root, entry)
            shutil.rmtree(full) if os.path.isdir(full) and not os.path.islink(full) else os.remove(full)
        subprocess.run(["cp", "-a", mine[-1]["copy"] + "/.", root], check=True)
    elif a[0] == "destroy" and len(a) == 2 and "@" in target:
        if target not in [s["name"] for s in snaps]:
            fail("could not find any snapshots to destroy")
        shutil.rmtree(next(s["copy"] for s in snaps if s["name"] == target), ignore_errors=True)
        z["snapshots"] = [s for s in snaps if s["name"] != target]
        save("zfs.json", z)
    elif a[0] == "destroy" and len(a) == 2:
        need(target)
        if of(target) or any(n.startswith(target + "/") for n in sets):
            fail("cannot destroy '%s': it has children" % target)
        shutil.rmtree(sets[target]["mountpoint"], ignore_errors=True)
        del sets[target]
        save("zfs.json", z)
    else:
        fail("unknown command: " + " ".join(a), 2)


def fake_findmnt():
    z = load("zfs.json")
    if ARGS == ["-n", "-r", "-o", "TARGET"]:
        print("\n".join(["/"] + [s["mountpoint"] for s in z["datasets"].values()] + z.get("mounts", [])))
        return
    for name, s in z["datasets"].items():
        if s["mountpoint"] == ARGS[-1]:
            print(s.get("source", name) + " zfs")
            return
    sys.exit(1)


def fake_curl():
    """GitHub's raw address, served from this checkout."""
    url = ARGS[-1]
    out = ARGS[ARGS.index("-o") + 1]
    with open(path("repo"), encoding="utf-8") as f:
        repo = f.read().strip()
    m = re.fullmatch(r"https://raw\.githubusercontent\.com/toastedcoffee/BottleVault/[0-9a-f]{40}/(.+)", url)
    override = path("served/" + (m.group(1) if m else ""))
    source = override if m and os.path.isfile(override) else os.path.join(repo, m.group(1)) if m else ""
    if not os.path.isfile(source):
        fail("404 " + url, 22)
    shutil.copyfile(source, out)


def main():
    with open(path("calls.log"), "a", encoding="utf-8") as f:
        f.write(" ".join([TOOL] + ARGS) + "\n")
    if TOOL == "docker" and any(k.startswith(("COMPOSE_", "PG_", "UPLOADS_", "DB_", "TERMS_")) for k in os.environ):
        fail("the caller's environment reached docker", 9)
    maybe_kill("before")
    if TOOL == "iptables":
        if not os.path.exists(path("iptables.txt")):
            fail("No chain/target/match by that name.")
        if ARGS != ["-w", "5", "-S", "BV-GUARD"]:
            fail("unknown command: " + " ".join(ARGS), 2)
        with open(path("iptables.txt"), encoding="utf-8") as f:
            sys.stdout.write(f.read())
    elif TOOL in ("ip", "ss"):
        with open(path("routes.txt" if TOOL == "ip" else "listening.txt"), encoding="utf-8") as f:
            sys.stdout.write(f.read())
    else:
        {"docker": fake_docker, "zfs": fake_zfs, "findmnt": fake_findmnt, "curl": fake_curl}[TOOL]()
    sys.stdout.flush()
    maybe_hook()
    maybe_kill("after")


main()
