#!/usr/bin/env bash
# Post-quantum readiness watch for one site. Read-only: it only opens
# connections from outside and reads what the server offers. It exits non-zero
# (and prints FAIL lines) when something has regressed, when a date below has
# passed, or when a third party that used to refuse the post-quantum hybrid key
# exchange now accepts it (so the written list can be updated).
#
# What it checks, and why, is written up in docs/post-quantum.md.
#
# Needs: bash, OpenSSL 3.5 or later (older versions cannot offer
# X25519MLKEM768, and every TLS probe would fail for the wrong reason), and the
# OpenSSH client tools (ssh, ssh-keyscan, ssh-keygen).
#
# Settings (environment variables):
#   PQ_WATCH_HOST        the site's hostname, e.g. tennis.example.org (required)
#   PQ_WATCH_SSH_HOST    host to probe for SSH; default PQ_WATCH_HOST;
#                        "none" skips the SSH checks
#   PQ_WATCH_SSH_PORT    default 22
#   PQ_WATCH_SSH_LOGIN   optional, e.g. root@tennis.example.org. When set, the
#                        script logs in with your own key and reads the key
#                        types in that account's authorized_keys. Leave unset
#                        in CI: it needs a private key.
#   PQ_WATCH_IP          4 or 6 to force an address family; default: either
#   PQ_WATCH_NOT_YET     space-separated third-party hosts known NOT to accept
#                        the hybrid yet; default list below
#   PQ_WATCH_DEADLINES   lines of "YYYY-MM-DD|what to do"; default list below
#   PQ_WATCH_TODAY       pretend today is this date (for testing the deadlines)
#
# Usage: PQ_WATCH_HOST=tennis.example.org scripts/pq-watch.sh

set -u

HOST="${PQ_WATCH_HOST:-}"
SSH_HOST="${PQ_WATCH_SSH_HOST:-$HOST}"
SSH_PORT="${PQ_WATCH_SSH_PORT:-22}"
SSH_LOGIN="${PQ_WATCH_SSH_LOGIN:-}"
TODAY="${PQ_WATCH_TODAY:-$(date -u +%Y-%m-%d)}"
HYBRID="X25519MLKEM768"
PROBE_TIMEOUT=20

# Third parties this project connects out to that refused a hybrid-only client
# when last checked (2026-12-31). We cannot change them; the script reports the
# day one of them starts accepting it.
default_not_yet="github.com api.github.com ghcr.io acme-v02.api.letsencrypt.org api.open-meteo.com"
NOT_YET="${PQ_WATCH_NOT_YET-$default_not_yet}"

# Dates after which someone has to look again. Reported, not verified against
# the vendors' own announcements: check before relying on them.
default_deadlines="2027-02-28|Let's Encrypt was reported to offer ML-DSA (Merkle Tree) certificates from February 2027: check whether Caddy can use them, then move this date.
2027-03-15|Browsers were reported to refuse chains with a P-256 CA key from today: re-read docs/post-quantum.md, re-check the waiting list, then move this date."
DEADLINES="${PQ_WATCH_DEADLINES-$default_deadlines}"

ip_flag=()
case "${PQ_WATCH_IP:-}" in
4) ip_flag=(-4) ;;
6) ip_flag=(-6) ;;
esac

fails=0
pass() { printf 'PASS  %s\n' "$*"; }
info() { printf 'INFO  %s\n' "$*"; }
fail() {
	printf 'FAIL  %s\n' "$*"
	fails=$((fails + 1))
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- tools -------------------------------------------------------------------

[ -n "$HOST" ] || {
	echo "FAIL  PQ_WATCH_HOST is not set" >&2
	exit 2
}
for tool in openssl ssh ssh-keyscan ssh-keygen timeout; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL  '$tool' is not installed" >&2
		exit 2
	}
