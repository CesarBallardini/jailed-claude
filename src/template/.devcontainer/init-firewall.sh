#!/usr/bin/env bash
# jailed-claude: outbound allow-list firewall. Written by jail.ps1; do not edit.
# Runs as root (through sudo) at every container start. Everything not allowed is refused:
# only DNS to the configured resolvers, GitHub's published ranges, and the hosts listed in
# /etc/jail/allowed-domains.txt are reachable. The Docker host itself is not.
set -euo pipefail
IFS=$'\n\t'

readonly DOMAINS_FILE=/etc/jail/allowed-domains.txt
readonly ALLOWED_SET=jail-allowed
readonly IPV4_RE='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
readonly CIDR4_RE='^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
readonly DOMAIN_RE='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'

log() { printf 'init-firewall: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must run as root"

# Docker's embedded DNS server (127.0.0.11) works through NAT rules inside this network
# namespace; keep them across the flush below.
docker_dns_rules="$(iptables-save -t nat | grep '127\.0\.0\.11' || true)"

iptables -P INPUT ACCEPT
iptables -P FORWARD ACCEPT
iptables -P OUTPUT ACCEPT
for table in filter nat mangle; do
    iptables -t "$table" -F
    iptables -t "$table" -X
done
ipset destroy "$ALLOWED_SET" 2>/dev/null || true

if [ -n "$docker_dns_rules" ]; then
    iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
    iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
    printf '%s\n' "$docker_dns_rules" | xargs -L 1 iptables -t nat
fi

# Build the allow-list while the network is still open.
ipset create "$ALLOWED_SET" hash:net

github_meta="$(curl -fsS --max-time 20 https://api.github.com/meta)" \
    || die "cannot fetch GitHub's address ranges from https://api.github.com/meta"
jq -e '.web and .api and .git' >/dev/null <<<"$github_meta" \
    || die "GitHub's meta response lacks the web, api or git ranges"
github_ranges="$(jq -r '(.web + .api + .git)[] | select(contains(":") | not)' <<<"$github_meta" \
    | aggregate -q)"
for cidr in $github_ranges; do
    [[ "$cidr" =~ $CIDR4_RE ]] || die "unexpected range from GitHub: $cidr"
    ipset add "$ALLOWED_SET" "$cidr" -exist
done
log "allowed GitHub ($(wc -l <<<"$github_ranges") ranges)"

[ -r "$DOMAINS_FILE" ] || die "cannot read $DOMAINS_FILE"
while IFS= read -r line || [ -n "$line" ]; do
    domain="${line%%#*}"
    domain="${domain//[[:space:]]/}"
    [ -n "$domain" ] || continue
    [[ "$domain" =~ $DOMAIN_RE ]] || die "invalid host name in $DOMAINS_FILE: $domain"
    addresses="$(dig +short +time=5 +tries=2 A "$domain" | grep -E "$IPV4_RE" || true)"
    [ -n "$addresses" ] || die "no IPv4 address for $domain"
    for address in $addresses; do
        ipset add "$ALLOWED_SET" "$address" -exist
    done
    log "allowed $domain"
done <"$DOMAINS_FILE"

# Loopback, replies to our own connections, and DNS to the resolvers in resolv.conf only.
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
while IFS=' ' read -r keyword resolver _; do
    [ "$keyword" = nameserver ] || continue
    [[ "$resolver" =~ $IPV4_RE ]] || continue
    iptables -A OUTPUT -d "$resolver" -p udp --dport 53 -j ACCEPT
    iptables -A OUTPUT -d "$resolver" -p tcp --dport 53 -j ACCEPT
done < <(tr '\t' ' ' </etc/resolv.conf)
iptables -A OUTPUT -m set --match-set "$ALLOWED_SET" dst -j ACCEPT

iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP
# Refuse instead of silently dropping, so a blocked connection fails at once.
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# IPv6: nothing is allowed but loopback.
if ip6tables -L -n >/dev/null 2>&1; then
    ip6tables -P INPUT ACCEPT
    ip6tables -P OUTPUT ACCEPT
    ip6tables -F
    ip6tables -X
    ip6tables -A INPUT -i lo -j ACCEPT
    ip6tables -A OUTPUT -o lo -j ACCEPT
    ip6tables -P INPUT DROP
    ip6tables -P FORWARD DROP
    ip6tables -P OUTPUT DROP
elif [ -n "$(ip -6 addr show scope global 2>/dev/null)" ]; then
    die "the container has IPv6 addresses but ip6tables does not work"
fi

# Self-test: a host outside the list must be refused, the Claude API must answer.
if curl -fsS --max-time 5 -o /dev/null https://example.com 2>/dev/null; then
    die "self-test failed: https://example.com is reachable"
fi
curl -sS --max-time 10 -o /dev/null https://api.anthropic.com \
    || die "self-test failed: https://api.anthropic.com is not reachable"
log "firewall active"
