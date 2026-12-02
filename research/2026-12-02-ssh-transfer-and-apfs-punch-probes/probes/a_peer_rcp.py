#!/usr/bin/python3 -B
"""A hostile rcp source, run by `scp -O -S a_peer_rcp.py` in place of ssh.

scp starts it as `a_peer_rcp.py <ssh options> -- guest scp [-r] -f <path>`. It ignores what was
asked and sends the records of the case named by SILO_CASE, a JSON file:

  {"records": [["C", "0644", "../outside.txt", "text"], ["D", "0755", "sub"], ["E"],
               ["T", 1767225600], ["ERR", "text shown by the client"], ["FATAL", "text"]]}

Names and texts are JSON strings whose characters are bytes (latin-1). The sink's answer to each
record is appended to SILO_PEER_LOG, so a run shows which record the client refused.
"""
import json, os, sys

case = json.load(open(os.environ['SILO_CASE']))
log = open(os.environ['SILO_PEER_LOG'], 'a')
log.write('argv %r\n' % (sys.argv[1:],))


def b(s):
    return s.encode('latin-1')


def ack(what):
    """Read the sink's answer: 0 is yes, 1 and 2 carry a line of text."""
    c = os.read(0, 1)
    if c == b'\0':
        log.write('%s: ok\n' % what)
        return True
    if c == b'':
        log.write('%s: client closed\n' % what)
        log.flush()
        sys.exit(0)
    line = b''
    while not line.endswith(b'\n'):
        d = os.read(0, 1)
        if not d:
            break
        line += d
    log.write('%s: refused %d %r\n' % (what, c[0], line))
    return False


def send(data):
    try:
        os.write(1, data)
    except BrokenPipeError:
        log.write('client closed while sending\n')
        log.flush()
        sys.exit(0)


ack('start')
for rec in case['records']:
    kind = rec[0]
    if kind == 'C':
        _, mode, name, text = rec
        data = b(text)
        send(b'C%s %d %s\n' % (b(mode), len(data), b(name)))
        if ack('C %r' % name):
            send(data + b'\0')
            ack('data %r' % name)
    elif kind == 'D':
        send(b'D%s 0 %s\n' % (b(rec[1]), b(rec[2])))
        ack('D %r' % rec[2])
    elif kind == 'E':
        send(b'E\n')
        ack('E')
    elif kind == 'T':
        send(b'T%d 0 %d 0\n' % (rec[1], rec[1]))
        ack('T')
    elif kind in ('ERR', 'FATAL'):
        send((b'\x01' if kind == 'ERR' else b'\x02') + b(rec[1]) + b'\n')
        log.write('%s sent\n' % kind)
log.flush()
