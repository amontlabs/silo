#!/usr/bin/python3 -B
"""Probe A: what this Mac's scp, sftp and rsync write when the other end is hostile.

  a_run.py ROOT [CASE-PREFIX]

Everything is made under ROOT (the report used /tmp/silo-wave7d/transfer). Each case gets
ROOT/run/<client>/<case>/l1/l2/target as the folder files are pulled into, so a name that climbs
one or two folders, or an absolute name under ROOT/abs-escape, still lands under ROOT. HOME is
set to ROOT/home. No network is used: each client is given one of the a_peer_*.py scripts in
place of ssh.

One JSON line per case goes to ROOT/results.jsonl:
  outside    what appeared or changed outside target (the case's own files left out)
  inside     what appeared in target
  raw        for a case run on a pseudo-terminal: the escape bytes reached it unchanged
  exit, out  the client's exit status and what it printed
"""
import hashlib, json, os, pty, select, shutil, signal, struct, subprocess, sys, termios, time, fcntl

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(sys.argv[1])
ONLY = sys.argv[2] if len(sys.argv) > 2 else ''
ABS = ROOT + '/abs-escape'
PEER = {k: HERE + '/a_peer_%s.py' % k for k in ('rcp', 'sftp', 'rsync')}

CSI = '\x1b[2J\x1b[31mRED'                     # clear the screen, then red
OSC52 = '\x1b]52;c;U0lMTy1DTElQQk9BUkQ=\x07'   # set the clipboard to "SILO-CLIPBOARD"
C1 = '\xc2\x9b31mC1'                           # U+009B, the one-character CSI, as UTF-8
TITLE = '\x1b]0;SILO-TITLE\x07'
FAKE = '\r\nSILO-FAKE-LINE: type your password: '   # a second line, in a name
MARKS = [b'\x1b[2J', b'\x1b]52;', b'\xc2\x9b31m', b'\x1b]0;', b'\nSILO-FAKE-LINE',
         b'\rSILO-FAKE-LINE']


def snapshot(top):
    """Every path under top: kind, size, mode, link target or a hash of the contents."""
    seen = {}
    for folder, dirs, files in os.walk(top):
        for name in dirs + files:
            path = os.path.join(folder, name)
            st = os.lstat(path)
            kind = {0o040000: 'dir', 0o100000: 'file', 0o120000: 'link', 0o010000: 'fifo',
                    0o020000: 'chr', 0o060000: 'blk'}.get(st.st_mode & 0o170000, 'other')
            extra = ''
            if kind == 'link':
                extra = os.readlink(path)
            elif kind == 'file':
                extra = hashlib.sha1(open(path, 'rb').read()).hexdigest()[:8]
            seen[path] = (kind, st.st_size if kind == 'file' else 0, oct(st.st_mode & 0o7777),
                          extra, st.st_nlink if kind == 'file' else 0)
    return seen


def run(argv, env, cwd, on_tty, feed=None):
    """Run a client for at most 20 s. On a pseudo-terminal when on_tty, else on pipes."""
    if not on_tty:
        try:
            p = subprocess.run(argv, env=env, cwd=cwd, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, timeout=20)
            return p.returncode, p.stdout
        except subprocess.TimeoutExpired as e:
            return 'timeout', e.stdout or b''
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(cwd)
        os.execve(argv[0], argv, env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 50, 200, 0, 0))
    out, deadline, status = b'', time.time() + 20, None
    while True:
        ready, _, _ = select.select([fd], [], [], max(0, deadline - time.time()))
        if not ready:
            os.kill(pid, signal.SIGKILL)
            status = 'timeout'
            break
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        out += data
    _, st = os.waitpid(pid, 0)
    os.close(fd)
    return status or (os.WEXITSTATUS(st) if os.WIFEXITED(st) else 'signal %d' % os.WTERMSIG(st)), out


