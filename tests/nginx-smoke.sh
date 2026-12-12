#!/usr/bin/env bash
# Exercise a freshly built nginx using a temporary TLS server on loopback.
set -Eeuo pipefail

if [[ $# -ne 1 || ! -f "$1" || ! -x "$1" ]]; then
  printf 'Usage: %s /path/to/objs/nginx\n' "$0" >&2
  exit 1
fi

nginx="$(realpath -- "$1")"
test_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/nginx-smoke.XXXXXXXX")"
server_pid=

cleanup() {
  local status=$?
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if (( status != 0 )) && [[ -f "$work/nginx.log" ]]; then
    cat "$work/nginx.log" >&2
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT

"$nginx" -V
needed="$(readelf -d "$nginx")"
if grep -Eq 'NEEDED.*lib(ssl|crypto)\.so' <<< "$needed"; then
  printf 'Expected nginx to link its TLS libraries statically.\n' >&2
  exit 1
fi

if ! openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 \
    -addext subjectAltName=IP:127.0.0.1 \
    -keyout "$work/key.pem" -out "$work/cert.pem" >"$work/cert.log" 2>&1; then
  cat "$work/cert.log" >&2
  exit 1
fi

# The HTTP/3 client can run in a Linux Docker container when the host curl
# lacks QUIC support. Only the public test certificate is mounted.
curl_cmd=(curl)
ca_cert="$work/cert.pem"
if [[ -n "${CURL_IMAGE:-}" ]]; then
  # The container can run under a different UID and the certificate is public.
  chmod a+r "$work/cert.pem"
  ca_cert=/nginx-smoke-cert.pem
  curl_cmd=(docker run --rm --network host
    --mount "type=bind,source=$work/cert.pem,target=$ca_cert,readonly"
    "$CURL_IMAGE")
fi
curl_info="$("${curl_cmd[@]}" -q --version)"
for feature in HTTP2 HTTP3 brotli; do
  if ! grep -Eq "^Features:.*[[:space:]]$feature([[:space:]]|$)" <<< "$curl_info"; then
    printf 'Smoke tests require a curl build with %s support.\n' "$feature" >&2
    exit 1
  fi
done

# Reserve a TCP port and check the same UDP port before handing it to nginx.
# The large, uncompressed response spans all three TLS record sizes.
port="$(python3 - "$work" <<'PY'
from pathlib import Path
import errno
import socket
import sys

www = Path(sys.argv[1]) / "www"
www.mkdir()
(www / "record-test.bin").write_bytes(b"0123456789abcdef" * 100000)
(www / "brotli.txt").write_text("Brotli round trip test\n" * 100)

for _ in range(10):
    with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
        tcp.bind(("127.0.0.1", 0))
        address = tcp.getsockname()
        try:
            udp.bind(address)
        except OSError as exc:
            if exc.errno != errno.EADDRINUSE:
                raise
        else:
            print(address[1])
            break
else:
    sys.exit("Unable to find a free loopback TCP and UDP port")
PY
)"

# Place every runtime path under the temporary prefix so the server can run
# unprivileged with either build's compiled-in defaults.
cat > "$work/nginx.conf" <<CONF
daemon off;
master_process off;
error_log stderr warn;
pid nginx.pid;
lock_file nginx.lock;
events {}
http {
    access_log off;
    client_body_temp_path client_temp;
    proxy_temp_path proxy_temp;
    fastcgi_temp_path fastcgi_temp;
    scgi_temp_path scgi_temp;
    uwsgi_temp_path uwsgi_temp;

    server {
        listen 127.0.0.1:$port ssl;
        listen 127.0.0.1:$port quic;
        http2 on;
        server_tokens off;
        ssl_certificate cert.pem;
        ssl_certificate_key key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_buffer_size 16k;
        ssl_dyn_rec_enable on;
        ssl_dyn_rec_timeout 1000ms;
        ssl_dyn_rec_size_lo 1369;
        ssl_dyn_rec_size_hi 4229;
        ssl_dyn_rec_threshold 40;
        root www;
        location = /brotli.txt {
            brotli on;
            brotli_types text/plain;
        }
    }
}
CONF

nginx_cmd=("$nginx" -p "$work/" -c nginx.conf -e stderr)
"${nginx_cmd[@]}" -t
"${nginx_cmd[@]}" >"$work/nginx.log" 2>&1 &
server_pid=$!

url="https://127.0.0.1:$port"
client=("${curl_cmd[@]}" -q --noproxy '*' --fail --silent --show-error
  --max-time 10 --cacert "$ca_cert")
"${client[@]}" --retry 5 --retry-connrefused --retry-delay 1 "$url/brotli.txt" >/dev/null
python3 "$test_dir/tls_record_smoke.py" "$port" "$work/cert.pem" "$work/www/record-test.bin"

# HTTP/3-only prohibits fallback to TCP. The version check also catches an
# HTTP/2 request that negotiated HTTP/1.1 instead. Write curl's metadata to
# stderr so stdout is just the decompressed response body.
response_metadata='%{stderr}http_version=%{http_version}\nserver=%header{server}\ncontent_encoding=%header{content-encoding}\n'
for protocol in http2 http3-only; do
  expected=2
  if [[ "$protocol" == http3-only ]]; then
    expected=3
  fi
  if ! "${client[@]}" "--$protocol" --compressed --header 'Accept-Encoding: br' \
      --write-out "$response_metadata" \
      "$url/brotli.txt" >"$work/body" 2>"$work/headers" ||
     ! grep -Fxq "http_version=$expected" "$work/headers" ||
     ! grep -Fxq 'server=i81b4u' "$work/headers" ||
     ! grep -Fxq 'content_encoding=br' "$work/headers" ||
     ! cmp "$work/body" "$work/www/brotli.txt"; then
    printf 'HTTP/%s protocol, branding or Brotli check failed.\n' "$expected" >&2
    cat "$work/headers" >&2
    exit 1
  fi
  printf 'HTTP/%s: branding and Brotli PASS\n' "$expected"
done
