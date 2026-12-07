#!/bin/bash
#
# cpam-edge.sh - Let only Cloudflare reach the web ports, and only the LAN reach SSH
#
# Usage: ./cpam-edge.sh [--dry-run] [--list] [--remove] [--help]
#   --dry-run   Print the ruleset and validate it without loading it
#   --list      Show the loaded table and whether its sets match cloudflare.ips
#   --remove    Delete the table (opens 80/443 to every source again)
#
# The router forwards 443 to this host for every source address, so without
# this anyone who finds the public IP can talk to nginx directly: they get the
# origin certificate, and they skip Cloudflare Access by simply sending a
# Cf-Access-Jwt-Assertion header of their own. Here 80/443 are dropped unless
# the packet comes from a Cloudflare range or a private (LAN/docker) address.
#
# The ranges are read from nginx/conf-available/cloudflare.ips, the file
# update-cloudflare-ips.sh keeps current, so there is one list to maintain;
# that script re-runs this one whenever the ranges change.
#
# It owns exactly one nftables table and replaces it atomically. It must never
# be wired into /etc/nftables.conf: that file starts with `flush ruleset`,
# which would also wipe Docker's and fail2ban's tables.
#

set -euo pipefail

# =============================================================================
# Configuration
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RANGES_FILE="${SCRIPT_DIR}/../nginx/conf-available/cloudflare.ips"

TABLE="cpam_edge"
WAN_IF="eno1"

# Ports only Cloudflare (and local networks) may reach
WEB_PORTS="80, 443"

# SSH is reached through the cloudflared tunnel (ssh.cpam.tv, behind Cloudflare
# Access), which connects to sshd over loopback. Direct connections are only
# for break-glass from local networks.
SSH_PORT="22"

# Never arrive from the internet through the NAT, so safe to allow outright:
# the LAN, the other routed internal subnets and the docker bridges.
LOCAL_V4="10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16"
LOCAL_V6="fe80::/10, fc00::/7"

# Same floors as update-cloudflare-ips.sh: refuse to load a near-empty set,
# which would cut every vhost off from Cloudflare.
MIN_V4=10
MIN_V6=4

LOG_FILE="/home/plex/cpam-edge.log"

# =============================================================================
# Helpers
# =============================================================================

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$msg"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

usage() {
    echo "Usage: $0 [--dry-run] [--list] [--remove] [--help]"
    echo
    echo "Options:"
    echo "  --dry-run   Print the ruleset and validate it without loading it"
    echo "  --list      Show the loaded table and whether its sets match cloudflare.ips"
    echo "  --remove    Delete the table (opens 80/443 to every source again)"
    echo "  --help      Show this help"
}

# nft needs root; cron runs this as plex, systemd as root.
nft_root() {
    if [[ $EUID -eq 0 ]]; then
        nft "$@"
    else
        sudo -n nft "$@"
    fi
}

# Print the ranges of one family from cloudflare.ips, one per line.
# $1 = 4 or 6
ranges() {
    local all
    all="$(grep -oE '^set_real_ip_from +[0-9a-fA-F:.]+/[0-9]+' "$RANGES_FILE" | awk '{print $2}')"
    if [[ "$1" == "6" ]]; then
        grep ':' <<< "$all" || true
    else
        grep -v ':' <<< "$all" || true
    fi
}

# =============================================================================
# Arguments
# =============================================================================

DRY_RUN=false
MODE="apply"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true ;;
        --list)    MODE="list" ;;
        --remove)  MODE="remove" ;;
        --help|-h) usage; exit 0 ;;
        *)         echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [[ ! -r "$RANGES_FILE" ]]; then
    log "ERROR: cannot read ${RANGES_FILE}"
    exit 1
fi

V4="$(ranges 4 | sort -u)"
V6="$(ranges 6 | sort -u)"
N4="$(grep -c . <<< "$V4" || true)"
N6="$(grep -c . <<< "$V6" || true)"

# =============================================================================
# --list / --remove
# =============================================================================