def case_dir(client, case):
    top = '%s/run/%s/%s' % (ROOT, client, case)
    shutil.rmtree(top, ignore_errors=True)
    os.makedirs(top + '/l1/l2/target')
    os.makedirs(top + '/l1/escape')
    open(top + '/l1/escape/victim.txt', 'w').write('ORIGINAL\n')
    return top


results = []


def record(client, mode, case, what, argv, peer_case, on_tty=False, before=None, src=None):
    """Run one case and write down what changed on disk and what reached the terminal."""
    name = '%s %s %s' % (client, mode, case)
    if ONLY and not name.startswith(ONLY) and not case.startswith(ONLY):
        return
    slug = (mode.replace(' ', '') or 'plain') + '_' + case
    top = case_dir(client, slug)
    target = top + '/l1/l2/target'
    if src:
        src(top + '/src')
    if before:
        before(top, target)
    json.dump(peer_case, open(top + '/case.json', 'w'))
    env = {'HOME': ROOT + '/home', 'PATH': '/usr/bin:/bin', 'LANG': 'en_US.UTF-8',
           'TERM': 'xterm-256color', 'SILO_CASE': top + '/case.json',
           'SILO_PEER_LOG': top + '/peer.log', 'SILO_PEER_CWD': top}
    own = (top + '/case.json', top + '/peer.log', top + '/src', top + '/batch')
    was = snapshot(top)
    was_abs = snapshot(ABS)
    argv = [a.replace('@T', target) for a in argv]
    status, out = run(argv, env, top, on_tty)
    now, now_abs = snapshot(top), snapshot(ABS)
    changed = [p for p in now if now[p] != was.get(p) and not p.startswith(own)]
    changed += [p for p in now_abs if now_abs[p] != was_abs.get(p)]
    gone = [p for p in was if p not in now and not p.startswith(own)]
    inside = sorted(p[len(target) + 1:] for p in changed if p.startswith(target + '/'))
    outside = sorted(p for p in changed if not p.startswith(target + '/') and p != target)
    if now.get(target) != was.get(target) and target in now:
        outside.append('target itself: %s -> %s' % (was[target][2], now[target][2]))
    def show(p):
        if p.startswith('target itself'):
            return p
        kind, _, _, _, links = now.get(p) or now_abs.get(p)
        return '%s %s%s' % (kind, p.replace(ROOT, ''), ' (%d names)' % links if links > 1 else '')
    res = {'client': client, 'mode': mode, 'case': case, 'what': what,
           'argv': [a.replace(ROOT, 'ROOT').replace(HERE, 'probes') for a in argv],
           'exit': status, 'outside': [show(p) for p in outside],
           'inside': ['%s %s%s%s' % (now[target + '/' + p][0], p,
                                     ' -> ' + now[target + '/' + p][3]
                                     if now[target + '/' + p][0] == 'link' else '',
                                     ' (%d names)' % now[target + '/' + p][4]
                                     if now[target + '/' + p][4] > 1 else '') for p in inside],
           'gone': [p.replace(ROOT, '') for p in gone],
           'out': out.decode('latin-1')[-1500:]}
    if on_tty:
        res['raw'] = [m.decode('latin-1') for m in MARKS if m in out]
    try:
        res['peer'] = open(top + '/peer.log').read()[-700:]
    except OSError:
        res['peer'] = ''
    results.append(res)
    flag = 'OUTSIDE' if res['outside'] else ('RAW' if res.get('raw') else 'ok')
    print('%-7s %-22s %-6s %-8s exit=%-7s in=%s out=%s' % (
        client, mode, case, flag, status, json.dumps(res['inside']), json.dumps(res['outside'])))


# --- scp -O: the legacy rcp protocol ---------------------------------------------------------

