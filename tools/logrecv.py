"""Receives Claude OS log uploads (settings: Log upload = url) and appends them to a file.

The computer POSTs plain-text batches of already-scrubbed log lines with an X-Log-Token
header. Run this on a PC the Minecraft *server* can reach (a hosted server needs a public
address or a tunnel; OpenComputers' default filter blocks private/LAN addresses).

    python tools/logrecv.py --token <secret> [--port 8778] [--out logs/oc.log]

Then in Claude OS settings: Log upload = url, Log URL = http://<public-address>:8778/log,
Log token = <secret>. Standard library only.
"""
import argparse
import datetime
import http.server
import os

ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument('--token', required=True, help='must match the Log token setting')
ap.add_argument('--port', type=int, default=8778)
ap.add_argument('--bind', default='0.0.0.0')
ap.add_argument('--out', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'logs', 'oc.log'))
args = ap.parse_args()
os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        if self.headers.get('X-Log-Token') != args.token:
            self.send_response(403)
            self.end_headers()
            return
        n = min(int(self.headers.get('Content-Length') or 0), 1 << 20)
        body = self.rfile.read(n).decode('utf-8', 'replace')
        tag = (self.headers.get('X-Install') or '?')[:16]
        now = datetime.datetime.now().isoformat(timespec='seconds')
        with open(args.out, 'a', encoding='utf-8', newline='\n') as f:
            for line in body.splitlines():
                if line.strip():
                    f.write(f'{now} {tag} {line}\n')
        self.send_response(204)
        self.end_headers()

    def log_message(self, *a):  # keep the console quiet
        pass


print(f'listening on {args.bind}:{args.port}, writing {os.path.abspath(args.out)}')
http.server.ThreadingHTTPServer((args.bind, args.port), Handler).serve_forever()
