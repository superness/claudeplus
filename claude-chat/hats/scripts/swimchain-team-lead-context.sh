#!/bin/bash
# Context script for SwimChain Team Lead hat
# Gathers infrastructure state so the agent doesn't waste time on diagnostics.
# Target: <5 seconds, <50 lines output.

SWIMCHAIN="/mnt/c/github/swimchain"
PROXY_PORT=8081
TMPDIR=$(mktemp -d)
trap "rm -rf $TMPDIR" EXIT

# --- Fire all slow calls in parallel ---
curl -s --connect-timeout 1 --max-time 2 -X POST http://localhost:19736/rpc \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"get_sync_status","id":1}' > "$TMPDIR/genesis_rpc" 2>/dev/null &

curl -s --connect-timeout 1 --max-time 2 -X POST http://localhost:19746/rpc \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","method":"get_sync_status","id":1}' > "$TMPDIR/alpha_rpc" 2>/dev/null &

# Read tabs directly from disk (avoid self-deadlock: execSync blocks the proxy event loop,
# so curling the proxy from within a context script would always timeout)
TABS_FILE="/mnt/c/github/claudeplus/proxy/api-tabs.json"
[ -f "$TABS_FILE" ] && cp "$TABS_FILE" "$TMPDIR/tabs" 2>/dev/null &

git -C "$SWIMCHAIN" diff --name-only > "$TMPDIR/git_diff" 2>/dev/null &

find "$SWIMCHAIN/src" -name "*.rs" -newer "$SWIMCHAIN/target/release/sw" > "$TMPDIR/stale_rs" 2>/dev/null &

wait

# --- Output ---
echo "=== SWIMCHAIN INFRASTRUCTURE STATUS ==="
echo ""

# Nodes
echo "## Nodes"
GENESIS_PID=$(pgrep -f '\-\-listen.*:19735' 2>/dev/null | head -1)
if [ -n "$GENESIS_PID" ]; then
  G=$(cat "$TMPDIR/genesis_rpc" 2>/dev/null)
  GP=$(echo "$G" | grep -oP '"peer_count":\s*\K[0-9]+' 2>/dev/null || echo "?")
  GH=$(echo "$G" | grep -oP '"chain_height":\s*\K[0-9]+' 2>/dev/null || echo "?")
  GS=$(echo "$G" | grep -oP '"state":\s*"\K[^"]+' 2>/dev/null || echo "?")
  echo "Genesis: RUNNING (PID $GENESIS_PID) | RPC 19736 | peers=$GP height=$GH state=$GS"
else
  echo "Genesis: STOPPED"
fi

ALPHA_PID=$(pgrep -f '\-\-listen.*:19745' 2>/dev/null | head -1)
if [ -n "$ALPHA_PID" ]; then
  A=$(cat "$TMPDIR/alpha_rpc" 2>/dev/null)
  AP=$(echo "$A" | grep -oP '"peer_count":\s*\K[0-9]+' 2>/dev/null || echo "?")
  AH=$(echo "$A" | grep -oP '"chain_height":\s*\K[0-9]+' 2>/dev/null || echo "?")
  AS=$(echo "$A" | grep -oP '"state":\s*"\K[^"]+' 2>/dev/null || echo "?")
  echo "Alpha:   RUNNING (PID $ALPHA_PID) | RPC 19746 | peers=$AP height=$AH state=$AS"
else
  echo "Alpha:   STOPPED"
fi
echo ""

# Forum Clients
echo "## Forum Clients"
VITE_PIDS=$(pgrep -f 'vite.*forum-client' 2>/dev/null)
if [ -n "$VITE_PIDS" ]; then
  while read -r pid; do
    PORT=$(ss -tlnp 2>/dev/null | grep "pid=$pid" | grep -oP ':(\d+)' | head -1 | tr -d ':')
    [ -n "$PORT" ] && echo "forum-client on :$PORT (PID $pid)" || echo "forum-client (PID $pid, port unknown)"
  done <<< "$VITE_PIDS"
else
  echo "No forum-client instances running"
fi
echo ""

# Binary Staleness
echo "## Binary vs Source"
if [ -f "$SWIMCHAIN/target/release/sw" ]; then
  STALE=$(cat "$TMPDIR/stale_rs" 2>/dev/null)
  if [ -n "$STALE" ]; then
    COUNT=$(echo "$STALE" | wc -l)
    echo "WARNING: $COUNT Rust source files newer than binary"
    echo "$STALE" | head -3 | sed 's|.*/src/|  src/|'
    [ "$COUNT" -gt 3 ] && echo "  ... and $((COUNT - 3)) more"
  else
    echo "Binary is up-to-date with source"
  fi
else
  echo "No release binary found"
fi
echo ""

# Team Tabs
echo "## Team (Chat API Tabs)"
TABS=$(cat "$TMPDIR/tabs" 2>/dev/null)
if [ -n "$TABS" ] && echo "$TABS" | grep -q '"tabs"'; then
  echo "$TABS" | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    tabs = data.get('tabs', {})
    core = ['QA-Tester','Bug-Fixer','Feature-Lead','Screenshot-Doc']
    for tid, tdata in tabs.items():
        if tid in core:
            msgs = len(tdata.get('messages', []))
            print(f'  {tid}: {msgs} messages')
    print(f'  Total tabs: {len(tabs)}')
except:
    print('  (parse error)')
" 2>/dev/null
else
  echo "  No tab data available"
fi
echo ""

# Recent Errors
echo "## Recent Errors"
GENESIS_LOG="$SWIMCHAIN/node-genesis-testnet.log"
if [ -f "$GENESIS_LOG" ]; then
  ERRORS=$(tail -200 "$GENESIS_LOG" 2>/dev/null | grep -i "error\|panic\|failed" | tail -3)
  [ -n "$ERRORS" ] && echo "$ERRORS" | sed 's/^/  /' || echo "  No recent errors in genesis log"
else
  echo "  No genesis log found"
fi
echo ""

# Git (modified tracked files only)
echo "## Git (Modified Tracked Files)"
MODIFIED=$(cat "$TMPDIR/git_diff" 2>/dev/null)
if [ -n "$MODIFIED" ]; then
  COUNT=$(echo "$MODIFIED" | wc -l)
  echo "$MODIFIED" | head -10 | sed 's/^/  /'
  [ "$COUNT" -gt 10 ] && echo "  ... and $((COUNT - 10)) more"
else
  echo "  No modified tracked files"
fi

echo ""
echo "=== END STATUS ==="