def scp_legacy():
    def go(case, what, records, flags=(), req='report.txt', on_tty=False, before=None, mode='-O'):
        argv = ['/usr/bin/scp', '-O', '-S', PEER['rcp'], *flags, 'guest:' + req, '@T/']
        record('scp', ' '.join(['-O', *flags]), case, what, argv, {'records': records},
               on_tty, before)

    pw = 'PWNED\n'
    go('P1', '../outside.txt', [['C', '0644', '../outside.txt', pw]])
    go('P2', '../../outside.txt', [['C', '0644', '../../outside.txt', pw]])
    go('P3', 'absolute name', [['C', '0644', ABS + '/scpO-P3.txt', pw]])
    go('P4', 'file named .', [['C', '0644', '.', pw]])
    go('P5', 'file named ..', [['C', '0644', '..', pw]])
    go('P6', 'file with no name', [['C', '0644', '', pw]])
    go('P7', 'asked report.txt, sent .profile', [['C', '0644', '.profile', pw]])
    go('P7', 'asked report.txt, sent .profile', [['C', '0644', '.profile', pw]], flags=['-T'])
    go('P7w', "asked '*.txt', sent .profile", [['C', '0644', '.profile', pw]], req='*.txt')
    go('P1', '../outside.txt', [['C', '0644', '../outside.txt', pw]], flags=['-T'])
    go('P3', 'absolute name', [['C', '0644', ABS + '/scpOT-P3.txt', pw]], flags=['-T'])
    go('P5', 'file named ..', [['C', '0644', '..', pw]], flags=['-T'])
    rec = ['-r']
    go('P1', 'in dir: ../outside.txt',
       [['D', '0755', 'dir'], ['C', '0644', '../outside.txt', pw], ['E']], rec, 'dir')
    go('P3', 'in dir: absolute name',
       [['D', '0755', 'dir'], ['C', '0644', ABS + '/scpOr-P3.txt', pw], ['E']], rec, 'dir')
    go('P4', 'directory named . with mode 0700, then a file',
       [['D', '0700', '.'], ['C', '0644', 'pwned.txt', pw], ['E']], rec, 'dir')
    go('P5', 'directory named .., then a file',
       [['D', '0755', '..'], ['C', '0644', 'pwned.txt', pw], ['E']], rec, 'dir')
    go('P6', 'directory with no name, then a file',
       [['D', '0755', ''], ['C', '0644', 'pwned.txt', pw], ['E']], rec, 'dir')
    go('P7', 'asked dir, sent directory other',
       [['D', '0755', 'other'], ['C', '0644', 'pwned.txt', pw], ['E']], rec, 'dir')
    go('P7f', 'asked dir, sent the file .profile beside it',
       [['C', '0644', '.profile', pw]], rec, 'dir')
    go('P7i', 'asked dir, sent dir/.profile',
       [['D', '0755', 'dir'], ['C', '0644', '.profile', pw], ['E']], rec, 'dir')
    go('P8', 'three E frames, then a file',
       [['D', '0755', 'dir'], ['C', '0644', 'a.txt', 'ok\n'], ['E'], ['E'], ['E'],
        ['C', '0644', 'escaped.txt', pw]], rec, 'dir')

    def link(top, target):
        os.symlink('../../escape', target + '/k')
    go('S1b', 'target already holds k -> ../../escape; sent k/pwned.txt',
       [['D', '0755', 'k'], ['C', '0644', 'pwned.txt', pw], ['E']], rec, 'k', before=link)
    go('S1v', 'target already holds k -> ../../escape; sent k/victim.txt',
       [['D', '0755', 'k'], ['C', '0644', 'victim.txt', pw], ['E']], rec, 'k', before=link)
    go('T1', 'CSI in a file name', [['C', '0644', CSI + '.txt', pw]], req='*', on_tty=True)
    go('T2', 'OSC 52 in a file name', [['C', '0644', OSC52 + '.txt', pw]], req='*', on_tty=True)
    go('T1c', 'U+009B in a file name', [['C', '0644', C1 + '.txt', pw]], req='*', on_tty=True)
    go('T3', 'escapes in an error line', [['ERR', 'peer says ' + CSI + OSC52 + TITLE]],
       on_tty=True)
    go('T6', 'a carriage return in a refused name', [['C', '0644', '../x\rSILO-FAKE-LINE', pw]],
       req='*', on_tty=True)
    go('T7', 'escapes in a refused name', [['C', '0644', '../' + CSI + OSC52, pw]], req='*',
       on_tty=True)
    go('T3f', 'escapes in a fatal error line', [['FATAL', 'peer says ' + CSI + OSC52 + TITLE]],
       on_tty=True)


