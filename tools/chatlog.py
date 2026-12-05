"""Pulls Claude OS log lines out of Minecraft client logs (the Chat Box route).

With a Computronics Chat Box next to the computer and Log to chat box = errors/all, each
log line is said in chat. The Minecraft client writes chat to logs/latest.log (older logs
are gzipped), so the lines end up on the player's PC with no network setup.

    python tools/chatlog.py <path to .minecraft/logs> [--out logs/chat.log]

Lines look like "<epoch>.<n>|<level>|<message>"; a line longer than 200 characters is said
in parts, continuation parts start with "+". Standard library only.
"""
import argparse
import gzip
import os
import re

ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument('logs', help='the .minecraft/logs folder of the client')
ap.add_argument('--out', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'logs', 'chat.log'))
args = ap.parse_args()

LINE = re.compile(r'\[CHAT\]\s*(?:\S*\s)?(\+?\d+\.\d+\|[DIWEX]\|.*|\+.*)$')
COLOR = re.compile('§.')


def read(path):
    opener = gzip.open if path.endswith('.gz') else open
    with opener(path, 'rt', encoding='utf-8', errors='replace') as f:
        return f.read().splitlines()


files = sorted(f for f in os.listdir(args.logs) if f.endswith('.log') or f.endswith('.log.gz'))
files.sort(key=lambda f: (f == 'latest.log', f))  # latest last
out = []
for name in files:
    for raw in read(os.path.join(args.logs, name)):
        m = LINE.search(COLOR.sub('', raw))
        if not m:
            continue
        text = m.group(1)
        if text.startswith('+') and out:
            out[-1] += text[1:]
        else:
            out.append(text)
os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
with open(args.out, 'w', encoding='utf-8', newline='\n') as f:
    f.write('\n'.join(out) + ('\n' if out else ''))
print(f'{len(out)} lines -> {os.path.abspath(args.out)}')
