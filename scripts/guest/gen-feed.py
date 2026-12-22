#!/usr/bin/env python3
"""Print a shell script that types the guest test scripts into a live guest's
serial console and runs a command there (pipe its output into hvctl boot-iso).

    gen-feed.py TITLE GUEST_COMMAND SECONDS_TO_WAIT > feed.sh
The guest gets kwin-zink-test.sh as /tmp/kw.sh and zink-gbm-test.py as /tmp/zg.py.
"""
import base64, gzip, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))

def chunks(path, name):
    data = base64.b64encode(gzip.compress(open(path, 'rb').read(), 9, mtime=0)).decode()
    out = []
    for i in range(0, len(data), 760):
        out.append("printf 'echo %s >> /tmp/%s.b64\\r'; sleep 0.5" % (data[i:i+760], name))
    out.append("printf 'base64 -d /tmp/%s.b64 | gunzip > /tmp/%s; md5sum /tmp/%s\\r'; sleep 1" % (name, name, name))
    return out
title, cmd, wait = sys.argv[1], sys.argv[2], sys.argv[3]
lines = ["#!/bin/bash", "# " + title, "sleep 100", "printf 'liveuser\\r'; sleep 8",
         "printf 'stty -echo; rm -f /tmp/*.b64\\r'; sleep 1"]
lines += chunks(os.path.join(HERE, 'kwin-zink-test.sh'), 'kw.sh')
lines += chunks(os.path.join(HERE, 'zink-gbm-test.py'), 'zg.py')
lines.append("printf '%s\\r' '" + cmd + "'")
lines.append("sleep " + wait)
print("\n".join(lines))