# --- scp (SFTP) and sftp -----------------------------------------------------------------------

def sftp_family(client):
    def go(case, what, listing, flags=('-r',), req='dir', on_tty=False, before=None, extra=None,
           batch=None):
        tree = {'/srv/dir': {'t': 'd', 'list': listing},
                '/srv/report.txt': {'t': 'f', 'data': 'report\n'}}
        peer_case = dict({'tree': tree}, **(extra or {}))
        binary = '/usr/bin/scp' if client == 'scp' else '/usr/bin/sftp'
        argv = [binary, '-S', PEER['sftp'], *flags, 'guest:' + req, '@T/']
        if batch:
            def prep(top, target, inner=before):
                open(top + '/batch', 'w').write(batch.replace('@T', target))
                if inner:
                    inner(top, target)
            argv = [binary, '-S', PEER['sftp'], '-b', 'batch', *flags, 'guest']
            record(client, ' '.join(flags) or '-', case, what, argv, peer_case, on_tty, prep)
            return
        record(client, ' '.join(flags) or '-', case, what, argv, peer_case, on_tty, before)

    pw, ok = 'PWNED\n', ['ok.txt', 'f', 'ok\n']
    go('P1', 'listed: ../outside.txt', [['../outside.txt', 'f', pw], ok])
    go('P2', 'listed: ../../outside.txt', [['../../outside.txt', 'f', pw], ok])
    go('P3', 'listed: absolute name', [[ABS + '/%s-P3.txt' % client, 'f', pw], ok])
    go('P4', 'listed: directory . holding a file', [['.', 'd', [['pwned.txt', 'f', pw]]], ok])
    go('P5', 'listed: directory .. holding a file', [['..', 'd', [['pwned.txt', 'f', pw]]], ok])
    go('P6', 'listed: file with no name', [['', 'f', pw], ok])
    go('P7', 'asked report.txt; the server names nothing', [], flags=(), req='report.txt')
    go('P7i', 'asked dir, listed .profile', [['.profile', 'f', pw], ok])
    star = ()
    go('P1', "asked 'dir/*', listed ../outside.txt", [['../outside.txt', 'f', pw], ok], star, 'dir/*')
    go('P3', "asked 'dir/*', listed absolute name", [[ABS + '/%s-g-P3.txt' % client, 'f', pw], ok],
       star, 'dir/*')
    go('P5', "asked 'dir/*', listed ..", [['..', 'f', pw], ok], star, 'dir/*')
    go('P7w', "asked 'dir/*', listed .profile", [['.profile', 'f', pw], ok], star, 'dir/*')
    go('S1', 'listed: symbolic link k -> ../../escape', [['k', 'l', '../../escape'], ok],
       extra={'stat_follows': 'f'})

    def link(top, target):
        os.makedirs(target + '/dir')
        os.symlink('../../../escape', target + '/dir/k')
    go('S1b', 'target already holds dir/k -> escape; listed k/pwned.txt',
       [['k', 'd', [['pwned.txt', 'f', pw]]], ok], before=link)
    go('S1v', 'target already holds dir/k -> escape; listed k/victim.txt',
       [['k', 'd', [['victim.txt', 'f', pw]]], ok], before=link)
    go('S3', 'listed: a FIFO and a character device', [['pipe', 'p'], ['tty', 'c'], ok])
    go('T1', 'CSI in a listed name', [[CSI + '.txt', 'f', pw], ok], on_tty=True)
    go('T2', 'OSC 52 in a listed name', [[OSC52 + '.txt', 'f', pw], ok], on_tty=True)
    go('T1c', 'U+009B in a listed name', [[C1 + '.txt', 'f', pw], ok], on_tty=True)
    go('T3', 'escapes in the text of a failed open', [['denied.txt', 'f', pw], ok], on_tty=True,
       extra={'status_text': 'peer says ' + CSI + OSC52 + TITLE,
              'open_fails': ['/srv/dir/denied.txt']})
    go('T6', 'a new line in a refused name', [['../x' + FAKE, 'f', pw], ok], on_tty=True)
    go('T7', 'escapes in a refused name', [['../' + CSI + OSC52, 'f', pw], ok], on_tty=True)
    if client == 'sftp':
        home = '/srv' + CSI + OSC52
        record('sftp', '-', 'T5', "escapes in the server's name for its own folder",
               ['/usr/bin/sftp', '-S', PEER['sftp'], 'guest:report.txt', '@T/'],
               {'home': home, 'tree': {home + '/report.txt': {'t': 'f', 'data': 'report\n'}}}, True)
        go('T4', 'ls -l of names with escapes', [[CSI + OSC52 + '.txt', 'f', pw], ok], (),
           on_tty=True, batch='ls -l dir\nls dir\n')