if [[ "$MODE" == "list" ]]; then
    if ! nft_root list table inet "$TABLE" 2>/dev/null; then
        echo "table inet ${TABLE} is NOT loaded - 80/443 are open to every source"
        exit 1
    fi
    LOADED="$(nft_root -j list table inet "$TABLE" \
        | jq -r '.nftables[] | .set? | select(.name == "cf4" or .name == "cf6") | .elem[]?
                 | "\(.prefix.addr)/\(.prefix.len)"' | sort -u)"
    WANT="$(printf '%s\n%s\n' "$V4" "$V6" | grep . | sort -u)"
    echo
    if [[ "$LOADED" == "$WANT" ]]; then
        echo "sets match cloudflare.ips (${N4} v4, ${N6} v6)"
    else
        echo "sets DIFFER from cloudflare.ips - re-run $0"
        diff <(echo "$LOADED") <(echo "$WANT") || true
        exit 1
    fi
    exit 0
fi

if [[ "$MODE" == "remove" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
        log "DRY RUN MODE - would delete table inet ${TABLE}"
        exit 0
    fi
    nft_root delete table inet "$TABLE" 2>/dev/null || true
    log "removed table inet ${TABLE} - 80/443 are open to every source"
    exit 0
fi

# =============================================================================
# Build and load
# =============================================================================

if (( N4 < MIN_V4 || N6 < MIN_V6 )); then
    log "ERROR: only ${N4} v4 / ${N6} v6 ranges in ${RANGES_FILE} (need ${MIN_V4}/${MIN_V6}) - not loading"
    exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
RULESET="${TMP_DIR}/cpam-edge.nft"

# Declaring the table before deleting it makes the delete safe on first run;
# the whole file is one transaction, so there is no window with no rules.
cat > "$RULESET" <<EOF
table inet ${TABLE}
delete table inet ${TABLE}

table inet ${TABLE} {
    set cf4 {
        type ipv4_addr
        flags interval
        elements = { $(paste -sd, <<< "$V4") }
    }

    set cf6 {
        type ipv6_addr
        flags interval
        elements = { $(paste -sd, <<< "$V6") }
    }

    chain input {
        # Policy stays accept: this table only ever removes traffic to the
        # ports below, so Docker, Plex and everything on the LAN are untouched.
        type filter hook input priority filter; policy accept;

        iifname "${WAN_IF}" tcp dport { ${WEB_PORTS} } ip saddr @cf4 accept
        iifname "${WAN_IF}" tcp dport { ${WEB_PORTS} } ip6 saddr @cf6 accept
        iifname "${WAN_IF}" tcp dport { ${WEB_PORTS} } ip saddr { ${LOCAL_V4} } accept
        iifname "${WAN_IF}" tcp dport { ${WEB_PORTS} } ip6 saddr { ${LOCAL_V6} } accept

        # Drop rather than reject, so the ports read as filtered, not closed.
        iifname "${WAN_IF}" tcp dport { ${WEB_PORTS} } counter drop

        # SSH: local networks only. Sessions that are already open keep
        # working, so loading this never cuts off the shell that ran it.
        iifname "${WAN_IF}" tcp dport ${SSH_PORT} ip saddr { ${LOCAL_V4} } accept
        iifname "${WAN_IF}" tcp dport ${SSH_PORT} ip6 saddr { ${LOCAL_V6} } accept
        iifname "${WAN_IF}" tcp dport ${SSH_PORT} ct state established,related accept
        iifname "${WAN_IF}" tcp dport ${SSH_PORT} counter drop
    }
}
EOF

if ! nft_root -c -f "$RULESET"; then
    log "ERROR: nft rejected the generated ruleset - nothing loaded"
    exit 1
fi

if [[ "$DRY_RUN" == "true" ]]; then
    log "DRY RUN MODE - ruleset is valid, not loading it"
    cat "$RULESET"
    exit 0
fi

nft_root -f "$RULESET"
log "loaded table inet ${TABLE}: ports ${WEB_PORTS} limited to ${N4} v4 + ${N6} v6 Cloudflare ranges and local networks; ${SSH_PORT} to local networks"
