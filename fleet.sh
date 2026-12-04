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
#   # SSH key rotation (after editing encrypted vault.yml):
#   ./fleet.sh rotate-keys --limit silver                             # 1. add new key, test
#   ./fleet.sh rotate-keys -e ssh_authorized_keys_exclusive=true      # 2. drop the old key
#
# Safety: a host's FIRST run belongs on the console or via bootstrap-remote.sh,
# not here — that run writes the firewall and network units for the first time.
# This script is for routine re-application afterwards. Even then, an SSH run
# is not risk-free: the networkd role restarts systemd-networkd when a unit
# changes, which can drop the link it is reached over. `check` first, and
# prefer bootstrap-remote.sh (which detaches, so a dead session cannot kill the
# run) for anything touching networkd, nftables or the SSH port.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$ROOT/$(basename "${BASH_SOURCE[0]}")"   # absolute path (we cd away below)
cd "$ROOT/ansible"

# Print the header comment block (everything between the shebang and the code).
usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,"");print;next} {exit}' "$SELF"; }

# --- global options, before the command ------------------------------------
CONF=""
FORCE_VULTR=0
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    --conf)
      [ "$#" -ge 2 ] || { echo "fleet.sh: --conf needs a file" >&2; exit 2; }
      CONF="$2"; shift 2 ;;
    --conf=*) CONF="${1#--conf=}"; shift ;;
    --vultr)  FORCE_VULTR=1; shift ;;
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

# Built as an array and RUN rather than exec'd: exec replaces this shell, which
# would discard the EXIT trap and leave the generated inventory -- your host
# list -- behind in TMPDIR.
case "$cmd" in
  list)        CMD=(ansible-inventory -i "$INV" "${ARGS[@]}" --graph) ;;   # table already printed above
  ping)        CMD=(ansible          -i "$INV" "${ARGS[@]}" all -m ansible.builtin.ping) ;;
  check)       CMD=(ansible-playbook -i "$INV" "${ARGS[@]}" site.yml --check --diff) ;;
  apply)       CMD=(ansible-playbook -i "$INV" "${ARGS[@]}" site.yml) ;;
  rotate-keys) CMD=(ansible-playbook -i "$INV" "${ARGS[@]}" site.yml --tags ssh) ;;
esac

status=0
"${CMD[@]}" "$@" || status=$?
exit "$status"
