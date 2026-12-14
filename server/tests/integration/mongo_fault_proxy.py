#!/usr/bin/env python3
"""Minimal TCP proxy for fault-injection tests against real MongoDB.

When `block_file` exists, drops all active client/upstream sockets immediately
and rejects new connections; when removed, resumes transparent forwarding.
"""

import os
import selectors
import signal
import socket
import sys


def close_pair(sel, pairs, sock):
    peer = pairs.pop(sock, None)
    for s in (sock, peer):
        if s is None:
            continue
        pairs.pop(s, None)
        try:
            sel.unregister(s)
        except Exception:
            pass
        try:
            s.close()
        except Exception:
            pass


def main():
    if len(sys.argv) != 5:
        sys.stderr.write("usage: mongo_fault_proxy.py <listen_port> <target_port> <block_file> <ready_file>\n")
        sys.exit(2)

    listen_port = int(sys.argv[1])
    target_port = int(sys.argv[2])
    block_file = sys.argv[3]
    ready_file = sys.argv[4]

    stop = False

    def on_signal(_signum, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", listen_port))
    server.listen(64)
    server.setblocking(False)

    sel = selectors.DefaultSelector()
    sel.register(server, selectors.EVENT_READ, data="accept")
    pairs = {}

    tmp_ready = ready_file + ".tmp"
    with open(tmp_ready, "w", encoding="utf-8") as f:
        f.write("ready\n")
    os.replace(tmp_ready, ready_file)

    try:
        while not stop:
            blocked = os.path.exists(block_file)
            if blocked and pairs:
                for sock in list(pairs.keys()):
                    close_pair(sel, pairs, sock)

            events = sel.select(timeout=0.05)
            blocked = os.path.exists(block_file)
            for key, _ in events:
                if key.data == "accept":
                    try:
                        client, _ = server.accept()
                    except OSError:
                        continue
                    if blocked:
                        try:
                            client.close()
                        except OSError:
                            pass
                        continue
                    try:
                        upstream = socket.create_connection(("127.0.0.1", target_port), timeout=2.0)
                    except OSError:
                        try:
                            client.close()
                        except OSError:
                            pass
                        continue
                    client.setblocking(False)
                    upstream.setblocking(False)
                    pairs[client] = upstream
                    pairs[upstream] = client
                    sel.register(client, selectors.EVENT_READ, data="pipe")
                    sel.register(upstream, selectors.EVENT_READ, data="pipe")
                else:
                    sock = key.fileobj
                    peer = pairs.get(sock)
                    if peer is None:
                        close_pair(sel, pairs, sock)
                        continue
                    if blocked:
                        close_pair(sel, pairs, sock)
                        continue
                    try:
                        data = sock.recv(65536)
                    except BlockingIOError:
                        continue
                    except OSError:
                        close_pair(sel, pairs, sock)
                        continue
                    if not data:
                        close_pair(sel, pairs, sock)
                        continue
                    try:
                        peer.setblocking(True)
                        peer.sendall(data)
                        peer.setblocking(False)
                    except OSError:
                        close_pair(sel, pairs, sock)
    finally:
        for sock in list(pairs.keys()):
            close_pair(sel, pairs, sock)
        try:
            sel.unregister(server)
        except Exception:
            pass
        server.close()
        sel.close()


if __name__ == "__main__":
    main()
