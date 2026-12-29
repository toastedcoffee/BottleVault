# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
"""qa_shim.py - the only `docker` that the ops scripts see when qa-stack.sh runs them.

The scripts in scripts/ and scripts/ops/ use the live stack's container names
unless told otherwise. This stands in front of the real docker command, allows the
few calls those scripts make, and only for QA's own containers. Everything else is
refused, options it does not know included.

  qa_shim.py REAL_DOCKER NAME=ID [NAME=ID...] -- DOCKER ARGUMENTS

A container is passed on by its id, so a name can never lead to another one.
Exit code 97 = refused.
"""
import os
import subprocess
import sys

ENV = {"PATH": os.environ.get("PATH", ""), "HOME": "/root", "LC_ALL": "C",
       "DOCKER_HOST": "unix:///var/run/docker.sock"}
# The only way to start a container: the API's own image, sealed off, as
# catalog-review.sh does it. Every option must be there, with this value.
RUN_FLAGS = {"--rm", "-i", "--read-only"}
RUN_VALUES = {
    "--pull": {"never"}, "--network": {"none"}, "--user": {"568:568"}, "--cap-drop": {"ALL"},
    "--security-opt": {"no-new-privileges:true"}, "--memory": None, "--pids-limit": None,
    "--log-driver": {"none"}, "--entrypoint": {"java", "sh"},
}
RUN_NEEDED = {"--rm", "--read-only", "--pull", "--network", "--user", "--cap-drop", "--security-opt"}


def refuse(why):
    print("qa_shim: refused: docker %s" % why, file=sys.stderr)
    sys.exit(97)


def options(args, flags, values):
    """Splits off the leading options. Values must be separate words, or --x=y."""
    seen, i = {}, 0
    while i < len(args) and args[i].startswith("-"):
        word, eq, value = args[i].partition("=")
        if word in flags and not eq:
            seen[word] = ""
        elif word in values:
            if not eq:
                i += 1
                if i >= len(args):
                    refuse("option %s without a value" % word)
                value = args[i]
            if values[word] is not None and value not in values[word]:
                refuse("option %s with another value" % word)
            seen[word] = value
        else:
            refuse("with the option %s" % word)
        i += 1
    return seen, i


def main():
    real = sys.argv[1]
    split = sys.argv.index("--")
    allowed = dict(pair.split("=", 1) for pair in sys.argv[2:split])
    args = sys.argv[split + 1:]
    if not args:
        refuse("without a command")
    command, rest = args[0], args[1:]

    def container(name):
        if name not in allowed:
            refuse("%s for a container that is not QA's: %s" % (command, name))
        return allowed[name]

    if command == "exec":
        _, i = options(rest, {"-i"}, {"-e": None})
    elif command == "inspect":
        _, i = options(rest, set(), {"-f": None, "--format": None, "--type": {"container"}})
    elif command == "logs":
        _, i = options(rest, set(), {"--since": None, "--tail": None})
    elif command == "kill":
        # Only "reopen your logs". Without --signal it would stop the container.
        seen, i = options(rest, set(), {"--signal": {"USR1"}})
        if "--signal" not in seen:
            refuse("kill without --signal=USR1")
    elif command == "run":
        seen, i = options(rest, RUN_FLAGS, RUN_VALUES)
        for need in sorted(RUN_NEEDED - set(seen)):
            refuse("run without %s" % need)
    else:
        refuse(command)

    if i >= len(rest):
        refuse("%s without a container" % command)
    if command == "run":
        image = subprocess.run([real, "inspect", "--type", "container", "--format", "{{.Image}}", container("bv-qa-api")],
                               env=ENV, stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
        if rest[i] != image:
            refuse("run with an image that is not the QA API's")
        # The label tells qa-stack.sh that a helper left behind is QA's.
        rest = ["--label", "com.docker.compose.project=bv-qa", "--label", "bottlevault.qa.helper=1",
                "--name", "bv-qa-helper-%d" % os.getpid()] + rest
    else:
        if command != "exec" and len(rest) != i + 1:
            refuse("%s for more than one container" % command)
        rest = rest[:i] + [container(rest[i])] + rest[i + 1:]
    os.execve(real, [real, command] + rest, ENV)


main()
