# welcome

Hardening for a fresh Debian 13 server. Run it directly on the machine you want
to harden (below), or push it to a remote from a controller
([Bootstrapping a remote server](#bootstrapping-a-remote-server)).

## Running locally

`apply.sh` configures the machine it runs on. It installs Ansible itself, so a
fresh Debian box needs nothing beyond Git and sudo access.

```bash
git clone https://github.com/cschlick/welcome
cd welcome
./apply.sh --check --diff   # dry run: report what would change
./apply.sh                  # apply
```

You do not need `-K`. The playbook needs root, and `apply.sh` works out for
itself whether sudo will ask for a password — adding `--ask-become-pass` only
when this account lacks the passwordless grant that the `accounts` role
installs. In practice that means the **first** run on a fresh box prompts for
your password (twice: once for `apt-get` installing Ansible, once as
`BECOME password:`) and every run after it prompts for neither. Passing `-K`
yourself still works and is never duplicated.

Anything after `apply.sh` passes straight through to `ansible-playbook`, so
`--tags ssh`, `--skip-tags`, and friends work as usual. The playbook always
targets this machine (`-i 'localhost,' -c local`).

Do not prefix the command with `sudo`. The script elevates only the steps that
need root, and running the whole thing as root resolves the vault password path
against root's home instead of yours.

> **`--check` is not fully read-only.** Installing Ansible and fetching the
> Galaxy collections happens before the playbook runs, regardless of the flag.
> Only the playbook itself is simulated.

### The vault password

`apply.sh` decrypts the committed `ansible/vault.yml`. It reads the password
from `~/.config/welcome/vault-password`, and prompts interactively if that file
is absent:

```bash
install -d -m 700 ~/.config/welcome
install -m 600 /dev/null ~/.config/welcome/vault-password
nano ~/.config/welcome/vault-password
```

The repository is public, so a fresh clone carries the vault ciphertext but
never the password. Keep the password in your password manager.

> **Confirm the vaulted key is one you hold** before applying to a live host,
> and keep console access open:
>
> ```bash
> ansible-vault view ansible/vault.yml
> ```
>
> Applying is **additive**: a key already on the host that is not in the vault
> is left alone. That matters because hosts legitimately carry keys the vault
> was never meant to hold — btrbk or restic forced-command keys, monitoring
> agents, CI deploy keys. To retire a key, name it in
> `ssh_authorized_keys_absent` (see [Rotating a key](#rotating-a-key)).

### Options

All are environment variables:

```bash
WELCOME_PROFILE=desktop ./apply.sh       # apply a profile from ansible/profiles/
WELCOME_SYSTEM_HOSTNAME=vps01 ./apply.sh # set the hostname during the run
IMAGE_BUILD=1 ./apply.sh                 # build a generalized cloud-init image
```

Run interactively without `WELCOME_PROFILE` and `apply.sh` asks which profile
applies, listing whatever is in `ansible/profiles/`. There is no default on
Enter — applying the headless profile to a desktop strips its session, so the
choice is made deliberately every time. Setting `WELCOME_PROFILE` skips the
prompt, and a run with no terminal (systemd, CI, a pipe) still defaults to
`host`, which is what the detached remote path relies on.

For machine-local overrides, `apply.sh` automatically loads `ansible/local.yml`
(Git-ignored) and `/etc/welcome/local.yml` when either exists. Write them
against the variables documented in `ansible/group_vars/all.yml`.

### Results

Each run is logged to `logs/apply-<timestamp>.log`, with the most recent run
symlinked at `/var/log/ansible-apply/latest.log`. If the run leaves the system
needing a restart, it prints `REBOOT REQUIRED` along with the responsible
packages.

## Tests

Every role with a `molecule/` directory is tested in a Debian 13 container with
systemd as PID 1, so `service` tasks and handlers behave as they do on a real
host. CI runs them on every push and pull request
(`.github/workflows/ci.yml`): static checks (YAML, shell syntax, playbook
syntax for every profile) plus one `molecule test` job per role.

To run them locally you need Docker and the test toolchain:

```bash
pip install -r requirements-dev.txt
ansible-galaxy collection install -r ansible/requirements.yml
ansible-galaxy collection install community.docker   # the driver's own dependency
docker build -t molecule-trixie-systemd ansible/roles/ssh/molecule/default
```

Then run a role's scenario from its own directory:

```bash
cd ansible/roles/disable_cups && molecule test
cd ansible/roles/ssh && molecule test -s keys   # a named scenario
```

`molecule test` runs syntax, create, converge, **idempotence**, verify and
destroy. The idempotence step is the one that earns its keep: it fails any task
that reports `changed` on a second run.

Two things that bite when setting this up. Molecule only searches
`~/.ansible/collections`, so install collections with `-p ~/.ansible/collections`
if a Homebrew Ansible has put them somewhere of its own. And on macOS the Docker
socket is not `/var/run/docker.sock`, so molecule cannot find the daemon until
you point it at the real one:

```bash
export DOCKER_HOST=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
```

## Joining the mesh from the console

`bootstrap-remote.sh` prompts for an invite token, which works when you are
driving the machine over SSH from a controller. It does not help on a box you
can only reach through VNC or a physical console, where an invite token is too
long to retype and the clipboard usually does not survive the trip.

For those, put the token in the vault and let `git pull` carry it. The token
travels as ciphertext inside the repository; the only secret that has to reach
the machine by hand is the vault password, which is short enough to type.

On the controller:

```bash
ansible-vault edit ansible/vault.yml   # add: greasewood_join_token: "<token>"
git commit -am "Stage a mesh invite token" && git push
```

On the target, at the console:

```bash
git pull
./apply.sh                             # prompts for the vault password
```

The `greasewood` role joins the mesh when `greasewood_join_token` is non-empty
and the host has no `gw-*` interface yet, so re-runs never re-join. The join
task is `no_log: true`, keeping the token out of `logs/apply-*.log`.

The client is installed from PyPI with `pipx`. `greasewood_version` empty (the
default) takes the latest published version **at first install only** — a
routine apply does not upgrade an already-installed client, because Greasewood
upgrades itself when its mesh config says so and swapping code under the
running daemon is not something a hardening run should do unasked. Set a version
to pin it, and bump that to roll the fleet forward deliberately.

A host still carrying the older git-based install (the role used to track the
`main` branch and build from source, which needed `git` on every target and
reached GitHub on every run) is migrated to the PyPI package automatically, once.

> **This repository is public.** A committed vault is readable by anyone, and
> its history cannot be unpublished — the vault password becomes the only thing
> standing between a stranger and your mesh. Use a high-entropy vault password,
> prefer a single-use or expiring invite over a standing one, and once the host
> has joined, revoke the token and clear it from the vault so the published
> ciphertext is worthless:
>
> ```bash
> ansible-vault edit ansible/vault.yml   # set greasewood_join_token: ""
> ```

## Tool configuration repositories

The `config_repos` role checks out private config repositories as the tools'
config directories, and fast-forwards them on every later run:

| Repository | Checked out as | Vault variable |
| --- | --- | --- |
| [`cschlick/claude-config`](https://github.com/cschlick/claude-config) | `~user/.claude` | `claude_config_deploy_key` |
| [`cschlick/codex-config`](https://github.com/cschlick/codex-config) | `~user/.codex` | `codex_config_deploy_key` |
| [`cschlick/devin-config`](https://github.com/cschlick/devin-config) | `~user/.config/devin` | `devin_config_deploy_key` |
| [`cschlick/vscode-config`](https://github.com/cschlick/vscode-config) | `~user/.config/Code/User` (desktops only) | `vscode_config_deploy_key` |

It does **not** install Claude Code, Codex or Devin; do that by hand. VS Code
is installed by the `vscode` role, and its config is checked out only where that
role runs; its `setup.sh` installs the extensions listed in `extensions.txt`. An entry
can name a `setup` script in its repository, which runs as the account after
every sync: devin-config's `setup.sh` adds its `.gitconfig` to the global git
config, as its README asks.

The repositories are private, so each is fetched with its own GitHub deploy key held in the vault. A repository whose key is unset is skipped.
GitHub refuses the same deploy key on two repositories, so make one per repo.
One-time setup, on the controller (shown for claude-config):

```bash
ssh-keygen -t ed25519 -N '' -C welcome-claude-config -f ./deploy
# GitHub → cschlick/claude-config → Settings → Deploy keys → Add deploy key:
# paste deploy.pub, ticking "Allow write access" to push config changes from
# the machine. Not under your account's SSH keys — that would grant access to every repository.
{ echo 'claude_config_deploy_key: |'; sed 's/^/  /' deploy; }  # prints the vault entry
ansible-vault edit ansible/vault.yml   # paste it in; the | keeps the line breaks
#   claude_config_deploy_key: |
#     -----BEGIN OPENSSH PRIVATE KEY-----
#     ...
#     -----END OPENSSH PRIVATE KEY-----
shred -u ./deploy ./deploy.pub
```

To check where GitHub registered a key, `ssh -T -i <key> git@github.com`
greets a deploy key with the repository (`Hi cschlick/claude-config!`) and an
account key with just the username.

On each machine the keys land in `~/.ssh/` (`claude_config_deploy_key`,
`codex_config_deploy_key`, `devin_config_deploy_key`, `vscode_config_deploy_key`), and each checkout's `core.sshCommand` points at its
key, so a manual `git pull` works too — and `git push`, when the key has write
access.

> A write-enabled key in this public repository's vault lets anyone who breaks
> the vault password change that config, and its hooks and settings then run on
> every machine. Use a strong vault password.

- **Existing config directory.** If the tool has already run, the role checks
  the repository out around its runtime state (history, sessions,
  credentials). Any existing file the checkout would overwrite is moved to
  `~/.claude.pre-welcome-<timestamp>/` (or `~/.codex.…`), not deleted.
- **Local changes.** Edited tracked files or unpushed commits are left alone.
  The run reports that the checkout was not updated, and does not fail.

To sync just these: `./apply.sh --tags config_repos`.

## Bootstrapping a remote server

The remote must initially be reachable as `user` over SSH, with sudo access.

```bash
# On the controller:
brew install ansible                         # macOS
sudo apt install ansible-core openssh-client # Debian/Ubuntu

# Restore the vault password from your password manager:
install -d -m 700 ~/.config/welcome
install -m 600 /dev/null ~/.config/welcome/vault-password
nano ~/.config/welcome/vault-password

# Bootstrap the server:
./bootstrap-remote.sh user@SERVER_IP
```

Enter the server hostname when prompted, then optionally enter a Greasewood
invite token. The hostname is set before the server joins the mesh. Press Enter
at either prompt to keep the current hostname or skip joining.

After verifying Greasewood access, make SSH mesh-only and persist that setting:

```bash
./bootstrap-remote.sh user@SERVER_IP --mesh-only-ssh
```

The playbook continues locally on the server if SSH is interrupted. After
reconnecting, check its result:

```bash
ssh user@SERVER_IP 'sudo journalctl -u welcome-apply.service --no-pager'
```

The vault password stays on the controller. The server ends with SSH key-only
access for `user`; its existing password is not changed. Debian's packaged
Ghostty terminfo is also exposed system-wide as `xterm-ghostty`, so Ghostty
sessions work over SSH without a per-user `tic` command.

[ssh-workspace](https://github.com/cschlick/ssh-workspace) is installed to
`/usr/local/bin` as a client, for reaching *other* machines from this one — it
opens an SSH session attached to a persistent tmux or Screen workspace and
reconnects itself when the link drops. A host hardened by this playbook is
already a valid target for it without this, since the `packages` role installs
`screen`. Pin `ssh_workspace_ref` to a tag or commit to stop tracking upstream
`main`, or set `ssh_workspace_manage=false` to skip it.

## Applying to a fleet over SSH

`fleet.sh` applies the playbook to many hosts in one run, giving each host its
own profile, with **one vault password prompt** for the whole run.

Copy `fleet.conf.example` to `fleet.conf` (git-ignored — it names your hosts and
this repository is public) or to `~/.config/welcome/fleet.conf`:

```
silver              vmhost
panda               desktop
gw1                 router    ansible_port=2222
deploy@192.0.2.10   host
```

Then:

```bash
./fleet.sh list
```

```bash
./fleet.sh check
```

```bash
./fleet.sh apply --limit silver
```

`fleet.sh` prints which inventory source it chose and the full host->profile
table before doing anything, so a mistake in the file shows up before any
change is made. The config file is parsed and validated first: an unknown
profile, a duplicate host or a malformed line exits non-zero **before** the
vault password is even asked for.

### How one run covers several profiles

`apply.sh` selects a profile with `-e @profiles/<name>.yml`. An extra-var is
global to a run, so that mechanism can only ever express **one** profile — which
is why applying to a mixed fleet used to mean one run (and one password prompt)
per host.

`fleet.sh` instead generates a throwaway inventory in which each profile is a
**group** whose `group_vars` file *is* that profile, so every host picks up its
own profile's variables while a single `ansible-playbook` invocation covers them
all. One invocation is what makes one prompt possible: the password is typed
into Ansible's own prompt and never written to disk. `--limit profile_vmhost`
targets one profile's group; `--limit silver` targets one host.

Per-host overrides in the config file are restricted to `ansible_*` connection
settings. Role variables belong in a profile or in `ansible/local.yml`, where
`check` will show them, not buried in a host list.

### First runs do not belong here

A host's first run writes its firewall and network units for the first time, so
it belongs on the console or behind `bootstrap-remote.sh`. Add a host to
`fleet.conf` once it is already hardened.

### The network roles are held back

`networkd` and `resolved` are the only two roles that restart
`systemd-networkd`, which can drop the very link the run arrives over. Both
`check` and `apply` therefore hold them back, so the dry run predicts the real
one:

| Role | How | Why that one |
| --- | --- | --- |
| `networkd` | `--skip-tags networkd` | Restarts `systemd-networkd` when a unit changes — on a VM host, reconfiguring the bridge every guest crosses. |
| `resolved` | `-e resolved_apply=false` | Restarts `systemd-networkd` **unconditionally**, so under the default profile *every* apply would bounce the link, change or no change. |

The two are held back differently on purpose. `networkd_apply=false` looks like
the matching knob for the first, but it still **writes** the units and the
loopback-only `/etc/network/interfaces` stub, deferring an untested network
config to the next reboot — a worse failure than an immediate one, because
nobody is watching months later. A tag skip writes nothing, so the live and
on-disk config both stay exactly as they are.

`resolved` is the opposite case: only its last few tasks are dangerous (the
`/etc/resolv.conf` swap, then that restart), and `resolved_apply` gates exactly
those. Skipping the whole role would have thrown away its LLMNR/mDNS hardening
for nothing, so it still converges.

Converge networking from the console, or with `bootstrap-remote.sh`, which
detaches the run so a dead session cannot kill it half-done. `--with-network`
removes both guards — reasonable over a path that does not cross the link being
reconfigured, such as the mesh or a serial console.

The other restart-shaped roles are safe over SSH: `nftables` replaces its table
in a single transaction, so established connections survive, and the `ssh` role
*reloads* rather than restarts, so existing sessions are kept.

### Rotating a key

Rotation is expressed as *removing the key you name*, not as "delete everything
not in my list". Put the new key in `ssh_authorized_keys` and the old one in
`ssh_authorized_keys_absent`, both in the vault:

```yaml
ssh_authorized_keys:
  user: "ssh-ed25519 AAAA...new melvin"
ssh_authorized_keys_absent:
  user: "ssh-ed25519 AAAA...old melvin-2024"
```

```bash
./fleet.sh rotate-keys --limit silver
```

Then, once you have confirmed the new key works, across the fleet:

```bash
./fleet.sh rotate-keys
```

The install runs before the removal, so a host can never be left with neither
key. Only the `<type> <base64>` part has to match — the trailing comment is
ignored — and removing a key that is not present is not an error, so the
`_absent` entry can stay until the rotation has reached every host.

`ssh_authorized_keys_exclusive` still exists for the blunt case ("I do not know
what is in there, make it exactly this"), but it is off by default and is not
the rotation mechanism. It was once `true` in `group_vars/all.yml`, which meant
every routine apply deleted every key the vault did not list; a dry run against
a btrbk target showed it removing both the peer's login key and the restricted
forced-command key the snapshots travel over.

## Post-quantum SSH

Every profile enforces post-quantum key exchange in **both** directions, with
no classical fallback. The `ssh` role writes the server config and a
system-wide client drop-in at `/etc/ssh/ssh_config.d/10-welcome-hardening.conf`,
so this applies to inbound *and* outbound ssh on every managed host.

The offered algorithms are hybrids, strongest first:

| Algorithm | Construction | OpenSSH |
| --- | --- | --- |
| `mlkem768x25519-sha256` | FIPS 203 ML-KEM-768 + X25519 | >= 9.9 |
| `sntrup761x25519-sha512` | NTRU Prime + X25519 | >= 10.0 spelling |
| `sntrup761x25519-sha512@openssh.com` | same algorithm | >= 8.5 spelling |

Being hybrids, these are never weaker than the classical curve25519 they
replace: an attacker needs both a quantum break of the PQ half and a classical
break of X25519.

**There is deliberately no classical fallback.** A peer that cannot do PQ gets
`no matching key exchange method found`. An offered fallback is what a
downgrade attack reaches for, and it also hides which sessions were never
PQ-protected.

### What this breaks

A managed host **cannot ssh to any server older than OpenSSH 8.5** — Debian 11
and earlier, older network appliances, some hosted git forges. That is the
intended fail-closed behaviour, but it is a real operational change. Opt a host
out with `ssh_client_manage: false` (client only; the server stays PQ-only), or
add a classical algorithm to `ssh_kex_algorithms` if you accept the trade-off.

Clients needing to reach a managed host need OpenSSH >= 8.5. Notably,
**paramiko has no PQ key exchange at all**, so paramiko-based tools cannot
connect; Ansible's default `ssh` connection uses the OpenSSH binary and is
fine.

### Scope

This protects the **session key** against an adversary recording traffic now to
decrypt it after building a quantum computer. **Authentication here is still
classical** — host keys and user keys remain Ed25519/RSA.

Ciphers are **256-bit only** (`chacha20-poly1305@openssh.com`,
`aes256-gcm@openssh.com`). `aes128-gcm` is deliberately not offered: Grover's
algorithm notionally reduces AES-128 to ~2^64 work, making a 128-bit cipher the
one place this config would undercut its own post-quantum posture. That is a
margin argument, not a live weakness.

It also closes a gap seen in practice. **A client reorders ciphers by its own
preference**, and macOS ships `Ciphers ^aes128-gcm@openssh.com,...` in
`/etc/ssh/crypto.conf` — the `^` prepends it, and a Mac won `aes128-gcm` against
one of these hosts even though the server listed chacha20 first. Not offering it
is the only way the server decides. Narrowing is safe: `aes256-gcm@openssh.com`
landed in OpenSSH 6.2 and `chacha20-poly1305@openssh.com` in 6.5, so no client
that has `aes128-gcm` lacks both.

Post-quantum *signatures* do now exist in OpenSSH, as a composite
`mldsa44-ed25519` key type (ML-DSA-44 paired with Ed25519), but they are not
usable here yet and are deliberately not enabled:

- **Debian 13 ships OpenSSH 10.0**, which predates the key type. A managed host
  advertises `server-sig-algs=ssh-ed25519,sk-ssh-ed25519@openssh.com,`
  `sk-ecdsa-sha2-nistp256@openssh.com,rsa-sha2-512,rsa-sha2-256` — no ML-DSA.
- **The wire name changed between releases.** 10.4/10.5 used
  `ssh-mldsa44-ed25519@openssh.com`; 10.6 renamed it to `ssh-mldsa44-ed25519`
  and no longer accepts the old name, so a key generated on 10.4/10.5 stops
  working after that upgrade. Adopting it before Debian settles on a version
  would mean re-keying hosts.

So PQ key exchange is enforced and PQ authentication is not. Revisit when
Debian ships OpenSSH >= 10.6.

The role never names an algorithm blindly: it runs `ssh -Q kex` on the host,
intersects that with `ssh_kex_algorithms`, and **fails the run** if the
intersection is empty, rather than writing a config with no PQ algorithm. This
also sidesteps the two spellings of sntrup761 — naming one that a given
OpenSSH lacks makes `sshd` refuse to start.

### Verifying

On a managed host:

```bash
sshd -T | grep -i '^kexalgorithms'    # server
```

```bash
ssh -G example.com | grep -i '^kexalgorithms'    # client
```

To confirm a live session actually negotiated PQ:

```bash
ssh -v user@host true 2>&1 | grep 'kex: algorithm'
```

### macOS clients

macOS ships `/etc/ssh/crypto.conf -> crypto/apple.conf`, which sets
`KexAlgorithms ^ecdh-sha2-nistp256` — the `^` **prepends** NIST P-256, so an
unmodified Mac *prefers* classical even though it supports PQ. It still
connects to these hosts (PQ is all that is offered), but its other outbound
connections are classical by preference. To prefer PQ from a Mac, put this in
`~/.ssh/config`, which is parsed before any system file:

```
Host *
    KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com
```

## The desktop profile

The default `host` profile assumes nobody is sitting at the console: it
blacklists the audio, bluetooth and webcam kernel modules, strips the account
out of `audio`, `video`, `plugdev` and `netdev`, and moves networking off
NetworkManager. Applied to a machine running GNOME, that leaves a user locked
out of its own hardware on a box that may not come back on the network.

The `desktop` profile keeps every control that does not assume an empty
console:

```bash
WELCOME_PROFILE=desktop ./apply.sh               # on the machine itself
./bootstrap-remote.sh user@HOST --profile desktop # from a controller
```

It does **not** install GNOME. Install the desktop yourself (`apt install
gnome-core`, `tasksel`, …); the profile hardens around whatever is there.

It turns off the roles that would break a seated user: `module_blacklist`,
`group_prune`, `networkd` (NetworkManager owns the interfaces), `resolved`,
`disable_cups`, `disable_mdns` and `mounts` (the `noexec` `/tmp`). nftables
stays on, with 5353/udp opened so Avahi can discover printers and shares. Each
decision is commented in `ansible/profiles/desktop.yml`.

It also installs Visual Studio Code from Microsoft's apt repository
(`vscode_manage: true`), so it updates with every apply. The role stops the
`code` package from adding a second copy of that repository, which would
otherwise break `apt update` with conflicting `Signed-By` values.

VS Code runs through XWayland (`--ozone-platform=x11`), not as a native
Wayland client. Native Wayland on GNOME loses window state: maximized windows
on other workspaces come back unmaximized when you switch to them. The role
adds the flag through overrides of VS Code's launchers in
`/usr/local/share/applications/` and a `/usr/local/bin/code` wrapper, since
`~/.vscode/argv.json` cannot set it. Set `vscode_ozone_platform: ""` to go
back to native Wayland; the overrides are then removed.

No profile removes packages: the `packages` role installs and never purges.

## The VM host profile

For a headless box running libvirt/QEMU guests, typically administered through
Cockpit:

```bash
WELCOME_PROFILE=vmhost ./apply.sh -K
```

A VM host is headless, so unlike the desktop profile it keeps the module
blacklist, group pruning, cups and mDNS management. What it gives up is
welcome's opinion about networking, because the bridge and the guest traffic
crossing it are the reason the machine exists:

- **`resolved` is off.** The role points `/etc/resolv.conf` at the stub and then
  restarts `systemd-networkd` to re-push link DNS. That restart reconfigures the
  bridge every guest's traffic crosses, and the same swap-then-restart sequence
  has dropped DNS on a host in this fleet before.
- **`mounts` is off.** A 2G RAM-backed `/tmp` with `/var/tmp` bound onto it is
  memory taken from guests, and it counts against the same available-memory
  figure earlyoom triggers on.

The bridge itself **is** managed, through the networkd role's bridge mode:

```yaml
networkd_manage: true
networkd_bridge: br0
networkd_bridge_slaves: [eno1]   # hardware-specific; check per machine
```

This matters because the role's default unit matches `Name=en*` and asks for
DHCP — correct for a single-NIC server, wrong for a VM host whose NIC is a
bridge *port*. networkd applies the first matching `.network` in lexicographic
**filename** order, so whether that generic unit hijacks the NIC out of the
bridge depends on nothing but how the files happen to be named. Bridge mode
writes `10-<bridge>.netdev`, `10-<port>.network` and `20-<bridge>.network`, and
deletes the generic unit so there is no race left to lose.

Two things the role refuses rather than half-does: a bridge with an empty
`networkd_bridge_slaves`, and a port the host does not actually have. Both
produce a bridge with no uplink, which is a lockout rather than a
misconfiguration, so they fail before anything is written.

When adopting this on a host that already had hand-written units, the role
lists every `.network` it did not write, because a leftover that sorts earlier
keeps winning silently and the managed unit then has no effect. Remove the ones
that match a managed port — but **remove them in the same run that writes the
replacement, never before it**. Deleting a port's unit while nothing else
matches that port leaves the bridge with no uplink.

Every managed unit is written with `backup: true`, so a bad change leaves a
timestamped copy beside it on the host and can be restored without a rescue
image. (The backups end in `~`, so networkd ignores them.)

The first apply after adopting this does restart `systemd-networkd`, so pair it
with a reboot window; later applies skip the restart unless a unit actually
changed. On a host whose console is unreadable — a VM host with GPU
passthrough, for instance — apply with `-e networkd_apply=false` so the units
are only staged, then reboot while you are at the machine. SSH coming back is
the only signal you will get.

Unlike the router profile, **nftables stays managed.** The firewall is expressed
in role variables rather than ceded, so it is validated before being swapped in
and it travels with the repository:

```yaml
nftables_forward_interfaces: [br0]   # guests bridged onto the LAN
nftables_ssh_interfaces: [br0]       # plus gw-*, which the template always allows
nftables_interface_tcp_ports:        # a port on named interfaces only
  - interfaces: [br0]
    ports: [9090]
    comment: cockpit
```

`nftables_forward_interfaces` is the one that matters most. With an empty
forward chain the drop policy takes guest traffic, and an nftables drop is
final — it outranks libvirt's own accept rules in libvirt's own table.

`nftables_interface_tcp_ports` exists because `nftables_extra_tcp_ports` opens a
port on *every* interface, including the guest-facing ones. Cockpit's admin UI
should not be reachable from a VM. Note that the template always accepts SSH and
everything else on `gw-*`, so the mesh reaches Cockpit with no entry here — and
stays a way in if the interface list above is wrong.

Two behaviours to know before switching a hand-written firewall over to the
role: the role applies **no accept-side SSH rate limit** (crossing one falls
through to the drop policy and impedes legitimate reconnects — fail2ban handles
repeated failures instead), and it replaces only `table inet filter` rather than
running `flush ruleset`, so tables owned by libvirt, Greasewood or a container
runtime survive a reload.

## The router profile

> **Router profile status:** This is an untested, unfinished stub. Do not use it
> on an important router without console access, a verified backup, and careful
> review of a check-mode run.

The intended router profile preserves its firewall, interfaces, forwarding,
DNS, mounts, services, groups, and kernel modules:

```bash
./bootstrap-remote.sh user@ROUTER_IP --profile router
```