done
ossl_version=$(openssl version | awk '{print $2}')
ossl_major=${ossl_version%%.*}
ossl_rest=${ossl_version#*.}
ossl_minor=${ossl_rest%%.*}
if [ "$ossl_major" -lt 3 ] || { [ "$ossl_major" -eq 3 ] && [ "$ossl_minor" -lt 5 ]; }; then
	echo "FAIL  OpenSSL $ossl_version cannot offer $HYBRID; 3.5 or later is needed" >&2
	exit 2
fi
info "date $TODAY, OpenSSL $ossl_version, $(ssh -V 2>&1 | cut -d, -f1)"

# --- TLS ---------------------------------------------------------------------

# tls HOST [s_client options...]: one handshake, all output on stdout.
tls() {
	local h=$1
	shift
	timeout "$PROBE_TIMEOUT" openssl s_client "${ip_flag[@]}" -connect "$h:443" -servername "$h" "$@" </dev/null 2>&1
}
# A handshake happened only if s_client printed a real cipher line.
handshake_ok() { grep -qE '^New, TLSv1\.[23], Cipher is [A-Z0-9_-]+' <<<"$1" && ! grep -q 'Cipher is (NONE)' <<<"$1"; }
group_of() { sed -n 's/^Negotiated TLS1.3 group: //p' <<<"$1" | head -1; }

# key_of FILE: prints "EC 384" or "RSA 4096" for a certificate.
key_of() {
	local text alg bits
	text=$(openssl x509 -in "$1" -noout -text 2>/dev/null)
	alg=$(sed -n 's/.*Public Key Algorithm: //p' <<<"$text" | head -1)
	bits=$(sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p' <<<"$text" | head -1)
	case "$alg" in
	id-ecPublicKey) echo "EC ${bits:-0}" ;;
	rsaEncryption) echo "RSA ${bits:-0}" ;;
	*) echo "${alg:-unknown} ${bits:-0}" ;;
	esac
}
# key_ok "EC 384": true for P-384/P-521, RSA 3072+, and anything that is
# neither (a post-quantum signature key, one day).
key_ok() {
	local alg=${1% *} bits=${1#* }
	case "$alg" in
	EC) [ "$bits" -ge 384 ] ;;
	RSA) [ "$bits" -ge 3072 ] ;;
	unknown) return 1 ;;
	*) return 0 ;;
	esac
}

out=$(tls "$HOST")
if ! handshake_ok "$out"; then
	fail "TLS $HOST: no handshake at all (site down, or the probe is broken); TLS checks skipped"
else
	g=$(group_of "$out")
	if [ "$g" = "$HYBRID" ]; then
		pass "TLS $HOST: default key exchange is $HYBRID"
	else
		fail "TLS $HOST: default key exchange is '${g:-not TLS 1.3}', expected $HYBRID"
	fi

	out=$(tls "$HOST" -groups "$HYBRID")
	if handshake_ok "$out" && [ "$(group_of "$out")" = "$HYBRID" ]; then
		pass "TLS $HOST: accepts a hybrid-only client"
	else
		fail "TLS $HOST: refused a client that offers only $HYBRID"
	fi

	tls "$HOST" -showcerts >"$tmp/chain.txt"
	awk -v dir="$tmp" '/-----BEGIN CERTIFICATE-----/{n++; on=1} on{print > (dir "/cert" n ".pem")} /-----END CERTIFICATE-----/{on=0}' "$tmp/chain.txt"
	count=$(find "$tmp" -name 'cert*.pem' | wc -l)
	if [ "$count" -lt 1 ]; then
		fail "TLS $HOST: could not read the certificate chain"
	else
		leaf="$tmp/cert1.pem"
		k=$(key_of "$leaf")
		if key_ok "$k"; then
			pass "TLS $HOST: the site's certificate key is $k"
		else
			fail "TLS $HOST: the site's certificate key is $k (want P-384 or RSA 3072+; Caddy: key_type p384)"
		fi
		if openssl x509 -in "$leaf" -noout -checkend $((14 * 86400)) >/dev/null 2>&1; then
			pass "TLS $HOST: certificate is valid for more than 14 days ($(openssl x509 -in "$leaf" -noout -enddate | cut -d= -f2))"
		else
			fail "TLS $HOST: certificate expires within 14 days; renewal is not working"
		fi
		i=2
		while [ "$i" -le "$count" ]; do
			c="$tmp/cert$i.pem"
			k=$(key_of "$c")
			name=$(openssl x509 -in "$c" -noout -subject 2>/dev/null | sed 's/^subject=//')
			if key_ok "$k"; then
				pass "TLS $HOST: CA in the served chain, $name: $k"
			else
				fail "TLS $HOST: CA in the served chain, $name: $k (browsers are reported to refuse P-256 CA keys from 2027-03-15)"
			fi
			i=$((i + 1))
		done
		[ "$count" -ge 2 ] || fail "TLS $HOST: the server sent no CA certificates, so the chain could not be checked"
	fi
fi

# --- third parties: tell us when they start accepting the hybrid --------------

for h in $NOT_YET; do
	out=$(tls "$h")
	if ! handshake_ok "$out"; then
		info "third party $h: could not connect at all; nothing learned"
		continue
	fi
	out=$(tls "$h" -groups "$HYBRID")
	if handshake_ok "$out" && [ "$(group_of "$out")" = "$HYBRID" ]; then
		fail "CHANGED third party $h now accepts $HYBRID: good news; take it off PQ_WATCH_NOT_YET and the list in docs/post-quantum.md"
	else
		info "third party $h still refuses a hybrid-only client (theirs to fix)"
	fi
done

# --- SSH ---------------------------------------------------------------------

# ssh_probe [ssh options...]: connect without logging in; debug output on stdout.
ssh_probe() {
	timeout "$PROBE_TIMEOUT" ssh "${ip_flag[@]}" -v -p "$SSH_PORT" \
		-o BatchMode=yes -o PreferredAuthentications=none \
		-o IdentitiesOnly=yes -o IdentityFile=/dev/null \
		-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null \
		"$@" "pq-watch@$SSH_HOST" true 2>&1
}

