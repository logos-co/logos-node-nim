#!/usr/bin/env python3
"""Prints a TCP port of 127.0.0.1 that nobody listens on, below those that the system gives to outgoing connections."""

import random
import socket

for port in random.sample(range(20000, 29000), 100):
    with socket.socket() as s:
        try:
            s.bind(("127.0.0.1", port))
        except OSError:
            continue
    print(port)
    break
else:
    raise SystemExit("free_port.py: none of 100 ports is free")
