#!/usr/bin/python3 -B
"""A hostile SFTP server (protocol 3), run by `scp -S` or `sftp -S` in place of ssh.

It serves the tree of the case named by SILO_CASE, a JSON file:

  {"tree": {"/srv/dir": {"t": "d", "list": [["../outside.txt", "f", "text"], ["k", "l", "/etc"]]},
            "/srv/report.txt": {"t": "f", "data": "text"}},
   "status_text": "text put in every error answer",
   "open_fails": ["/srv/dir/denied.txt"],
   "home": "/srv"}

A name in a list is sent as written, so it may hold "/", "..", nothing at all or escape
sequences. The client builds the path of a listed entry itself (directory, "/", name), and the
server answers for that path. Types: f file, d directory, l symbolic link, p FIFO, c character
device. Strings are bytes (latin-1). Every request is appended to SILO_PEER_LOG.
"""
import json, os, struct, sys

case = json.load(open(os.environ['SILO_CASE']))
log = open(os.environ['SILO_PEER_LOG'], 'a')
log.write('argv %r\n' % (sys.argv[1:],))

HOME = case.get('home', '/srv')        # what the server says its own folder is called
MODE = {'f': 0o100644, 'd': 0o040755, 'l': 0o120777, 'p': 0o010644, 'c': 0o020644}
OK, EOF, NO_SUCH_FILE, DENIED, UNSUPPORTED = 0, 1, 2, 3, 8


def b(s):
    return s.encode('latin-1')


nodes = {}


def add(path, node):
    nodes[path] = node
    for entry in node.get('list', []):
        name, kind = entry[0], entry[1]
        child = {'t': kind}
        if kind == 'f':
            child['data'] = entry[2] if len(entry) > 2 else ''
        elif kind == 'l':
            child['target'] = entry[2]
        elif kind == 'd':
            child['list'] = entry[2] if len(entry) > 2 else []
        add(path + '/' + name, child)


for p, n in case['tree'].items():
    add(p, n)


def attrs(node):
    size = len(b(node.get('data', '')))
    # size, uid and gid, permissions, access and modification time
    return struct.pack('>IQIIIII', 0xF, size, 501, 20, MODE[node['t']], 1767225600, 1767225600)


def string(x):
    return struct.pack('>I', len(x)) + x


def reply(kind, body):
    pkt = bytes([kind]) + body
    os.write(1, struct.pack('>I', len(pkt)) + pkt)


def status(rid, code):
    text = case.get('status_text', 'status %d' % code) if code not in (OK, EOF) else ''
    reply(101, struct.pack('>II', rid, code) + string(b(text)) + string(b''))


def name_entry(name, node):
    longname = b'-rw-r--r--    1 guest    guest    %8d Jan  1 00:00 ' % len(b(node.get('data', '')))
    return string(b(name)) + string(longname + b(name)) + attrs(node)


def read_exact(n):
    buf = b''
    while len(buf) < n:
        d = os.read(0, n - len(buf))
        if not d:
            log.flush()
            sys.exit(0)
        buf += d
    return buf


class Args:
    def __init__(self, data):
        self.data, self.at = data, 0

    def u32(self):
        v = struct.unpack_from('>I', self.data, self.at)[0]
        self.at += 4
        return v

    def u64(self):
        v = struct.unpack_from('>Q', self.data, self.at)[0]
        self.at += 8
        return v

    def text(self):
        n = self.u32()
        v = self.data[self.at:self.at + n]
        self.at += n
        return v.decode('latin-1')


def where(path):
    """A path the client did not start with "/" is taken from HOME, the server's own folder.
    A "/" at the end is dropped, as a real server does."""
    if not path.startswith('/'):
        path = HOME if path in ('.', '') else HOME + '/' + path
    return path.rstrip('/') or '/'


handles = {}
while True:
    length = struct.unpack('>I', read_exact(4))[0]
    pkt = read_exact(length)
    kind, a = pkt[0], Args(pkt[1:])
    if kind == 1:                                   # INIT
        reply(2, struct.pack('>I', 3))
        continue
    rid = a.u32()
    if kind == 16:                                  # REALPATH
        path = where(a.text())
        log.write('realpath -> %r\n' % path)
        reply(104, struct.pack('>II', rid, 1) + name_entry(path, nodes.get(path, {'t': 'd'})))
    elif kind in (7, 17):                           # LSTAT, STAT
        path = where(a.text())
        node = nodes.get(path)
        if kind == 17 and node and node['t'] == 'l' and case.get('stat_follows'):
            node = {'t': case['stat_follows'], 'data': 'through the link\n'}
        log.write('%s %r -> %s\n' % ('lstat' if kind == 7 else 'stat', path, node and node['t']))
        if node:
            reply(105, struct.pack('>I', rid) + attrs(node))
        else:
            status(rid, NO_SUCH_FILE)
    elif kind in (3, 11):                           # OPEN, OPENDIR
        path = where(a.text())
        node = nodes.get(path)
        want = 'd' if kind == 11 else 'f'
        log.write('%s %r\n' % ('opendir' if kind == 11 else 'open', path))
        if path in case.get('open_fails', []) or not node:
            status(rid, DENIED if node else NO_SUCH_FILE)
        elif node['t'] != want and not (want == 'f' and node['t'] == 'l'):
            status(rid, DENIED)
        else:
            h = b'h%d' % len(handles)
            handles[h] = {'node': node, 'path': path, 'listed': False}
            reply(102, struct.pack('>I', rid) + string(h))
    elif kind == 12:                                # READDIR
        h = handles[b(a.text())]
        if h['listed']:
            status(rid, EOF)
        else:
            h['listed'] = True
            listed = h['node'].get('list', [])
            body = b''.join(name_entry(e[0], nodes[h['path'] + '/' + e[0]]) for e in listed)
            reply(104, struct.pack('>II', rid, len(listed)) + body)
    elif kind == 5:                                 # READ
        h = handles[b(a.text())]
        offset, want = a.u64(), a.u32()
        data = b(h['node'].get('data', 'through the link\n'))[offset:offset + want]
        if data:
            reply(103, struct.pack('>I', rid) + string(data))
        else:
            status(rid, EOF)
    elif kind == 8:                                 # FSTAT
        h = handles[b(a.text())]
        reply(105, struct.pack('>I', rid) + attrs(h['node']))
    elif kind == 4:                                 # CLOSE
        status(rid, OK)
    elif kind == 19:                                # READLINK
        path = where(a.text())
        node = nodes.get(path)
        log.write('readlink %r\n' % path)
        if node and node['t'] == 'l':
            reply(104, struct.pack('>II', rid, 1) + name_entry(node['target'], node))
        else:
            status(rid, NO_SUCH_FILE)
    else:
        log.write('unsupported request %d\n' % kind)
        status(rid, UNSUPPORTED)
    log.flush()