if [ "$SSH_HOST" = "none" ]; then
	info "SSH checks skipped (PQ_WATCH_SSH_HOST=none)"
else
	out=$(ssh_probe)
	kex=$(sed -n 's/^debug1: kex: algorithm: //p' <<<"$out" | head -1)
	hostalg=$(sed -n 's/^debug1: kex: host key algorithm: //p' <<<"$out" | head -1)
	if [ -z "$kex" ]; then
		fail "SSH $SSH_HOST: no key exchange at all (port closed, or the probe is broken); SSH checks skipped"
	else
		case "$kex" in
		mlkem768x25519-sha256 | sntrup761x25519-sha512*) pass "SSH $SSH_HOST: default key exchange is $kex" ;;
		*) fail "SSH $SSH_HOST: default key exchange is $kex, not a post-quantum hybrid" ;;
		esac
		case "$hostalg" in
		rsa-sha2-*) pass "SSH $SSH_HOST: host proves itself with $hostalg" ;;
		*) fail "SSH $SSH_HOST: host proves itself with '$hostalg' (want an RSA host key only)" ;;
		esac

		classical="curve25519-sha256,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group14-sha256,diffie-hellman-group16-sha512,diffie-hellman-group-exchange-sha256"
		out=$(ssh_probe -o "KexAlgorithms=$classical")
		if grep -q '^debug1: kex: algorithm: ' <<<"$out" && ! grep -q 'kex: algorithm: (no match)' <<<"$out"; then
			fail "SSH $SSH_HOST: still accepts a client with no post-quantum key exchange ($(sed -n 's/^debug1: kex: algorithm: //p' <<<"$out" | head -1))"
		elif grep -q 'no matching key exchange method' <<<"$out"; then
			pass "SSH $SSH_HOST: refuses a client with no post-quantum key exchange"
		else
			fail "SSH $SSH_HOST: the classical-only probe printed nothing usable; do not trust this run"
		fi

		for t in ed25519 ecdsa; do
			if timeout "$PROBE_TIMEOUT" ssh-keyscan "${ip_flag[@]}" -p "$SSH_PORT" -t "$t" "$SSH_HOST" 2>/dev/null | grep -q "^[^#]"; then
				fail "SSH $SSH_HOST: still offers a $t host key"
			else
				pass "SSH $SSH_HOST: offers no $t host key"
			fi
		done
		rsa=$(timeout "$PROBE_TIMEOUT" ssh-keyscan "${ip_flag[@]}" -p "$SSH_PORT" -t rsa "$SSH_HOST" 2>/dev/null | grep "^[^#]" | ssh-keygen -lf - 2>/dev/null | head -1)
		bits=${rsa%% *}
		if [ -n "$rsa" ] && [ "$bits" -ge 3072 ] 2>/dev/null; then
			pass "SSH $SSH_HOST: RSA host key, $bits bits"
		else
			fail "SSH $SSH_HOST: no RSA host key of 3072 bits or more (got '${rsa:-none}')"
		fi
	fi
fi

# Optional, from the operator's own machine: key types allowed to log in.
if [ -n "$SSH_LOGIN" ]; then
	keys=$(timeout 30 ssh "${ip_flag[@]}" -p "$SSH_PORT" -o BatchMode=yes "$SSH_LOGIN" 'cat ~/.ssh/authorized_keys 2>/dev/null' 2>/dev/null | grep -vE '^\s*(#|$)')
	if [ -z "$keys" ]; then
		fail "SSH login $SSH_LOGIN: could not read authorized_keys (login failed, or the file is empty)"
	else
		while IFS= read -r line; do
			[ -n "$line" ] || continue
			fp=$(ssh-keygen -lf - <<<"$line" 2>/dev/null)
			bits=${fp%% *}
			case "$fp" in
			*"(RSA)") if [ "$bits" -ge 3072 ]; then pass "SSH login $SSH_LOGIN: allowed key $fp"; else fail "SSH login $SSH_LOGIN: RSA key under 3072 bits: $fp"; fi ;;
			*) fail "SSH login $SSH_LOGIN: allowed key is not RSA: ${fp:-unreadable line}" ;;
			esac
		done <<<"$keys"
	fi
fi

# --- dates -------------------------------------------------------------------

while IFS='|' read -r day what; do
	[ -n "$day" ] || continue
	# YYYY-MM-DD compares correctly as text.
	if [[ "$TODAY" > "$day" || "$TODAY" == "$day" ]]; then
		fail "DATE $day reached: $what"
	else
		info "date $day not reached yet: $what"
	fi
done <<<"$DEADLINES"

# --- result ------------------------------------------------------------------

echo
if [ "$fails" -gt 0 ]; then
	echo "pq-watch: $fails problem(s) for $HOST"
	exit 1
fi
echo "pq-watch: all checks passed for $HOST"
