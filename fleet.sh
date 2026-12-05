#!/usr/bin/env bash
# fleet.sh — run the hardening playbook (and ad-hoc checks) across a fleet of
# already-bootstrapped hosts, over SSH, with ONE vault password prompt per run.
#
# Two inventory sources:
#   static  a config file of "<ssh-target> <profile>" lines. Each host gets its
#           OWN profile — this is the only path that can do that.
#   vultr   inventory/vultr.yml, discovering running Vultr instances. Every
#           host gets the default "host" profile.
#
# The static file is used when one exists, else Vultr. Every run PRINTS which
# source it chose and the host->profile table before doing anything. Force a
# source with --conf FILE or --vultr.
#
# Global options, BEFORE the command:
#   --conf FILE      use this static host list
#   --vultr          use the dynamic Vultr inventory instead
#   --with-network   do NOT hold back the networkd/resolved roles (see THE
#                    NETWORK ROLES ARE HELD BACK, below)
#
# Static config file, first found of:
#   --conf FILE
#   $WELCOME_FLEET_CONF
#   ./fleet.conf                                      (git-ignored)
#   ${XDG_CONFIG_HOME:-~/.config}/welcome/fleet.conf
#
# Format — one host per line, whitespace separated, "#" starts a comment:
#   silver             vmhost
#   deploy@192.0.2.10  host
#   gw1                router   ansible_port=2222
#
# Profiles are the basenames of ansible/profiles/*.yml, plus the built-in
# "host". Each profile becomes an inventory GROUP whose group_vars IS that
# profile file. That indirection is the point: apply.sh passes a profile as
# `-e @profiles/X.yml`, and an extra-var is global to the run, so it could
# never give two hosts different profiles. Group vars are per-host.
#
# ONE vault prompt: a single ansible-playbook invocation covers every host, so
# the password is typed once and is never written to disk. Sources, in order:
# ANSIBLE_VAULT_PASSWORD_FILE, ~/.config/welcome/vault-password, ./.vault_pass,
# then an interactive prompt.
#
# Commands (extra args after the command pass straight through to ansible):
#   list                 show the host->profile table and the resolved groups
#   ping                 connectivity check (are they reachable as user?)
#   check                DRY RUN of site.yml (--check --diff) — start here
#   apply                apply to an already-hardened fleet
#   rotate-keys          apply only the ssh role (--tags ssh)
#   help                 this message
#
# Examples:
#   ./fleet.sh list
#   ./fleet.sh check                              # dry-run the whole file
#   ./fleet.sh apply --limit silver               # one host first
#   ./fleet.sh apply --limit profile_vmhost       # or one profile's group
#   ./fleet.sh apply                              # ...then everything
#   ./fleet.sh apply --forks 1                    # serialise the task stream
#   # SSH key rotation. Put the new key in ssh_authorized_keys and the old one
#   # in ssh_authorized_keys_absent (both in the encrypted vault.yml), then:
#   ./fleet.sh rotate-keys --limit silver         # 1. one host, confirm the new key works
#   ./fleet.sh rotate-keys                        # 2. the rest of the fleet
#   # Install runs before removal, so a host is never left with neither key.
#
# THE NETWORK ROLES ARE HELD BACK. networkd and resolved are the only two roles
# that restart systemd-networkd, which can drop the very link this run arrives
# over:
#   networkd  restarts it when a unit changed — on a VM host that reconfigures
#             the bridge every guest crosses. SKIPPED outright, so nothing is
#             written and nothing is deferred to the next boot.
#   resolved  restarts it UNCONDITIONALLY, so with the default profile EVERY
#             apply would bounce the link, change or no change. Run with
#             resolved_apply=false, which gates the resolv.conf swap and that
#             restart while still converging its LLMNR/mDNS hardening.
# This applies to `check` too, so the dry run predicts what `apply` does.
# Converge networking from the console or with bootstrap-remote.sh, which
# detaches so a dead session cannot kill the run half-done. `--with-network`
# removes both guards if you accept the risk (over a path that does not cross
# the link being reconfigured — the mesh, or a serial/virsh console).
#
# The other restart-shaped roles are safe over SSH: nftables REPLACES its table
# in one transaction, so established connections survive, and ssh RELOADS rather
# than restarts, so sessions persist.
#
# A host's FIRST run still belongs on the console or via bootstrap-remote.sh,
# not here — that run writes the firewall and network units for the first time.
# This script is for routine re-application afterwards.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$ROOT/$(basename "${BASH_SOURCE[0]}")"   # absolute path (we cd away below)
cd "$ROOT/ansible"

