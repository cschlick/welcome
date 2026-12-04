#!/usr/bin/env python3
"""Turn a "<ssh-target> <profile> [k=v ...]" config file into an Ansible
inventory with one GROUP per profile, and that profile's var file as the
group's group_vars.

Why groups and not extra-vars: `-e @profiles/X.yml` is global to a run, so it
can only ever express ONE profile. Group vars attach per host, which is what
lets a single run -- and therefore a single vault prompt -- apply a different
profile to each host.
"""
import json
import pathlib
import re
import shutil
import sys

conf_path = pathlib.Path(sys.argv[1])
out_dir = pathlib.Path(sys.argv[2])
profiles_dir = pathlib.Path(sys.argv[3])

builtin = "host"  # has no profile file; it IS the un-overridden default
available = sorted({p.stem for p in profiles_dir.glob("*.yml")} | {builtin})

# ansible_* connection keys are the only per-host overrides allowed here. Role
# variables belong in a profile or in local.yml, not scattered through a host
# list where they are invisible to `check`.
KEY_RE = re.compile(r"^ansible_[a-z0-9_]+$")
NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
USER_RE = re.compile(r"^[A-Za-z0-9._-]+$")

groups: dict[str, dict] = {}
seen: dict[str, int] = {}
errors: list[str] = []
table: list[tuple[str, str, str]] = []

for lineno, raw in enumerate(conf_path.read_text().splitlines(), 1):
    line = raw.split("#", 1)[0].strip()
    if not line:
        continue
    fields = line.split()
    where = f"{conf_path}:{lineno}"
    if len(fields) < 2:
        errors.append(f"{where}: expected '<ssh-target> <profile>', got: {line!r}")
        continue

    target, profile, extras = fields[0], fields[1], fields[2:]

    if profile not in available:
        errors.append(
            f"{where}: unknown profile {profile!r}; available: {', '.join(available)}"
        )
        continue

    user = None
    host = target
    if "@" in target:
        user, _, host = target.partition("@")
        if not USER_RE.match(user):
            errors.append(f"{where}: bad user in target {target!r}")
            continue
    if not NAME_RE.match(host):
        errors.append(f"{where}: bad hostname in target {target!r}")
        continue

    if host in seen:
        errors.append(f"{where}: duplicate host {host!r} (first seen at line {seen[host]})")
        continue
    seen[host] = lineno

    hostvars = {"ansible_host": host}
    if user:
        hostvars["ansible_user"] = user
    for extra in extras:
        key, sep, value = extra.partition("=")
        if not sep or not KEY_RE.match(key):
            errors.append(
                f"{where}: bad override {extra!r}; expected ansible_<name>=<value>"
            )
            continue
        hostvars[key] = value

    groups.setdefault(f"profile_{profile}", {})[host] = hostvars
    table.append((host, profile, user or "(default)"))

if errors:
    for e in errors:
        print(f"fleet.sh: {e}", file=sys.stderr)
    sys.exit(2)
if not table:
    print(f"fleet.sh: {conf_path} lists no hosts", file=sys.stderr)
    sys.exit(2)

# Inventory. JSON is a valid YAML subset, so dumping it sidesteps every quoting
# question a hand-built YAML template would raise.
inventory = {"all": {"children": {g: {"hosts": h} for g, h in groups.items()}}}
(out_dir / "hosts.yml").write_text(json.dumps(inventory, indent=2) + "\n")

# group_vars must sit next to the inventory file for Ansible to find it.
gv = out_dir / "group_vars"
gv.mkdir(exist_ok=True)
for group in groups:
    profile = group[len("profile_"):]
    if profile == builtin:
        # No file ships for the default; name it anyway so `list` and the logs
        # show which hosts are deliberately un-profiled rather than unset.
        (gv / f"{group}.yml").write_text("---\nwelcome_profile: host\n")
    else:
        shutil.copyfile(profiles_dir / f"{profile}.yml", gv / f"{group}.yml")

width = max(len(h) for h, _, _ in table)
for host, profile, user in sorted(table):
    print(f"  {host:<{width}}  {profile:<9} ssh user: {user}")
