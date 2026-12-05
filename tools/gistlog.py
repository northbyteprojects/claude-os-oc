"""Prints the Claude OS log lines posted as comments on a secret gist (Log upload = gist).

    python tools/gistlog.py <gist id> [--out logs/gist.log] [--token <token>]

Comments on a secret gist can be read by anyone who knows its id; a token is only needed to
raise GitHub's rate limit. Standard library only.
"""
import argparse
import json
import os
import urllib.request

ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument('gist')
ap.add_argument('--token')
ap.add_argument('--out', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'logs', 'gist.log'))
args = ap.parse_args()

lines, page = [], 1
while True:
    req = urllib.request.Request(f'https://api.github.com/gists/{args.gist}/comments?per_page=100&page={page}',
                                 headers={'Accept': 'application/vnd.github+json', 'User-Agent': 'claude-os-oc-logs'})
    if args.token:
        req.add_header('Authorization', 'Bearer ' + args.token)
    with urllib.request.urlopen(req, timeout=30) as r:
        batch = json.load(r)
    for c in batch:
        body = c.get('body', '').replace('```', '').strip()
        lines += [l for l in body.splitlines() if l.strip()]
    if len(batch) < 100:
        break
    page += 1
os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
with open(args.out, 'w', encoding='utf-8', newline='\n') as f:
    f.write('\n'.join(lines) + ('\n' if lines else ''))
print(f'{len(lines)} lines -> {os.path.abspath(args.out)}')