# Print the header comment block (everything between the shebang and the code).
usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,"");print;next} {exit}' "$SELF"; }

# --- global options, before the command ------------------------------------
CONF=""
FORCE_VULTR=0
WITH_NETWORK=0
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    --conf)
      [ "$#" -ge 2 ] || { echo "fleet.sh: --conf needs a file" >&2; exit 2; }
      CONF="$2"; shift 2 ;;
    --conf=*) CONF="${1#--conf=}"; shift ;;
    --vultr)  FORCE_VULTR=1; shift ;;
    --with-network) WITH_NETWORK=1; shift ;;
    *) break ;;
  esac
done

# Resolve the command FIRST so `help` / typos don't require any auth set-up.
cmd="${1:-help}"; shift || true
case "$cmd" in
  help|-h|--help) usage; exit 0 ;;
  list|ping|check|apply|rotate-keys) ;;   # known commands — fall through to auth
  *) echo "fleet.sh: unknown command '$cmd'" >&2; echo >&2; usage; exit 2 ;;
esac

# --- inventory source ------------------------------------------------------
# A static config file wins when one exists, because naming hosts explicitly is
# the safer default; --vultr forces the dynamic inventory. Either way the choice
# is PRINTED, so it is never a silent surprise.
if [ "$FORCE_VULTR" = 0 ] && [ -z "$CONF" ]; then
  for candidate in \
    "${WELCOME_FLEET_CONF:-}" \
    "$ROOT/fleet.conf" \
    "${XDG_CONFIG_HOME:-$HOME/.config}/welcome/fleet.conf"; do
    [ -n "$candidate" ] && [ -r "$candidate" ] || continue
    CONF="$candidate"
    break
  done
fi
if [ "$FORCE_VULTR" = 1 ]; then
  CONF=""
elif [ -n "$CONF" ] && [ ! -r "$CONF" ]; then
  echo "fleet.sh: cannot read config file: $CONF" >&2
  exit 2
fi

USING_STATIC=0
if [ -n "$CONF" ]; then
  USING_STATIC=1
  # mktemp -d is 0700, so the generated host list is not world-readable.
  GEN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/welcome-fleet.XXXXXX")"
  trap 'rm -rf "$GEN_DIR"' EXIT INT TERM
  echo "==> inventory: static ($CONF)" >&2
  # The generator prints the host->profile table, and exits non-zero on an
  # unknown profile, a duplicate host or a malformed line. Running it BEFORE
  # any auth set-up means a typo costs no password prompt.
  python3 "$ROOT/ansible/fleet-inventory.py" "$CONF" "$GEN_DIR" "$ROOT/ansible/profiles" >&2
  INV="$GEN_DIR/hosts.yml"
else
  echo "==> inventory: vultr (dynamic; every host gets the 'host' profile)" >&2
  INV="inventory/vultr.yml"
fi

# --- encrypted variables + Vultr auth wiring -------------------------------
ARGS=()
VAULT_NEEDED=0
# `list` only enumerates hosts, so it does NOT load the encrypted generic vars.
# Loading them would make a harmless listing prompt for the vault password.
if [ -f vault.yml ] && [ "$cmd" != list ]; then
  ARGS+=(-e @vault.yml)
  VAULT_NEEDED=1
fi
# The Vultr API key is only needed to RESOLVE the dynamic inventory. A static
# config file names its hosts outright, so demanding the key there would block
# a run that has no use for it.
if [ -f inventory/vault.yml ]; then
  ARGS+=(-e @inventory/vault.yml)
  VAULT_NEEDED=1
