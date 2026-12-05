# Claude OS for OpenComputers

A full-screen Claude client for an OpenComputers computer in Minecraft 1.7.10, written for
GT New Horizons 2.9 (OpenComputers 1.12.71-GTNH). It brings its **own EEPROM BIOS and its own
operating system**: no OpenOS and no stock Lua BIOS at runtime. It works much like the Claude
desktop app:

- a sidebar of saved chats, a chat pane with Markdown (headings, bold/italic, lists, tables,
  code blocks), word wrap that knows wide characters, scrolling (wheel, PgUp/PgDn), an input
  box with multi-line editing, history and paste, mouse/touch support
- replies stream in as they are written (Server-Sent Events over the internet card)
- **tools with permission prompts**, like the desktop app's agent mode: list/read/write/edit
  files, run Lua in a sandbox, list components, call component methods (so Claude can read
  GregTech machines through Adapters), a task list panel, and `wait` for watching machines
- permission modes (Shift+Tab): Default, Accept edits, Plan (read-only), Bypass
- model, effort, max tokens, thinking summaries and an extra system prompt in settings
- token and cost counter, prompt caching on the whole history, `/compact`
- first-run setup: paste the API key, optional passphrase encryption with a Data Card,
  write the Claude BIOS to the EEPROM
- updates itself from this repository (`/update`)
- compact logs that can reach your PC: a Chat Box (ends up in your client's `latest.log`),
  a secret GitHub gist, or your own receiver; scrubbed of keys, ids and personal data

The screen: sidebar on the left, chat in the middle, task list on the right when Claude keeps
one, input box and status line at the bottom, top bar with model, context size and cost.

## Contents

1. [What you need](#1-what-you-need)
2. [Server config](#2-server-config)
3. [Build the computer](#3-build-the-computer)
4. [Install](#4-install) (four routes)
5. [First start](#5-first-start)
6. [Using it](#6-using-it)
7. [Reading machines](#7-reading-machines)
8. [Logs](#8-logs)
9. [Security and cost](#9-security-and-cost)
10. [Troubleshooting](#10-troubleshooting)
11. [How it works, and testing](#11-how-it-works-and-testing)

## 1. What you need

**An Anthropic API key** from the Claude Console ([platform.claude.com](https://platform.claude.com)).
Give it its own workspace and a monthly spend limit: Settings > Workspaces > create one (e.g.
"Minecraft"); Spending > Spend limits > Workspace limits > pick it > Set limit; then create the
key inside that workspace. See [Security](#9-security-and-cost).

**Parts** (highest tier, for the full 160x50 screen and enough memory):

| Part | Count | Made in (GTNH 2.9 recipe) | Tier |
| --- | --- | --- | --- |
| Computer Case (Tier 3) | 1 | Assembler: EV Machine Casing, Titanium Plates, More Advanced Circuit Board, Microchip (Tier 3), Aluminium Rotors and Casings, Polyethylene; 480 EU/t | EV parts |
| Central Processing Unit (Tier 3) | 1 | Circuit Assembler: 16 ALU, 4 Control Units, an EV circuit, Aluminium Casing, solder; 120 EU/t | EV circuit |
| Graphics Card (Tier 3) | 1 | Circuit Assembler: Card Base, 32 ALU, 4 CU, 4 Microchip (Tier 3), Memory (Tier 3), solder; 480 EU/t | EV parts |
| Memory (Tier 3.5) | 2 | Circuit Assembler: More Advanced Circuit Board, 64 RAM chips, 64 NAND chips, 4 Microchip (Tier 3), Electrum Foil, solder; 1,920 EU/t | EV |
| Hard Disk Drive (Tier 3, 4 MB) | 1 | Assembler: Tungstensteel Casings, 8 Disk Platters, 2 Microchip (Tier 3), 4 Memory (Tier 3); 480 EU/t. Tier 2 (2 MB, HV) is plenty: the OS is 190 KB | EV parts (HV for tier 2) |
| Internet Card | 1 | Circuit Assembler: Wireless Network Card (Tier 2), Interweb, Microchip (Tier 3), Obsidian Plate, Red Illumar Button, solder; 480 EU/t | EV parts |
| Screen (Tier 3) | up to 48 (8x6) | Assembler: EV Machine Casing, Screen (Tier 2), 2 EV circuits, 8 Transistors, solder; 240 EU/t | EV |
| Keyboard | 1 | Assembler: buttons, an LV circuit, Aluminium Casing; 60 EU/t | MV |
| EEPROM | 1 | Circuit Assembler: Better Circuit Board, Microchip (Tier 1), 6 Transistors, Gold Foil, solder; 120 EU/t | MV |
| Data Card (Tier 2 or 3), optional | 1 | Circuit Assembler: Card Base, Microchip (Tier 2 / 3), CPU (Tier 1 / 2), Electrum Bolts, solder; 156 / 480 EU/t | HV / EV parts |
| Power Converter (+ Capacitor) | 1 | Assembler: Medium Voltage Transformer, Better Circuit Boards, Microchips (Tier 1), Aluminium Plates, Cable; 120 EU/t. Turns EU into OpenComputers power | MV |
| Cable | some | Assembler: Gold Cable + a tiny pile of Redstone Alloy dust; 120 EU/t | MV |
| Adapter, optional | 1 per machine | Assembler: LV Machine Casing, Better Circuit Board, 2 Cable, Microchip (Tier 1), Polyethylene; 120 EU/t | MV |
| Chat Box (Computronics), optional | 1 | Crafting table: glass plates, LV Sensor, LV Emitter, basic circuits, tin cables, LV Machine Hull | LV |
| For the install only: Lua BIOS EEPROM, OpenOS floppy, Disk Drive | 1 each | crafting table: EEPROM + OpenComputers manual; Floppy Disk + manual. Disk Drive: Assembler, 120 EU/t | MV |

In short: the full build is an **EV-tier** project (Microchip (Tier 3) needs an EV circuit).
A tier 2 build (tier 2 case, CPU, GPU and screen, HV) should also work, at 80x25 characters,
but it is cramped and untested. The Memory (Tier 3.5) sticks matter most: Claude OS needs about
220 KB of RAM plus the chat it holds. Recipes were checked in a recipe dump of GTNH 2.9; your
NEI is the final word.

The OpenOS floppy and the Lua BIOS EEPROM are only needed once, for routes A, B and D below,
and can be borrowed.

## 2. Server config

These are the GTNH defaults in `config/OpenComputers.cfg` on the **server**; check them if
something does not work (a hosted server may differ):

| Setting | Needed | Why |
| --- | --- | --- |
| `internet.enableHttp` | `true` | HTTPS requests to api.anthropic.com |
| `internet.enableHttpHeaders` | `true` | the API key and version travel as headers |
| `internet.filteringRules` | default (`allow default` last) | api.anthropic.com, github.com, raw.githubusercontent.com are public addresses, which the default rules allow; only private/LAN addresses are denied |
| `internet.requestTimeout` | `0` (no timeout) | replies can take minutes |
| `misc.maxClipboardSize` | `65536` | largest paste (Shift+Insert); one signal per line, at most 1024 lines (`maxSignalQueueSize`) |
| `misc.maxDropFileSize` / `maxDropFileCount` | `65536` / `16` | dragging files onto the screen (install route B, and sending files to Claude) |
| `computer.eepromSize` | `4096` | the BIOS is 3.5 KB |
| `computer.lua.ramSizes` | `...,768,1024` | tier 3.5 RAM is 1024 KB per stick |
| `misc.maxScreenWidth/Height` | `8` / `6` | the largest multiblock screen |

All requests go out **from the server**, with the server's IP address.

## 3. Build the computer

1. Place the **Computer Case (Tier 3)**. Put in: CPU (Tier 3), Graphics Card (Tier 3), two
   Memory (Tier 3.5), Hard Disk Drive, Internet Card, optionally a Data Card (Tier 2 or 3). The
   EEPROM goes in the EEPROM slot (a crafted Lua BIOS for routes A/B/D; any EEPROM for route C).
2. Build the screen from **Screen (Tier 3)** blocks, up to 8 wide and 6 high; all blocks of a
   multiblock screen must be the same tier. Tier 3 gives 160x50 characters. Put the **Keyboard**
   on the screen (or next to it). Right-click the screen to open it.
3. Power the case (OpenComputers needs energy; in GTNH use a Power Converter fed with EU or RF,
   and a Capacitor helps). Connect case and screen with Cable, or place them touching.
4. Optional: a **Computronics Chat Box** touching the case (or on a cable), for logs that reach
   your PC (section 8).
5. For machines: an **Adapter** touching each machine you want Claude to read, connected to the
   computer by cable (section 7).

### Component limit

A computer can only talk to a limited number of components at once: **16 with a tier 3 CPU**
(`cpuComponentCount`). Screen, keyboard, GPU, internet card, data card, EEPROM, each drive, a
disk drive and a chat box already use about 12, and **every Adapter is one more**. Remove what
you no longer need (the disk drive and a spare hard disk after installing) to make room, use a
rack server (64 components), and add **worker computers** for everything beyond that (below).

### The main server (most RAM)

Claude OS runs unchanged on a **Server (Tier 3)** in a **Rack**, which has twice the RAM of
the case. From the mod's manual and slot data:

| | Computer Case (Tier 3) | Server (Tier 3) |
| --- | --- | --- |
| RAM | 2 slots (2 MB with tier 3.5) | **4 slots (4 MB)** |
| Components | 16 (CPU) | 16 + up to **3 Component Bus (Tier 3)** x 16 = 64 |
| Cards | 1 tier 3 + 2 tier 2 | 2 tier 3 + 2 tier 2 |
| Hard disks | 2 + floppy slot | 4 (floppies via a Mountable Disk Drive in the rack) |

- **Rack**: holds up to 4 mountables (servers, Terminal Servers, Mountable Disk Drives) and
  powers them (it is also a power distributor). Assembler, 240 EU/t: Relay, Power Distributor,
  Wireless Network Card (Tier 2), circuit boards, aluminium rotors and casings, steel bars.
- **Server (Tier 3)**: Assembler, 960 EU/t (EV), from a Computer Case (Tier 3), 2 Microchip
  (Tier 3), **an IV circuit** and 2 Memory (Tier 3.5), so an IV-tier step.
- **Component Bus (Tier 3)**: Circuit Assembler, 480 EU/t; 16 more components each.
- **Magical Memory (Creative)** (Computronics) is the one way past 4 MB: its driver reports
  infinite size, so OpenComputers caps the machine at `computer.lua.maxTotalRam`, **64 MB** in the
  GTNH config. It is a very late item: Avaritia Extreme Crafting with Neutronium Plates, 26x
  Memory (Tier 3.5), UEV circuits, Piko Power ICs, Infinity Ingots, Salis Mundus, 2x APU (Tier 3),
  an Extremely Primordial Pearl and Fluxed Electrum Wire (UEV tier).
- **Creative ("tier 4") server**: craftable in GTNH by Avaritia Extreme Crafting (per NEI: LuV,
  IV and UV circuits plus server parts, so a UV-tier item; not in the recipe dump this guide was
  checked against). It has the **same 4 RAM slots**, so it gives **no more memory** than the
  Tier 3 server; it adds card slots (4 x tier 3).

Build it:

1. Place the Rack and power it (Power Converter next to it; a Capacitor helps). Power the rack,
   not the server.
2. Put the Server (Tier 3) in the rack and open it (right-click its spot on the rack's front).
   Fill it: **CPU (Tier 3)**, **4x Memory (Tier 3.5)**, the **hard disk with Claude OS** (you can
   move the one from your case: chats and settings come along), the **Claude BIOS EEPROM**,
   **Graphics Card (Tier 3)** in a tier 3 card slot, **Network Card** in the other tier 3 slot
   (for workers), **Internet Card** and **Data Card** in the tier 2 slots, and up to 3
   **Component Bus (Tier 3)**.
3. Cable the screen + keyboard, the chat box and your local Adapters to one side of the rack
   (say the left). Run a cable from another side (say the back) to a **Relay**: that is the
   network to the workers.
4. Open the **rack's GUI** and draw the server's connections: a **thick line** from the server
   to the left side's bus (screen, keyboard, Adapters: full component access) and a **thin
   line** from its Network Card to the back side's bus (messages only, no components shared).
5. Turn the server on (from the rack's GUI or the server's own GUI).

With 4 MB the history budget is about **1 MB** (auto: a quarter of the RAM), roughly eight
times the old default; with Magical Memory it reaches the 3 MB cap (about as much as Claude's
1-million-token context window can use). See "How much Claude remembers" in section 6.

### Endgame server (the best parts)

| Part | Why |
| --- | --- |
| **Server (Tier 4)** (Space Assembler UV, or Extreme Crafting) | 4 tier 3 card slots |
| **APU (Tier 3)** (Space Assembler UV, or Extreme Crafting) | CPU and tier 3 GPU in one (160x50), **1024 components**, frees a card slot |
| **Magical Memory (Creative)** (Computronics, Extreme Crafting) | one stick gives **64 MB** (OpenComputers' `maxTotalRam`); it fits any memory slot |
| **Internet Card**, **Data Card (Tier 2 or 3)**, **Network Card** | the cards Claude OS uses; one card slot stays free |
| **Hard disks + Raids** | storage, below |

**Storage: cassette tapes or Raids.** Claude OS itself must boot from a hard disk (the BIOS
loads `/init.lua` from a drive), but programs and their data can live on **cassette tapes**:
put a tape in a **Tape Drive** (Computronics) connected to the server, type `/tape format <id>`
once, and the tape appears as a folder `/mnt/<id>/`, like a drive. Claude's file tools, `/run`
and `require` all work on it, so a big game can be run straight from tape. A tape stores 4096
bytes per second of its length: the 128-minute tape is about 30 MB; changing the last number of
`tapeLengths` in `config/computronics.cfg` to 546 makes it 128 MB (your config, your call).
Reading a tape is fast for big files (one call reads any amount; a hard disk returns 2 KB per
call), so large game data loads quicker from tape. Files are appended; replacing or deleting
leaves gaps until `/tape compact <id>`. `/tape` lists the tapes with used and free space.
Each formatted tape gets an id, shown in its label ("Claude tape 3fa91c"); Claude OS uses it to
notice when you swap tapes, so keep the labels different. Programs can read it with
`fs.tape(path):id()` and use it to find a tape again after it moved to another drive.

**Storage pools (`/pool`).** Claude OS joins many drives, or many tapes, into one store for
programs. The **disk pool** is every drive labeled `raid` (a new Raid block has that label) plus
drives you add with `/pool add <id>`; the boot drive is never used. The **tape pool** is every
formatted tape. A file is cut into chunks (512 KB on drives, 2 MB on tapes), so it can be bigger
than one drive or tape. A new file starts on the member with the most free space and stays on it
while it fits, so files spread over the members while each file touches as few as possible.
Programs use it with `local pool = require("pool")`, then `pool.disks()` or `pool.tapes()`:
`p:write(name, data)`, `p:read(name [, offset, length])`, `p:writer(name)` (stream big files),
`p:reader(name)` (cached random reads), `p:list()`, `p:size(name)`, `p:remove(name)`.

| Command | What it does |
| --- | --- |
| `/pool` | both pools: members, what each holds and has free, and drives or tapes that are not in a pool |
| `/pool files` | the files in each pool |
| `/pool add <id>` | a drive (any label) or a formatted tape joins its pool |
| `/pool remove <id>` | moves all pool data on that drive or tape onto the other members, then takes it out; it is then safe to remove. Stops without losing anything if the others lack room |
| `/pool verify`, `/pool clean`, `/pool compact` | find damaged files and leftovers, delete leftovers, reclaim tape space |

Ids are the first characters of a drive's address or a tape's id, as `/pool` shows them. Drives
are known by their address and tapes by their own id, so moving a tape to another drive is fine.
There is no second copy: a member that disappears without `/pool remove` takes its pieces of
files with it, and taking a disk out of a Raid wipes that Raid. `/tape format` refuses a tape that
holds pool data.
Alternatively, a **Raid** joins three 4 MB hard disks into one 12 MB drive; each Raid is its own
folder too.

**Setting it up from the computer you already have:**
1. Put a **fresh hard disk** in your current computer's second slot. Type
   `/clone /mnt/<its id> data`: it copies Claude OS **and** your key, settings and chats (leave
   out `data` for a clean start with the setup screens).
2. Type `/flash-spare`: take the Claude BIOS EEPROM out, put a fresh EEPROM in, and it becomes
   a Claude BIOS too; put your own back.
3. Build the rack, put in the Tier 4 server, and fill it: the APU, Magical Memory, the cloned
   disk, the new EEPROM, the cards. Cable the screen, keyboard and Raids to a rack side and draw
   thick lines to the server in the rack's GUI. Power the rack (a Rack Capacitor helps).
4. Start it. The history budget becomes 3 MB (the cap: about Claude's whole context window), and
   a 64 MB machine runs very large programs.

**Large programs.** `/run` loads the whole program into memory, so with 64 MB programs of many MB
work. A program can be split into modules: `require("name")` finds `name.lua` in the program's
folder, its `lib/`, `/home/lib`, or `lib/` on any drive (so modules can live on different
Raids), `dofile`/`loadfile` take paths relative to the program, and `fs` reads and writes every
drive. For Claude to write big programs, raise "Max tokens per reply" (up to 128000), since one
file is written in one reply.

### Worker computers (effectively unlimited machines)

A worker is a cheap computer that lends its components (Adapters, i.e. machines) to Claude OS
over the network. It needs **no hard disk and no OS**: just its EEPROM with the worker firmware.
Claude sees every worker's machines as if they were local, as `<worker id>/<address>`, and the
same permission rules apply (reads run, changes ask). Each worker has its own component limit,
and relays keep components apart, so the limits never add up: one worker per 16 machines (or
64 with a rack server) and as many workers as you like.

**Parts per worker** (either):
- a **Computer Case** with a CPU (tier 2 case: tier 2 CPU, 12 components; tier 3 case: tier 3
  CPU, 16), **one RAM stick** (the firmware needs very little), a **Network Card** and the EEPROM,
  cabled to its Adapters; or
- a **Server** in a rack (more components with component buses), same cards.

**Make the worker EEPROM** (on the main Claude OS computer):
1. Type `/worker-flash` and give the worker a name.
2. Take the **Claude BIOS EEPROM out** of the main computer (Claude OS keeps running) and put
   in the EEPROM that should become the worker. Claude OS writes the firmware with your
   computer's shared token.
3. Take that EEPROM out, put it in the worker, and put the Claude BIOS back.
   (If your computer refuses EEPROM swaps while running: the firmware is also saved as
   `/home/worker-firmware.lua`; flash it from OpenOS with `flash -q /home/worker-firmware.lua "Worker 1"`.)

**Wire it:**
```
  [main computer] --cable-- [Relay] --cable-- [Relay] --cable-- ...
                               |                 |
                     [worker 1 case/server]  [worker 2]
                        |   |   |               |  |
                   Adapters on its own cable   Adapters
```
- Each worker's Adapters sit on **its own cable network**; join the networks only through
  **Relays** (they pass messages, not components) or, in a rack, through **thin lines**.
- A message crosses at most **5 relays**. Avoid loops in the relay network.
- Relays also work wirelessly (with a Wireless Network Card inside, up to 400 blocks) or with
  Linked Cards (paired, any distance, across dimensions).
- Start the worker (it has no screen; if you give it a GPU and screen it shows a status line),
  then type `/workers` on the main computer. The top bar shows how many workers answered.

Claude can then say things like "list everything on the workers" or loop over them in Lua with
`remote.list(id)` and `remote.invoke(address, method, ...)`. A worker refuses to let the tools
use its internet card, network card, computer or EEPROM writes.

**Why workers cannot add memory to Claude's context:** every request to Claude is one block of
text that the internet card sends in one piece, from the one machine it sits in, so the whole
conversation has to fit in that machine's RAM (and the API only accepts the encrypted
connection the card makes, so it cannot be streamed from several machines). The largest context
therefore comes from the main computer's RAM: 4 MB with a Tier 3 server and 4 x Memory (Tier 3.5),
or up to 64 MB with Computronics' Magical Memory (endgame), of which Claude OS uses up to 3 MB
for history because that is about what Claude's context window holds.
Auto-compact keeps the important parts when a chat outgrows it.

**Terminal Server + Remote Terminal** (optional): a virtual screen and keyboard in a handheld
terminal, so you can use Claude OS away from the wall. 2 / 4 / 8 terminals per server tier.

### Computronics parts (GTNH 2.9 config and recipes checked)

| Part | Use with Claude OS | Recipe |
| --- | --- | --- |
| **Chat Box** | log lines into your client's `latest.log` (section 8) | crafting table, LV |
| **Rack Capacitor** | an energy buffer that sits in a rack slot (no adjacency bonus) and reports its charge | Assembler 240 EU/t: Advanced Circuit Board, a Capacitor, Microchips, glass, ink |
| **Light Board** / **Switch Board** | rack panels with 4 lights / 4 switches that programs control or read (`light_board`, `switch_board`); Claude can use them through `call_component` | Assembler 240 EU/t |
| **Beep Card**, **Sound Card**, **Noise Card** | sounds; Claude can play them through `call_component` | Assembler 480 / 960 EU/t |
| **Radar**, **Camera** | Claude can see nearby players and entities / distances | crafting table, HV parts |
| **Speech Box** | text to speech; needs MaryTTS installed in the instance (see the Computronics wiki) | |
| **Tape Drive** + **Cassette Tapes** | storage; Claude OS does not need it | |
| **Magical Memory (Creative)** | up to 64 MB RAM (see "The main server") | Extreme Crafting, UEV |
| **Adapter drivers** | the config turns on drivers for GregTech machines, GregTech digital chests, EnderIO, Storage Drawers, AE2 spatial IO and Draconic energy storage, so Adapters next to those blocks give Claude methods to read them | |

Every Computronics block counts as one component, like an Adapter.

## 4. Install

The files are in [`os/`](os/): `init.lua` (the OS kernel), modules (`app`, `agent`, `api`,
`ui`, `md`, `json`, `http`, `net`, `gfx`, `edit`, `store`, `tools`, `setup`), `bios.lua` (the
EEPROM BIOS), `worker.lua` (the worker firmware) and `claude-install.lua`. On the drive they become `/init.lua` and `/claude/*.lua`;
chats and settings go to `/claude/data/`, Claude's working folder is `/home`.

A blank EEPROM cannot write itself, and files have to reach the drive somehow, so the first
install needs one of these:

### A. From GitHub with a borrowed OpenOS floppy (easiest)

1. Craft an **OpenOS floppy** and a **Lua BIOS EEPROM** (or borrow them). Put the Lua BIOS in
   the case, the floppy in a Disk Drive next to the case (or in the case's disk slot).
2. Start the computer; OpenOS runs from the floppy.
3. Download and run the installer (it goes to OpenOS's RAM disk `/tmp`):

   ```
   wget -f https://raw.githubusercontent.com/northbyteprojects/claude-os-oc/main/os/claude-install.lua /tmp/ci.lua
   /tmp/ci.lua --net
   ```

   It downloads every file listed in `os/manifest.txt`, checks sizes and syntax, writes them to
   the hard disk, labels it "Claude OS", and offers to write the Claude BIOS to the EEPROM
   (answer **Y**; this replaces the Lua BIOS on that EEPROM).
4. Remove the floppy and reboot. OpenOS is not used again.

### B. Drag and drop (no internet needed for the install)

The GTNH build of OpenComputers accepts files dragged from your PC onto an open screen.
OpenOS saves dropped files in its current folder.

1. Boot the OpenOS floppy with the Lua BIOS as in A.
2. Make a folder on the hard disk and enter it, e.g. `mkdir /mnt/abc/inst` and `cd /mnt/abc/inst`
   (`abc` = first letters of the hard disk's address; `ls /mnt` lists them).
3. In Windows Explorer select the files in `os/` and drag them onto the open screen, in two
   batches (at most 16 files per drop; there are 17 plus `manifest.txt`).
4. Run `./claude-install.lua`, then remove the floppy and reboot. Delete `/inst` later if you like.

### C. Server files (no OpenOS at all)

If you can reach the server's files (FTP or the host's file manager):

1. Put the hard disk in the case and start the computer once with any EEPROM (a fresh Lua BIOS
   will say "no bootable medium"). Use an Analyzer on the case to read the hard disk's address.
2. On the server, copy into `world/opencomputers/<that address>/` (create the folder if missing;
   your world folder may have another name): `os/init.lua` as `init.lua`, and every other
   `os/*.lua` into a `claude/` subfolder. Skip `claude-install.lua`.
3. Start the computer with the Lua BIOS. It boots our `/init.lua` directly, and the first-start
   setup offers to write the Claude BIOS to the EEPROM.

### D. Paste (fallback)

With OpenOS running (as in A), `edit /mnt/abc/claude/app.lua`, paste the file's content with
Shift+Insert, save, repeat for each file (each is under 64 KB and 1000 lines, the paste limits),
then run `claude-install.lua` from the folder, or place `init.lua` and `claude/` by hand.

### Updating

In Claude OS type `/update`: it downloads `manifest.txt` and the changed files from this
repository, checks them, and restarts. Every file's SHA-256 is checked against the manifest
(any data card), and with a **Tier 3 Data Card** the manifest's **signature** is checked too:
releases are signed with a private key that only the publisher holds (EC P-256, ECDSA), so even
someone who took over the repository could not get changed files installed. The installer
checks the signature as well when it finds a Tier 3 card. You can also drop new OS files on the screen; Claude OS
offers to install them. The update source is the `update_url` setting.

## 5. First start

1. **Checks**: internet card and HTTP, screen size, video memory, RAM, keyboard, Data Card, EEPROM.
2. **API key**: paste it (Shift+Insert or middle click) or type it. It is checked against the
   API (`GET /v1/models`, free) before it is saved.
3. **Encryption (optional)**: with a tier 2+ Data Card you can enter a passphrase. The key is
   then stored AES-128 encrypted (key from SHA-256 of the passphrase and a random salt), and the
   passphrase is asked at every boot. Leave it empty to store the key in plain text.
4. **BIOS**: if the EEPROM does not hold the Claude BIOS yet, setup offers to write it. After
   that the computer boots Claude OS directly. The BIOS shows a readable error screen if
   anything fails, with R (reboot), O (boot another `/init.lua`, e.g. an OpenOS floppy, for
   repairs) and S (shut down).

## 6. Using it

Type and press **Enter**. Shift+Enter (or Ctrl+J) makes a new line. Ctrl+C interrupts Claude. (Esc never reaches an
OpenComputers computer: it closes the screen window, so Claude OS uses Ctrl+C to cancel.)

| Keys | |
| --- | --- |
| Enter / Shift+Enter | send / new line |
| Shift+Insert, middle click | paste (up to 64 KB, 1024 lines) |
| Up / Down | move in the text, or recall earlier messages |
| Ctrl+W, Ctrl+U, Ctrl+K | delete word / to line start / to line end |
| PgUp / PgDn, mouse wheel | scroll; Ctrl+Home / Ctrl+End jump to top / bottom |
| Ctrl+C | interrupt Claude; cancel a prompt; close settings (also F2) |
| Shift+Tab | cycle permission mode |
| Ctrl+N | new chat; Ctrl+Up/Down switch chats |
| F1 help, F2 settings, F3 sidebar, F4 task panel | |
| Tab | complete a `/command` |

Click a tool line or a thinking line to expand it. Click a chat in the sidebar to open it;
right-click to delete it.

**Commands**: `/run <file.lua>` (run a program full-screen, see below), `/new`, `/compact` (replace the history with a summary), `/model <name>`,
`/effort <low|medium|high|xhigh|max>`, `/mode <default|accept|plan|bypass>`, `/rename <title>`,
`/cost`, `/clear-tasks`, `/tape [format|compact <id>]`, `/pool [files|add|remove|verify|clean|compact]`, `/key`, `/flash`, `/flash-spare` (Claude BIOS onto a spare EEPROM), `/clone <drive> [data]` (copy Claude OS to another drive), `/update`, `/log`, `/lock` (only you can use the computer),
`/unlock`, `/workers` (find worker computers), `/worker-flash` (make a worker EEPROM), `/system <text>`,
`/reboot`, `/help`.

**Permission modes.** Default: reading files and listing components run at once; writing files,
running Lua and calling components ask first. Methods whose names start with get, is, has, list,
count or can run without asking (setting). Accept edits: file writes run too. Plan: read-only.
Bypass: nothing asks. At each prompt: **Y** yes, **A** yes for this tool for the rest of the chat,
**N** no. Claude OS files and the key are protected in every mode.

**Models.** Opus 5.5 (default), Sonnet 5.5, Haiku 5.5, Fable 5.2. Thinking is adaptive (Claude
decides how much to think); effort sets the depth and the token spend. With "Refusal fallbacks"
on, a request the model declines on policy grounds is retried by the API on a fallback model.

**Free memory** in the top bar is the figure after Lua's clean-up (the highest reading of the last
few seconds), because memory waiting to be collected makes the raw number jump around.

**How much Claude remembers.** Claude only sees what the computer sends with each message, so
a chat is kept under the **History budget** (settings, F2; "auto" = a quarter of the RAM:
512 KB on 2 MB, about 1 MB on a 4 MB server, at most 3 MB, which is roughly Claude's whole
1-million-token context window). The OS itself needs about 250 KB. Big histories cost more per
message: prompt caching makes the repeated part cheap (cache reads), but a 3 MB history is
around 750,000 tokens per request. With
**Auto-compact** on (default), a chat that nears the budget is summarized by Claude and the
history is replaced by that summary; this also happens in the middle of a long tool session,
after which Claude carries on. The full old turns are kept in an archive file beside the chat
(`/claude/data/chats/<id>.archive`). With auto-compact off, the oldest turns are dropped instead.
`/compact` does it on demand. For things that must survive across chats, ask Claude to keep
notes in a file such as `/home/notes.md`.

**Running programs.** There is no shell: `/run /mnt/4f3/pong.lua` (or a path under `/home`) runs a Lua
program full-screen, and Claude OS comes back when it ends. **Ctrl+Alt+C** stops any program.
Programs get the plain OpenComputers API (`component`, `computer.pullSignal` for keys and touch,
`unicode`) plus `require("component" | "computer" | "event")`, `event.pull` and `os.sleep`; there is
no `term`, `io` or `print`, so they draw with the GPU. Claude knows this in new chats, so you can
ask it to write a game or a monitoring screen and then `/run` it.

**Dropping files.** Drag files from your PC onto the open screen: they are saved in `/home`
(with their folder), where Claude can read them. Claude OS files are offered as an update.

## 7. Reading machines

Put an Adapter against a machine and connect it to the computer. GregTech machines show up
as `gt_machine` components. Ask Claude, for example:

- "What machines are connected? Which ones are idle?"
- "Watch the EBF for 5 minutes and tell me if it stops."
- "Write a Lua script in /home that prints the EU stored in every battery buffer."

Claude uses `list_components`, `component_info` (methods and docs), `call_component`
(e.g. `getSensorInformation`, `getEUStored`, `isMachineActive`) and `run_lua` for loops over many
machines.

## 8. Logs

Every boot, request, tool call, retry and crash is logged as one compact line,
`<epoch>.<n>|<level>|<message>` (levels D/I/W/E/X), to `/claude/data/log.txt` on the computer's
drive (in the server's world save). `/log` shows the last lines. To get them onto your PC:

| Route | Setup | Notes |
| --- | --- | --- |
| **Chat Box** (Computronics) | place one touching the computer; settings: Log to chat box = errors or all | lines appear in chat and in your client's `.minecraft/logs/latest.log`; `python tools/chatlog.py <path to .minecraft/logs>` extracts them. Nearby players see them too. |
| **Secret gist** (recommended) | create a secret gist on github.com; create a token that can only write gists (classic token with only the `gist` scope, or a fine-grained token with Gists read/write); settings: Log upload = gist, Log gist id, Log token | each batch becomes a comment on the gist (the card cannot send PATCH, so it cannot edit a file); `python tools/gistlog.py <gist id>` downloads them |
| **Your own receiver** | `python tools/logrecv.py --token <secret>` on a PC the server can reach (public address or a tunnel); settings: Log upload = url, Log URL, Log token | writes `logs/oc.log` |
| **Pastebin** | Log upload = pastebin, Log token = your Pastebin api_dev_key | one unlisted paste per error or crash; the link is logged |

Uploads go out every 5 minutes (gist, pastebin) or every few seconds (url), and soon after an
error. **What leaves the server is scrubbed**: debug lines never do; the API key, request /
message / tool ids, UUIDs and long hex strings, quoted strings (anything you or Claude wrote),
file paths outside `/claude`, player names and non-ASCII are removed, and lines are cut to 300
characters. Uploads carry a random install tag, never the computer's address. Your
conversations themselves are never logged.

## 9. Security and cost

- **The key lives on the server.** The hard disk's files are in the server's world save, and
  anyone with access to the server files (or OpenComputers' file access) can read a plain-text
  key. Requests leave from the server. Use a **dedicated key with a spend limit**, and consider
  the passphrase encryption (tier 2+ Data Card); the passphrase is never stored.
- Claude can run Lua and call components when you allow it. Whatever the mode (Bypass too),
  its tools can never use the **internet card**, **write the EEPROM**, make **raw calls on the
  boot drive**, or read the **key and settings files** (checked case-insensitively), so a
  prompt-injected Claude cannot send your key anywhere. Bypass mode still allows everything
  else; use it only on a computer where that is fine.
- On a shared server, `/lock` registers you as the computer's only user (OpenComputers
  `addUser`): other players can then neither type on it nor break it. `/unlock` undoes it.
- **Singleplayer**: the built-in server runs on your PC, so requests leave from your PC and the
  drive's files sit in your world save. OpenComputers' filter blocks private and local
  addresses, so the internet card cannot reach your PC or home network, and nothing in the
  sandbox can touch real files.
- **Data Card tiers:** the key encryption is AES-128 on Tier 2 and Tier 3 alike (OpenComputers
  offers no stronger cipher). Tier 3 adds public-key cryptography (EC keys, ECDH, ECDSA), which
  Claude OS uses to check that updates are signed by the release key.
- The key never appears in logs or on screen (only its first and last characters in settings).
- **Credit left**: an ordinary API key cannot read your account balance (only admin keys can, and
  one should never sit on a game computer). Enter your Console balance in settings ("Credit
  balance (estimate)") and the top bar shows `credit ~$…`, minus what this computer spends;
  re-enter it now and then, since spending elsewhere is not seen.
- **Cost**: the top bar shows the chat's cost and the session total. The whole history is
  cached (prompt caching), so follow-up turns mostly pay the cheap cache-read rate. Prices per
  million tokens (input / output): Opus 5.5 $4 / $20, Sonnet 5.5 $2 / $10, Haiku 5.5 $0.10 / $0.50,
  Fable 5.2 $8 / $40; cache writes cost 1.25x input. Check current prices on anthropic.com.

## 10. Troubleshooting

| Problem | Cause / fix |
| --- | --- |
| "The API rejected the request (400)" without details | The internet card cannot read error bodies (Java's HttpURLConnection throws on status >= 400 and OpenComputers never reads the error stream). Claude OS retries once without earlier thinking blocks. The log has the request id. Try `/compact` or a new chat. |
| 401 | Wrong or revoked key: `/key`. |
| 429 / 529 | Rate limited / overloaded: retried automatically with backoff. |
| "http requests are unavailable" | `enableHttp` is false on the server. |
| Nothing happens after sending | Check the status line; long thinking can take a while. Ctrl+C interrupts. |
| "too long without yielding" in a run_lua result | The machine stops code that runs ~5 s without calling a component or `sleep()`. |
| Screen is 80x25 or smaller | Tier 2 GPU or screen; tier 3 for both gives 160x50. |
| Boot error screen | Read the message; R reboots, O boots another `/init.lua` (e.g. OpenOS floppy) to repair. |
| Out of memory | Lower "History budget" or "Max tokens", `/compact`, or add RAM. |

## 11. How it works, and testing

- `bios.lua` (3.5 KB): finds the drive with `/init.lua` and `/claude/app.lua` (the EEPROM's
  saved boot drive first), runs it, and shows errors.
- `init.lua`: the kernel: path-based file access over all drives (`/`, `/tmp`, `/mnt/<id>/`),
  `require`, an event queue that never loses signals, the log sinks, a crash screen.
- `gfx.lua`: draws into a GPU video-memory buffer (free in this OpenComputers build) and shows
  each frame with one `bitblt`, so there is no flicker.
- `http.lua`: requests over the internet card and an SSE parser. `api.lua`: the Messages API
  (`anthropic-version: 2026-10-21`, streaming, adaptive thinking, effort, automatic prompt
  caching, refusal fallbacks), stream assembly, usage and cost.
- `agent.lua`: the loop (stream, run tools with permission prompts, repeat), retries, history
  trimming that keeps preserved thinking valid, `/compact`.
- `tools.lua`, `ui.lua`, `md.lua`, `edit.lua`, `store.lua`, `setup.lua`, `app.lua`: tools,
  screen, Markdown, text editing, storage, setup, and the main loop.

Facts it relies on, read from OpenComputers 1.12.71: `internet.request` returns a handle;
`read()` returns `""` while no data is buffered, `nil` at the end, at most 2048 bytes;
`finishConnect()` raises for HTTP >= 400; the POST body uses the JVM's default charset (so the
JSON is sent as pure ASCII); `string.find/match/gmatch/gsub` on strings of 500+ bytes run a
very slow pure-Lua pattern engine in the sandbox, so the OS uses plain finds on long strings;
pastes arrive as one `clipboard` signal per line; dropped files arrive as `drop_file`
signals; GPU VRAM operations cost no call budget.

**Tests** (outside the game, on OpenComputers' own Lua 5.2 and 5.3 natives taken from the mod
jar, run through a small Java runner; needs a JDK and the OpenComputers jar):

```
bash test/run.sh both test/test_json.lua    # JSON round trips, escapes, 700 KB documents
bash test/run.sh both test/test_md.lua      # Markdown and wrapping
bash test/run.sh both test/test_core.lua    # SSE parser, API body, fallback echo, editor
bash test/run.sh both test/test_sim.lua     # boots the whole OS in a simulated computer twice
bash test/run.sh both test/test_syntax.lua
python test/check_sizes.py                  # EEPROM, drop and paste limits; writes os/manifest.txt
```

`test/strict.lua` makes any pattern call on a 500+ byte string fail, like the slow path in the
game. `test/ocsim.lua` simulates GPU (with VRAM and bitblt), drives, EEPROM, internet card,
keyboard, clipboard, file drops and a Data Card; `test_sim.lua` drives a first-run setup,
key encryption, BIOS flash, a streamed reply with thinking, text and three tool calls (one
needing permission), a file drop, a reboot into our BIOS, a 429 retry and reopening a chat.

Not covered by the tests (needs the game): the real network and API, real GPU colours and
font, the real `unicode` widths, timing and call budgets, real Data Card crypto, Adapter
components, and the Chat Box.

`OC_JAR` points `test/run.sh` at an OpenComputers jar (default: a GTNH instance copy one
folder up); `JDK` at a JDK's `bin` folder.
