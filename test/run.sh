#!/usr/bin/env bash
# Runs a Lua test file under OpenComputers' own Lua (the JNLua natives inside the OC jar),
# so tests see the same Lua 5.2 / 5.3 the game runs.
#   bash opencomputers-claude/test/run.sh [52|53|both] test/test_json.lua [args...]
# Paths after the version are relative to opencomputers-claude/.
# OC_JAR overrides the jar; the default is the repo's 2.9.0 instance copy.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
JDK="${JDK:-/c/Program Files/Eclipse Adoptium/jdk-25.0.5.8-hotspot/bin}"
OC_JAR="${OC_JAR:-$(ls "$REPO"/GT_New_Horizons_2.9.0_Java_17-26/.minecraft/mods/OpenComputers-*.jar | head -1)}"
B="$HERE/.build"
if [ ! -f "$B/LuaRun.class" ] || [ ! -f "$B/stock_bios.lua" ] || [ "$HERE/LuaRun.java" -nt "$B/LuaRun.class" ]; then
  mkdir -p "$B"
  (cd "$B" && "$JDK/jar" xf "$OC_JAR" assets/opencomputers/lib/libjnlua52-windows-x86_64.dll assets/opencomputers/lib/libjnlua53-windows-x86_64.dll \
     assets/opencomputers/lua/bios.lua \
     && mv assets/opencomputers/lib/*.dll . && mv assets/opencomputers/lua/bios.lua stock_bios.lua && rm -rf assets)
  "$JDK/javac" -nowarn -cp "$OC_JAR" -d "$B" "$HERE/LuaRun.java"
fi
VER="$1"; shift
FILE="$1"; shift
cd "$ROOT"
CP="$(cygpath -w "$OC_JAR");$(cygpath -w "$B")"
run() { local v="$1"; shift; "$JDK/java" --enable-native-access=ALL-UNNAMED -cp "$CP" LuaRun "$v" "$FILE" "$@"; }
if [ "$VER" = both ]; then
  echo "== Lua 5.2"; run 52 "$@"
  echo "== Lua 5.3"; run 53 "$@"
else
  run "$VER" "$@"
fi
