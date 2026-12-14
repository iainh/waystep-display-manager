"""A stand-in for waystep-dm that the greeter test talks to: it listens on
SOCKET, accepts the password "secret" for anyone, and answers a session's
start with a preview whose left half is teal and right half orange, so a
capture shows which part each output got. Every message it receives is
logged to LOG, one per line, with answers shown only by their length.

Usage: python3 -I scripts/fake-daemon.py SOCKET LOG
"""
import fcntl
import mmap
import os
import socket
import struct
import sys
import time

LOGIN, ANSWER, CANCEL, START, READY, POWER = 1, 2, 3, 4, 5, 6
PROMPT_SECRET, SUCCESS, FAILURE, PREVIEW = 32, 36, 37, 38
NAMES = {LOGIN: 'login', ANSWER: 'answer', CANCEL: 'cancel', START: 'start', READY: 'ready', POWER: 'power'}

path, log_path = sys.argv[1], sys.argv[2]
log = open(log_path, 'w', buffering=1)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
srv.bind(path)
srv.listen(1)
conn, _ = srv.accept()


def send(kind, payload=b'', fd=None):
    data = bytes([kind]) + payload
    if fd is None:
        conn.send(data)
    else:
        socket.send_fds(conn, [data], [fd])


def preview(payload):
    """A 32x8 picture for the outputs' bounding box: teal, then orange."""
    w, h = 32, 8
    fd = os.memfd_create('preview', os.MFD_ALLOW_SEALING)
    os.ftruncate(fd, w * h * 4)
    m = mmap.mmap(fd, w * h * 4)
    for y in range(h):
        for x in range(w):
            # XRGB8888 little-endian: B, G, R, X.
            m[(y * w + x) * 4:(y * w + x) * 4 + 4] = b'\x80\x80\x00\xff' if x < w // 2 else b'\x00\x80\xff\xff'
    m.close()
    # Sealed as src/daemon/preview.zig seals it.
    fcntl.fcntl(fd, fcntl.F_ADD_SEALS, fcntl.F_SEAL_SHRINK | fcntl.F_SEAL_GROW | fcntl.F_SEAL_SEAL)
    return w, h, fd


while True:
    data = conn.recv(4096)
    if not data:
        log.write('closed\n')
        break
    kind, payload = data[0], data[1:]
    name = NAMES.get(kind, str(kind))
    if kind == ANSWER:
        log.write('answer %d\n' % len(payload))
        if payload == b'secret':
            send(SUCCESS)
        else:
            time.sleep(0.3)
            send(FAILURE, b'Wrong password.')
    elif kind == LOGIN:
        log.write('login %s\n' % payload.decode())
        send(PROMPT_SECRET, b'Password: ')
    elif kind == START:
        session = payload.split(b'\0', 1)[0].decode()
        n = payload[len(session) + 1]
        areas = struct.unpack('<%di' % (4 * n), payload[len(session) + 2:])
        log.write('start %s %s\n' % (session, ' '.join(map(str, areas))))
        w, h, fd = preview(payload)
        send(PREVIEW, struct.pack('<II', w, h), fd)
        os.close(fd)
    elif kind == POWER:
        log.write('power %d\n' % payload[0])
    else:
        log.write(name + '\n')