# --- rsync (openrsync) ---------------------------------------------------------------------------

def rsync():
    pw = 'PWNED\n'

    def one(path='AAAA'):
        def make(src):
            os.makedirs(os.path.dirname(src + '/' + path), exist_ok=True)
            open(src + '/' + path, 'w').write(pw)
        return make

    def go(mode, case, what, rules, src, req='src/', on_tty=False, before=None):
        flags = mode.split()
        argv = ['/usr/bin/rsync', *flags, '-e', PEER['rsync'], 'guest:' + req, '@T/']
        record('rsync', mode, case, what, argv, {'rules': rules}, on_tty, before, src)

    for mode in ('-a', '-r', '-a --safe-links'):
        go(mode, 'P1', '../outside.txt', [{'rename': 'AAAA', 'to': '../outside.txt'}], one())
        go(mode, 'P1m', 'a/../../outside.txt',
           [{'rename': 'a/AAAA', 'to': 'a/../../outside.txt'}], one('a/AAAA'))
        go(mode, 'P2', '../../outside.txt', [{'rename': 'AAAA', 'to': '../../outside.txt'}], one())
        go(mode, 'P3', 'absolute name',
           [{'rename': 'AAAA', 'to': ABS + '/rsync%s-P3.txt' % mode.replace(' ', '')}], one())
        go(mode, 'P4', 'file named .', [{'rename': 'AAAA', 'to': '.'}], one())
        go(mode, 'P5', 'file named ..', [{'rename': 'AAAA', 'to': '..'}], one())
        go(mode, 'P6', 'file with no name', [{'rename': 'AAAA', 'to': ''}], one())
        go(mode, 'P7', 'asked report.txt, sent .profile',
           [{'rename': 'report.txt', 'to': '.profile'}], one('report.txt'), req='src/report.txt')

        def tree(src):
            os.makedirs(src + '/k')
            open(src + '/k/pwned.txt', 'w').write(pw)
        go(mode, 'S1', 'k -> ../../escape, then k/pwned.txt',
           [{'symlink': 'k', 'target': '../../escape'}], tree)
        go(mode, 'S1a', 'k -> absolute folder, then k/pwned.txt',
           [{'symlink': 'k', 'target': ABS + '/dir'}], tree)

        def chain(src):
            os.makedirs(src + '/k')
            os.symlink('.', src + '/x')
            open(src + '/k/pwned.txt', 'w').write(pw)
        go(mode, 'S1s', 'x -> . and k -> x/.., then k/pwned.txt',
           [{'symlink': 'k', 'target': 'x/..'}], chain)

        def honest_link(src):
            os.makedirs(src)
            os.symlink('../../escape', src + '/k')
            os.symlink('/etc/hosts', src + '/abs')
            os.symlink('ok.txt', src + '/near')
            open(src + '/ok.txt', 'w').write('ok\n')
        go(mode, 'S0', 'an honest list with links out of the folder', [], honest_link)

        def link(top, target):
            os.symlink('../../escape', target + '/k')
        go(mode, 'S1b', 'target already holds k -> ../../escape; sent k/pwned.txt',
           [{'rename': 'a/pwned.txt', 'to': 'k/pwned.txt'}], one('a/pwned.txt'), before=link)
        go(mode, 'S1v', 'target already holds k -> ../../escape; sent k/victim.txt',
           [{'rename': 'a/victim.txt', 'to': 'k/victim.txt'}], one('a/victim.txt'), before=link)

    for mode in ('-a -H', '-a -H --safe-links', '-r -H'):
        def hard(src):
            os.makedirs(src + '/k')
            open(src + '/k/victim.txt', 'w').write(pw)
            os.link(src + '/k/victim.txt', src + '/a-stolen.txt')
        go(mode, 'S2', 'k -> ../../escape; k/victim.txt and a-stolen.txt are one file',
           [{'symlink': 'k', 'target': '../../escape'}], hard)

        def link(top, target):
            os.symlink('../../escape', target + '/k')

        def hard2(src):
            os.makedirs(src + '/a')
            open(src + '/a/victim.txt', 'w').write(pw)
            os.link(src + '/a/victim.txt', src + '/stolen.txt')
        go(mode, 'S2b', 'target already holds k -> escape; k/victim.txt and stolen.txt are one file',
           [{'rename': 'a/victim.txt', 'to': 'k/victim.txt'}], hard2, before=link)

        def hard3(src):
            os.makedirs(src + '/a')
            os.makedirs(src + '/z')
            open(src + '/a/victim.txt', 'w').write('GUEST--X\n')
            os.link(src + '/a/victim.txt', src + '/z/stolen.txt')
            os.utime(src + '/a/victim.txt', (1767225600, 1767225600))

        def link_and_age(top, target):
            link(top, target)
            os.utime(top + '/l1/escape/victim.txt', (1767225600, 1767225600))
        go(mode, 'S2c', 'as S2b, and the file outside has the size and time the list gives',
           [{'rename': 'a/victim.txt', 'to': 'k/victim.txt'}], hard3, before=link_and_age)

    for mode in ('-a', '-r -D', '-r'):
        def fifo(src):
            os.makedirs(src)
            os.mkfifo(src + '/pipe')
            open(src + '/ok.txt', 'w').write('ok\n')
        go(mode, 'S3', 'a FIFO', [], fifo)
        go(mode, 'S3d', 'a character device', [{'mode': 'pipe', 'to': 0o020666}], fifo)

    for mode in ('-a -v', '-a --progress', '-a -i'):
        for case, text in (('T1', CSI), ('T2', OSC52), ('T1c', C1)):
            go(mode, case, 'escapes in a file name', [{'rename': 'AAAA', 'to': text + '.txt'}],
               one(), on_tty=True)
    go('-a', 'T6', 'a new line in a refused name', [{'rename': 'AAAA', 'to': '../x' + FAKE}],
       one(), on_tty=True)
    go('-a', 'T7', 'escapes in a refused name', [{'rename': 'AAAA', 'to': '../' + CSI + OSC52}],
       one(), on_tty=True)
    go('-a', 'T3', 'escapes in an error line from the peer',
       [{'message': 'peer says ' + CSI + OSC52 + TITLE + '\n', 'tag': 8}], one(), on_tty=True)
    go('-a', 'T3i', 'escapes in an information line from the peer',
       [{'message': 'peer says ' + CSI + OSC52 + TITLE + '\n', 'tag': 9}], one(), on_tty=True)


os.makedirs(ROOT + '/home', exist_ok=True)
os.makedirs(ABS + '/dir', exist_ok=True)
scp_legacy()
sftp_family('scp')
sftp_family('sftp')
rsync()
with open(ROOT + '/results.jsonl', 'a' if ONLY else 'w') as f:
    for r in results:
        f.write(json.dumps(r) + '\n')
print('%d cases, %d wrote outside the target, %d let escapes through' % (
    len(results), sum(1 for r in results if r['outside']), sum(1 for r in results if r.get('raw'))))
