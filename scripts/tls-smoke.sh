#!/usr/bin/env bash
# TLS smoke test for the proxy.
#
# Boots the proxy against a local upstream and hammers the boring TLS
# handshake path (the cert callback) — the path where pingora-boringssl
# 5.3.0 segfaulted. Run this after touching boring/boring-sys/pingora.
#
# Usage: ./scripts/tls-smoke.sh (or: make tls-smoke)
# Env overrides: PROXY_BIN, HTTP_PORT, HTTPS_PORT, UPSTREAM_PORT, BURST_COUNT
set -euo pipefail

cd "$(dirname "$0")/.." || exit 1

PROXY_BIN="${PROXY_BIN:-./target/debug/proxy}"
HTTP_PORT="${HTTP_PORT:-18880}"
HTTPS_PORT="${HTTPS_PORT:-18443}"
UPSTREAM_PORT="${UPSTREAM_PORT:-13000}"
UPSTREAM_HOST="127.0.0.1:${UPSTREAM_PORT}"
BURST_COUNT="${BURST_COUNT:-100}"
PARALLEL_BURST="${PARALLEL_BURST:-20}"

WORK=".local/tls-smoke-work"
TLS_HOST="git.example.com"     # self_signed route
NO_TLS_HOST="test.example.com" # no-cert route
CERTS_DIR="$WORK/certs"
mkdir -p "$CERTS_DIR"

