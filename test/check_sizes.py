"""Checks the in-game limits on os/ and writes os/manifest.txt (name and byte size per file).

Limits (read from OpenComputers 1.12.71 and the GTNH config):
  bios.lua <= 4096 bytes       EEPROM size (eepromSize)
  each file <= 65536 bytes     drag-and-drop onto the screen (maxDropFileSize)
  each file <= 64 KB, < 1024 lines   one paste (maxClipboardSize; one signal per line,
                                     maxSignalQueueSize 1024)
  <= 16 files per drop        (maxDropFileCount)
Usage: python test/check_sizes.py   (from opencomputers-claude/)
"""
import hashlib
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
OS = os.path.join(HERE, '..', 'os')
# install order: modules first, init.lua and bios.lua last
ORDER = ['json', 'sha256', 'tapefs', 'pool', 'poolcmd', 'http', 'net', 'api', 'gfx', 'md', 'edit', 'store', 'tools', 'agent', 'ui', 'setup', 'app']

problems = []
files = []
for name in [m + '.lua' for m in ORDER] + ['init.lua', 'bios.lua', 'worker.lua', 'claude-install.lua']:
    path = os.path.join(OS, name)
    data = open(path, 'rb').read()
    lines = data.count(b'\n') + 1
    files.append((name, len(data), lines))
    if len(data) > 65536:
        problems.append(f'{name}: {len(data)} bytes > 65536 (drop/paste limit)')
    if lines >= 1000:
        problems.append(f'{name}: {lines} lines (a paste is limited to 1024 lines)')
    if b'\r' in data:
        problems.append(f'{name}: contains CR characters')
extra = sorted(set(f for f in os.listdir(OS) if f.endswith('.lua')) - {f[0] for f in files})
if extra:
    problems.append('not in the install list: ' + ', '.join(extra))
bios = [f for f in files if f[0] == 'bios.lua'][0]
if bios[1] > 4096:
    problems.append(f'bios.lua: {bios[1]} bytes > 4096 (EEPROM)')
worker = [f for f in files if f[0] == 'worker.lua'][0]
if worker[1] - 7 + 24 > 4096:
    problems.append(f'worker.lua: {worker[1]} bytes, too big for the EEPROM with a token')
drops = (len(files) + 1 + 15) // 16  # + manifest.txt; at most 16 files per drop
if drops > 2:
    problems.append(f'{len(files) + 1} files: more than two drops of 16')

with open(os.path.join(OS, 'manifest.txt'), 'w', newline='\n') as f:
    for name, size, _ in files:
        digest = hashlib.sha256(open(os.path.join(OS, name), 'rb').read()).hexdigest()
        f.write(f'{name} {size} {digest}\n')
# sign it (Claude OS checks this with a Tier 3 Data Card); the key stays on this PC in .keys/
KEY = os.path.join(HERE, '..', '.keys', 'update.key')
if os.path.exists(KEY):
    java = os.path.join(os.environ.get('JDK', r'C:\Program Files\Eclipse Adoptium\jdk-25.0.5.8-hotspot\bin'), 'java')
    subprocess.run([java, os.path.join(HERE, '..', 'tools', 'Sign.java'), 'sign', KEY,
                    os.path.join(OS, 'manifest.txt'), os.path.join(OS, 'manifest.sig')], check=True)
    print('manifest signed (os/manifest.sig)')
else:
    print('no .keys/update.key: manifest NOT signed')

total = sum(f[1] for f in files)
for name, size, lines in files:
    print(f'{name:22} {size:7} B {lines:5} lines')
print(f'{"total":22} {total:7} B; bios.lua {bios[1]}/4096 B')
if problems:
    print('PROBLEMS:\n  ' + '\n  '.join(problems))
    sys.exit(1)
print(f'ok: all limits met; os/manifest.txt written ({len(files) + 1} files = {drops} drop(s) of up to 16)')
