#!/usr/bin/env python3
"""Measure application-data TLS record sizes from a local nginx test server.

Adapted from the byo-nginx integration suite and its predecessor:
https://github.com/i81b4u/byo-nginx/blob/master/tls_record_smoke.py
https://github.com/i81b4u/ngx_http_tls_dyn_size/blob/master/smoke_test.py
"""

import hashlib
import socket
import ssl
import sys
import time


class SmokeError(Exception):
    pass


def exchange(sock, outbound):
    while True:
        data = outbound.read()
        if not data:
            break
        sock.sendall(data)


def next_record(client, sock, inbound, outbound):
    """Read one decrypted TLS application-data record, feeding TCP data as needed."""
    # SSLObject.read() returns at most one TLS record. TCP recv() can return
    # partial or multiple records, so feed encrypted bytes through MemoryBIO.
    while True:
        try:
            return client.read(65536)
        except ssl.SSLWantReadError:
            exchange(sock, outbound)
            data = sock.recv(65536)
            if not data:
                raise SmokeError("connection closed before response completed")
            inbound.write(data)
        except ssl.SSLWantWriteError:
            exchange(sock, outbound)


def request(client, sock, inbound, outbound, port, expected):
    message = ("GET /record-test.bin HTTP/1.1\r\n"
               "Host: 127.0.0.1:%d\r\nConnection: keep-alive\r\n"
               "Accept-Encoding: identity\r\n\r\n" % port).encode("ascii")
    client.write(message)
    exchange(sock, outbound)

    sizes = []
    headers = bytearray()
    remaining = None
    digest = hashlib.sha256()
    while remaining is None or remaining:
        part = next_record(client, sock, inbound, outbound)
        if not part:
            raise SmokeError("TLS connection closed during response")
        sizes.append(len(part))
        if remaining is None:
            headers.extend(part)
            split = headers.find(b"\r\n\r\n")
            if split < 0:
                if len(headers) > 65536:
                    raise SmokeError("response headers are too large")
                continue
            lines = bytes(headers[:split]).split(b"\r\n")
            if not lines[0].startswith(b"HTTP/1.1 200 "):
                raise SmokeError("unexpected HTTP status: %r" % lines[0])
            fields = dict(line.split(b":", 1) for line in lines[1:] if b":" in line)
            fields = {key.lower(): value.strip().lower() for key, value in fields.items()}
            if fields.get(b"connection") == b"close":
                raise SmokeError("server disabled keep-alive")
            if fields.get(b"content-encoding", b"identity") != b"identity":
                raise SmokeError("test file was compressed")
            if b"transfer-encoding" in fields:
                raise SmokeError("test response is chunked")
            try:
                remaining = int(fields[b"content-length"])
            except (KeyError, ValueError):
                raise SmokeError("missing Content-Length")
            if remaining != len(expected):
                raise SmokeError("unexpected Content-Length: %d" % remaining)
            body = headers[split + 4:]
        else:
            body = part
        if len(body) > remaining:
            raise SmokeError("response exceeds Content-Length")
        digest.update(body)
        remaining -= len(body)
    if digest.digest() != hashlib.sha256(expected).digest():
        raise SmokeError("response payload differs from test file")
    return sizes


def check(port, cert, payload, version):
    context = ssl.create_default_context(cafile=cert)
    context.minimum_version = version
    context.maximum_version = version
    context.set_alpn_protocols(["http/1.1"])
    inbound, outbound = ssl.MemoryBIO(), ssl.MemoryBIO()
    client = context.wrap_bio(inbound, outbound, server_hostname="127.0.0.1")
    with socket.create_connection(("127.0.0.1", port), timeout=15) as sock:
        while True:
            try:
                client.do_handshake()
                break
            except ssl.SSLWantReadError:
                exchange(sock, outbound)
                data = sock.recv(65536)
                if not data:
                    raise SmokeError("connection closed during TLS handshake")
                inbound.write(data)
            except ssl.SSLWantWriteError:
                exchange(sock, outbound)
        exchange(sock, outbound)
        first = request(client, sock, inbound, outbound, port, payload)
        expected_sizes = (1369, 4229, 16384)
        try:
            positions = [first.index(size) for size in expected_sizes]
        except ValueError:
            raise SmokeError("missing expected record size; observed %s" % sorted(set(first)))
        if positions != sorted(positions) or len(set(positions)) != 3:
            raise SmokeError("record sizes appeared out of order")
        # Exceed the configured one-second idle timeout on the same connection.
        time.sleep(1.25)
        second = request(client, sock, inbound, outbound, port, payload)
        if second[0] > 1369 or 1369 not in second[:5]:
            raise SmokeError("record sizes did not reset after idle: %s" % second[:5])
    print("TLS %s: PASS; %d bytes; record sizes %s; idle reset PASS" %
          (version.name.replace("TLSv", "").replace("_", "."), len(payload), expected_sizes))


def main():
    if len(sys.argv) != 4:
        raise SmokeError("usage: tls_record_smoke.py PORT CERT FILE")
    port, cert, filename = sys.argv[1:]
    with open(filename, "rb") as source:
        payload = source.read()
    if len(payload) < 1024 * 1024:
        raise SmokeError("test file must be at least 1 MiB")
    for version in (ssl.TLSVersion.TLSv1_2, ssl.TLSVersion.TLSv1_3):
        try:
            check(int(port), cert, payload, version)
        except (OSError, ssl.SSLError, SmokeError) as error:
            raise SmokeError("TLS %s: %s" % (version.name, error)) from error


if __name__ == "__main__":
    try:
        main()
    except (OSError, ssl.SSLError, SmokeError) as error:
        sys.exit("FAIL: %s" % error)