PROXY_PID=""
UPSTREAM_PID=""

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'; OFF=$'\033[0m'
failures=0

cleanup() {
	[ -n "$UPSTREAM_PID" ] && kill "$UPSTREAM_PID" 2>/dev/null
	[ -n "$PROXY_PID" ] && kill "$PROXY_PID" 2>/dev/null
	# pingora does a graceful shutdown on SIGTERM; don't wait for it
	sleep 0.5
	kill -9 "$UPSTREAM_PID" "$PROXY_PID" 2>/dev/null
}
trap cleanup EXIT

log() { printf '%s\n' "$1"; }
pass() { log "  ${GREEN}PASS${OFF} $1"; }
fail() {
	log "  ${RED}FAIL${OFF} $1"
	failures=$((failures + 1))
}
info() { log "  ${YELLOW}..${OFF} $1"; }

# proxy must still be running after every phase; a segfault shows up here
check_proxy_alive() {
	if kill -0 "$PROXY_PID" 2>/dev/null; then
		return 0
	fi
	fail "proxy process died (segfault?) — see $WORK/proxy.log"
	return 1
}

expect_cert_for_sni() {
	local host="$1" extra_args="${2:-}"
	local out
	if out=$(echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" \
		-servername "$host" $extra_args 2>/dev/null | openssl x509 -noout -text 2>/dev/null); then
		if echo "$out" | grep -q "DNS:$host"; then
			pass "TLS handshake for $host serves cert with SAN $host $extra_args"
		else
			fail "cert for SNI $host does not contain SAN $host $extra_args"
		fi
	else
		fail "TLS handshake for $host failed $extra_args"
		echo "$out" | head -5
	fi
}

handshake_once() {
	echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" \
		-servername "$TLS_HOST" 2>/dev/null | grep -q "BEGIN CERTIFICATE"
}

# ---------------------------------------------------------------- preflight
log ""
log "== preflight"

for tool in openssl curl python3; do
	if ! command -v "$tool" >/dev/null; then
		log "${RED}missing required tool: $tool${OFF}"
		exit 1
	fi
done
pass "openssl, curl, python3 available"

if ! ldd "$PROXY_BIN" 2>/dev/null; [ ! -x "$PROXY_BIN" ]; then
	info "building debug binary"
	cargo build --quiet
fi
if [ ! -x "$PROXY_BIN" ]; then
	log "${RED}no binary at $PROXY_BIN${OFF}"
	exit 1
fi
pass "binary at $PROXY_BIN"

# ------------------------------------------------------------------- config
cat > "$WORK/config.toml" <<EOF
[acme]
email = "smoke-test@example.com"

[[routes]]
host      = "$TLS_HOST"
upstream  = "$UPSTREAM_HOST"
cert_type = "self_signed"

[[routes]]
host      = "$NO_TLS_HOST"
upstream  = "$UPSTREAM_HOST"
cert_type = "none"
EOF
pass "test config written"

# --------------------------------------------------------------------- boot
log ""
log "== boot"

python3 -m http.server "$UPSTREAM_PORT" --bind 127.0.0.1 >/dev/null 2>&1 &
UPSTREAM_PID=$!

CONFIG_PATH="$WORK/config.toml" \
	CERT_DIR="$CERTS_DIR" \
	HTTP_PORT="$HTTP_PORT" \
	HTTPS_PORT="$HTTPS_PORT" \
	"$PROXY_BIN" >"$WORK/proxy.log" 2>&1 &
PROXY_PID=$!
pass "upstream on :$UPSTREAM_PORT, proxy on :$HTTP_PORT/:$HTTPS_PORT (pid $PROXY_PID)"

wait_port() {
	local port="$1" name="$2" tries=100
	for _ in $(seq "$tries"); do
		if nc -z 127.0.0.1 "$port" 2>/dev/null; then
			pass "$name listening on :$port"
			return 0
		fi
		sleep 0.1
	done
	fail "$name never started listening on :$port (see $WORK/proxy.log)"
	return 1
}
wait_port "$HTTPS_PORT" "https listener" || exit 1
wait_port "$HTTP_PORT" "http listener" || exit 1
wait_port "$UPSTREAM_PORT" "upstream" || exit 1

# --------------------------------------------------------- handshake battery
log ""
log "== handshake battery"

expect_cert_for_sni "$TLS_HOST"

info "negotiated TLS version: $(echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" -servername "$TLS_HOST" 2>&1 | grep -oE 'TLSv1\.[0-9]+' | head -1 || echo 'unknown')"

if openssl s_client -help 2>&1 | grep -q -- -tls1_2; then
	expect_cert_for_sni "$TLS_HOST" "-tls1_2"
else
	info "client has no -tls1_2 support, skipping"
fi

if openssl s_client -help 2>&1 | grep -q -- -tls1_3; then
	expect_cert_for_sni "$TLS_HOST" "-tls1_3"
else
	info "client has no -tls1_3 support, skipping"
fi

alpn_out=$(echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" \
	-servername "$TLS_HOST" -alpn h2 2>&1)
if echo "$alpn_out" | grep -qi "ALPN protocol: h2"; then
	pass "ALPN h2 negotiated (h2 enabled via enable_h2)"
else
	fail "ALPN h2 not negotiated"
fi

# cert must differ per SNI: SNI routing is live, not a single default cert
h2_fp=$(echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" -servername "$TLS_HOST" 2>/dev/null | openssl x509 -noout -fingerprint 2>/dev/null) || true
h1_fp=$(echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" -servername "test.example.com" 2>/dev/null | openssl x509 -noout -fingerprint 2>/dev/null) || true
if [ -n "$h2_fp" ] && [ "$h2_fp" != "$h1_fp" ]; then
	pass "different cert served per SNI"
else
	fail "same/no cert for both SNIs (cert routing broken)"
fi

# unknown SNI: callback bails, handshake must fail cleanly, proxy must survive
handshake_ok_unknown=0
{ echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" -servername "unknown.example.com" 2>/dev/null | grep -q "BEGIN CERTIFICATE"; } && handshake_ok_unknown=1 || true
if [ "$handshake_ok_unknown" -eq 0 ]; then
	pass "unknown SNI gets no certificate"
else
	info "unknown SNI received a certificate (verify this is intended)"
fi
check_proxy_alive || true

# no SNI at all: callback bails, proxy must survive
{ echo | openssl s_client -connect "127.0.0.1:$HTTPS_PORT" 2>/dev/null | grep -q "BEGIN CERTIFICATE"; } || true
check_proxy_alive || true

# ------------------------------------------------------------------- burst
log ""
log "== burst (${BURST_COUNT} sequential, ${PARALLEL_BURST} parallel — the 5.3.0 segfault catcher)"

for _ in $(seq "$BURST_COUNT"); do
	handshake_once || { fail "sequential burst handshake failed"; break; }
done
check_proxy_alive

seq 1 "$PARALLEL_BURST" | xargs -P 8 -I{} sh -c \
	'echo | openssl s_client -connect 127.0.0.1:'"$HTTPS_PORT"' -servername '"$TLS_HOST"' 2>/dev/null | grep -q "BEGIN CERTIFICATE"'
check_proxy_alive
pass "burst completed, proxy still alive"

# ---------------------------------------------------------------- e2e http
log ""
log "== end to end"

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
	--resolve "$TLS_HOST:$HTTPS_PORT:127.0.0.1" \
	--cacert "$CERTS_DIR/$TLS_HOST.self_signed.pem" \
	"https://$TLS_HOST:$HTTPS_PORT/")
if [ "$code" = "200" ]; then
	pass "HTTPS GET $TLS_HOST -> 200 (cert validates against self-signed CA)"
else
	fail "HTTPS GET $TLS_HOST -> $code, expected 200"
fi

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
	--resolve "$TLS_HOST:$HTTPS_PORT:127.0.0.1" -k \
	-H "Host: $NO_TLS_HOST" "https://$TLS_HOST:$HTTPS_PORT/")
if [ "$code" = "421" ]; then
	pass "HTTPS host/SNI mismatch -> 421"
else
	fail "host/SNI mismatch -> $code, expected 421"
fi

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$HTTP_PORT/" -H "Host: $NO_TLS_HOST")
if [ "$code" = "200" ]; then
	pass "plain HTTP non-TLS route -> 200"
else
	fail "plain HTTP non-TLS route -> $code, expected 200"
fi

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$HTTP_PORT/" -H "Host: $TLS_HOST")
if [ "$code" = "301" ]; then
	pass "plain HTTP TLS route -> 301 to https"
else
	fail "plain HTTP TLS route -> $code, expected 301"
fi

# ------------------------------------------------------------------- result
log ""
if [ "$failures" -eq 0 ]; then
	log "${GREEN}all smoke checks passed${OFF}"
else
	log "${RED}$failures smoke check(s) failed${OFF} — proxy log: $WORK/proxy.log"
fi
exit "$failures"