elif [ "$USING_STATIC" = 0 ] && [ -z "${VULTR_API_KEY:-}" ]; then
  echo "fleet.sh: no inventory/vault.yml and VULTR_API_KEY is unset." >&2
  echo "          Set up the vaulted key (see README) or 'export VULTR_API_KEY=...'." >&2
  exit 1
fi

if [ "$VAULT_NEEDED" = 1 ] && [ -z "${ANSIBLE_VAULT_PASSWORD_FILE:-}" ]; then
  WELCOME_VAULT_PASSWORD_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/welcome/vault-password"
  if [ -r "$WELCOME_VAULT_PASSWORD_FILE" ]; then
    export ANSIBLE_VAULT_PASSWORD_FILE="$WELCOME_VAULT_PASSWORD_FILE"
  elif [ -r "$ROOT/.vault_pass" ]; then
    export ANSIBLE_VAULT_PASSWORD_FILE="$ROOT/.vault_pass"
  else
    ARGS+=(--ask-vault-pass)
  fi
fi

# The two roles that can drop the link this run arrives over, held back for BOTH
# `check` and `apply` so the dry run predicts the real one.
#
# They are held back DIFFERENTLY, because the hazards differ:
#
#   networkd  --skip-tags, a hard skip. `networkd_apply=false` would be the
#             obvious knob, but it still WRITES the units and the loopback-only
#             /etc/network/interfaces stub — deferring an untested network
#             config to the next reboot, which is a worse failure than an
#             immediate one: nobody is watching months later. Skipping writes
#             nothing, so live and on-disk config both stay as they are.
#
#   resolved  `resolved_apply=false`, not a skip. Only its LAST few tasks are
#             dangerous (the resolv.conf swap, then an UNCONDITIONAL
#             systemd-networkd restart — so with the default profile every
#             apply would bounce the link, change or no change), and that var
#             gates exactly those. Its LLMNR/mDNS hardening still converges,
#             which a tag skip would have thrown away for nothing.
#
# Ansible ACCUMULATES repeated --skip-tags (verified with --list-tags), so a
# --skip-tags of your own in the trailing args adds to this, not replaces it.
# An -e of your own, however, WINS — later extra-vars override earlier ones --
# so `-e resolved_apply=true` is a second way to opt back in, per-run.
NET_SKIP=()
if [ "$WITH_NETWORK" = 0 ]; then
  NET_SKIP=(--skip-tags networkd -e resolved_apply=false)
  case "$cmd" in
    check|apply)
      echo "==> holding back the network roles: networkd is skipped, and" >&2
      echo "    resolved runs with resolved_apply=false. Both restart" >&2
      echo "    systemd-networkd, which can drop this SSH session." >&2
      echo "    Converge networking from the console, or pass --with-network." >&2 ;;
  esac
fi

# ${A[@]+"${A[@]}"} and not "${A[@]}": under `set -u`, bash 3.2 — which is what
# /bin/bash still is on macOS — treats an EMPTY array expansion as an unbound
# variable and aborts. Both arrays here can legitimately be empty.
case "$cmd" in
  list)        CMD=(ansible-inventory -i "$INV" ${ARGS[@]+"${ARGS[@]}"} --graph) ;;   # table already printed above
  ping)        CMD=(ansible          -i "$INV" ${ARGS[@]+"${ARGS[@]}"} all -m ansible.builtin.ping) ;;
  check)       CMD=(ansible-playbook -i "$INV" ${ARGS[@]+"${ARGS[@]}"} site.yml --check --diff ${NET_SKIP[@]+"${NET_SKIP[@]}"}) ;;
  apply)       CMD=(ansible-playbook -i "$INV" ${ARGS[@]+"${ARGS[@]}"} site.yml ${NET_SKIP[@]+"${NET_SKIP[@]}"}) ;;
  # --tags ssh already excludes the network roles; no skip needed.
  rotate-keys) CMD=(ansible-playbook -i "$INV" ${ARGS[@]+"${ARGS[@]}"} site.yml --tags ssh) ;;
esac

# Built as an array and RUN rather than exec'd: exec replaces this shell, which
# would discard the EXIT trap and leave the generated inventory — your host
# list — behind in TMPDIR.
status=0
"${CMD[@]}" "$@" || status=$?
exit "$status"
