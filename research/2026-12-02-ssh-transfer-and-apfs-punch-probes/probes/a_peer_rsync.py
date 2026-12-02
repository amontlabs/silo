#!/usr/bin/python3 -B
"""A hostile rsync sender, run by `rsync -e a_peer_rsync.py` in place of ssh.

The honest half is this Mac's own `/usr/bin/rsync --server --sender`, started in SILO_PEER_CWD
with the arguments the client sent. This script sits between the two and rewrites the file list
on its way to the client, by the rules of the case named by SILO_CASE, a JSON file:

  {"rules": [{"rename": "AAAA", "to": "../outside.txt"},
             {"mode": "k", "to": 8630},                   a FIFO made a character device (0o20666)
             {"symlink": "k", "target": "../../escape"},  a directory made a symbolic link
             {"message": "text", "tag": 8}]}              8 is an error line, 9 an information line

openrsync, protocol 29, sends each value of the file list in a frame of its own: one byte of
flags, the name's length, the name, then size, time, mode, user and group. A rule finds the frame
that holds exactly the name and edits the frames around it. Strings are bytes (latin-1).
Both directions are kept in SILO_PEER_LOG.s2c and .c2s when SILO_PEER_TEE is set.
"""
import json, os, select, struct, subprocess, sys

case = json.load(open(os.environ['SILO_CASE']))
rules = case.get('rules', [])
log = open(os.environ['SILO_PEER_LOG'], 'a')
args = sys.argv[1:]
cmd = args[args.index('rsync'):]
cmd[0] = '/usr/bin/rsync'
log.write('argv %r\n' % (cmd,))
log.flush()
tee = os.environ.get('SILO_PEER_TEE')
server = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          cwd=os.environ['SILO_PEER_CWD'])
to_server, from_server = server.stdin.fileno(), server.stdout.fileno()
DATA = 7


def b(s):
    return s.encode('latin-1')


def write_all(fd, data):
    while data:
        try:
            data = data[os.write(fd, data):]
        except BlockingIOError:
            select.select([], [fd], [])
        except BrokenPipeError:
            return


def frame(tag, payload):
    return struct.pack('<I', len(payload) | (tag << 24)) + payload


class Rewriter:
    """Holds the server's frames back until the file list has passed, then edits and sends."""

    def __init__(self):
        self.raw = b''
        self.head = 8                 # protocol version and checksum seed, not framed
        self.frames = []              # [tag, payload] of the file list so far
        self.done = False

    def feed(self, data):
        if self.done:
            return data
        self.raw += data
        out = b''
        if self.head:
            if len(self.raw) < self.head:
                return b''
            out, self.raw, self.head = self.raw[:8], self.raw[8:], 0
            for rule in rules:
                if 'message' in rule:
                    out += frame(rule.get('tag', 8), b(rule['message']))
        while len(self.raw) >= 4:
            word = struct.unpack('<I', self.raw[:4])[0]
            size, tag = word & 0xFFFFFF, word >> 24
            if len(self.raw) < 4 + size:
                break
            self.frames.append([tag, self.raw[4:4 + size]])
            self.raw = self.raw[4 + size:]
            if self.list_ended():
                self.done = True
                self.edit()
                out += b''.join(frame(t, p) for t, p in self.frames) + self.raw
                self.frames, self.raw = [], b''
                break
        return out

    def entries(self):
        """The list's entries as dicts of frame numbers, and whether the list has ended.

        openrsync sends, for each entry: flags, more flags when bit 2 is set, the name's length,
        the name, size, time and mode; then user (-o), group (-g), a device number as two values
        (-D, for a device, FIFO or socket), a target's length and the target (-l, for a symbolic
        link), and a device and an inode (-H, when the second flags byte has bit 1).
        """
        at = [i for i, (tag, _) in enumerate(self.frames) if tag == DATA]
        data = [self.frames[i][1] for i in at]
        found, i = [], 0
        while i < len(data):
            if data[i] == b'\0':
                return found, True
            more = data[i + 1][0] if data[i][0] & 4 and i + 1 < len(data) else 0
            j = i + (2 if data[i][0] & 4 else 1)
            if j + 4 >= len(data):
                break
            mode = struct.unpack('<I', data[j + 4])[0]
            kind = mode & 0o170000
            k = j + 5 + ('-o' in cmd) + ('-g' in cmd)
            if '-D' in cmd and kind in (0o020000, 0o060000, 0o010000, 0o140000):
                k += 2
            if '-l' in cmd and kind == 0o120000:
                k += 2
            if more & 2:
                k += 1 if more & 4 else 2
            if k > len(data):
                break
            found.append({'length': at[j], 'name': at[j + 1], 'mode': at[j + 4], 'end': at[k - 1] + 1,
                          'text': data[j + 1]})
            i = k
        return found, False

    def list_ended(self):
        return self.entries()[1]

    def find(self, name):
        for entry in self.entries()[0]:
            if entry['text'] == b(name):
                return entry
        log.write('rule names %r, which the list does not hold\n' % name)
        return None

    def edit(self):
        for rule in rules:
            if 'mode' in rule:
                entry = self.find(rule['mode'])
                if entry:
                    self.frames[entry['mode']][1] = struct.pack('<I', rule['to'])
            elif 'symlink' in rule:
                entry = self.find(rule['symlink'])
                if entry:
                    target = b(rule['target'])
                    self.frames[entry['mode']][1] = struct.pack('<I', 0o120777)
                    if '-l' in cmd:
                        self.frames[entry['end']:entry['end']] = [
                            [DATA, struct.pack('<I', len(target))], [DATA, target]]
            elif 'rename' in rule:
                entry = self.find(rule['rename'])
                if entry:
                    new = b(rule['to'])
                    self.frames[entry['length']][1] = struct.pack('<I', len(new))
                    if new:
                        self.frames[entry['name']][1] = new
                    else:
                        del self.frames[entry['name']]
        log.write('list sent: %r\n' % [p for t, p in self.frames if t == DATA and len(p) > 4])
        log.flush()


rewriter = Rewriter()
tees = {0: open(os.environ['SILO_PEER_LOG'] + '.c2s', 'wb') if tee else None,
        from_server: open(os.environ['SILO_PEER_LOG'] + '.s2c', 'wb') if tee else None}
live = {0, from_server}
while from_server in live:
    ready, _, _ = select.select(list(live), [], [])
    for fd in ready:
        try:
            data = os.read(fd, 65536)
        except BlockingIOError:
            continue
        if not data:
            live.discard(fd)
            if fd == 0:
                server.stdin.close()
            continue
        if fd == 0:
            write_all(to_server, data)
        else:
            data = rewriter.feed(data)
            write_all(1, data)
        if tees[fd]:
            tees[fd].write(data)
            tees[fd].flush()
sys.exit(server.wait())
