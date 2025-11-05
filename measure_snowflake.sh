#!/usr/bin/env bash
set -euo pipefail

### === CONFIG ===
CONTAINER="${CONTAINER:-snow_test}"  # docker container name from ./snowbox_run
BROKER_ADDR="127.0.0.1:8080"
RELAY_ADDR="127.0.0.1:9900"
STUN="stun:stun.l.google.com:19302"      

# Phase durations (seconds)
IDLE_SECS=120
TRIO_SECS=120
LOAD_SECS=120

# Output log files
TS=$(date +"%Y%m%d_%H%M%S")
OUTDIR="./snowflake-measure-$TS"
PM_LOG="$OUTDIR/powermetrics.log"
HOST_LOG="$OUTDIR/host_marks.log"
echo "Output dir: $OUTDIR"
mkdir -p "$OUTDIR"

command -v /usr/bin/powermetrics >/dev/null || { echo "powermetrics not found at /usr/bin/powermetrics"; exit 1; }

### === HELPERS ===
# phase_mark () {
#   local msg="$1"
#   local now=$(date +%s)
#   local line="==== $msg @ $now ===="
#   # append to BOTH logs without sudo
#   echo "$line" >> "$PM_LOG"
#   echo "$line" >> "$HOST_LOG"
# }

phase_mark () {
  local msg="$1"; local now=$(date +%s); local line="==== $msg @ $now ===="
  echo "$line" >> "$PM_LOG"
  echo "$line" >> "$HOST_LOG"
}



die () { echo "ERROR: $*" >&2; exit 1; }

need_container () {
  if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
    die "Container '$CONTAINER' is not running. Start it with ./snowbox_run first."
  fi
}

docker_bg () {
  docker exec -d "$CONTAINER" bash -lc "$1"
}

docker_fg () {
  docker exec  "$CONTAINER" bash -lc "$1"
}

cleanup () {
  echo
  echo "== Cleanup =="
  docker_bg "pkill -f snowflake-client || true"
  docker_bg "pkill -f 'tor -f' || true"
  docker_bg "pkill -f snowflake-proxy || true"
  docker_bg "pkill -f snowflake-server || true"
  docker_bg "pkill -f snowflake-broker || true"

  if [[ -n "${PM_PID:-}" ]] && ps -p "$PM_PID" >/dev/null 2>&1; then
    sudo kill "$PM_PID" || true
    wait "$PM_PID" 2>/dev/null || true
  fi

  echo "Logs saved in: $OUTDIR"
}
trap cleanup EXIT

### === PRECHECKS ===
need_container

docker_fg "command -v ss >/dev/null || (sudo apt-get update && sudo apt-get install -y iproute2 >/dev/null)"

echo "== Pre-flight (may be empty if nothing started yet) =="
docker_fg "ss -ltnp | grep -E '(127\\.0\\.0\\.1:8080|127\\.0\\.0\\.1:9900)' || true" || true

### === START ONE CONTINUOUS POWERMETRICS ===
echo "== Starting powermetrics (one continuous run)..."
sudo /usr/bin/powermetrics --samplers cpu_power,thermal --show-process-energy -i 1000 \
  > "$PM_LOG" 2>&1 & PM_PID=$!
sleep 1
chmod a+rw "$PM_LOG" || true

phase_mark "POWERMETRICS_STARTED (PID=$PM_PID)"

### === PHASE 1: IDLE ===
phase_mark "PHASE:IDLE_START"
echo "== IDLE: sleeping ${IDLE_SECS}s =="
sleep "$IDLE_SECS"

### === PHASE 2: START LOCAL TRIO (broker, server, proxy) ===
phase_mark "PHASE:TRIO_START"
echo "== Starting broker/server/proxy inside container =="

# BROKER (plaintext for localhost): needs --disable-tls
docker_bg "nohup /home/snowflake/bin/snowflake-broker \
  -addr ${BROKER_ADDR} \
  --disable-tls \
  >> ~/broker.log 2>&1 &"

# SERVER (managed PT): bind via TOR_PT_* env vars, disable TLS
docker_bg "\
  export TOR_PT_MANAGED_TRANSPORT_VER=1; \
  export TOR_PT_SERVER_TRANSPORTS=websocket-plaintext-unsafe; \
  export TOR_PT_SERVER_BINDADDR=websocket-plaintext-unsafe-127.0.0.1:9900; \
  export TOR_PT_EXTENDED_SERVER_PORT=127.0.0.1:1; \
  nohup /home/snowflake/bin/snowflake-server \
    --disable-tls \
    -unsafe-logging \
    >> ~/server.log 2>&1 &"

# PROXY (registers with local broker, uses local server)
docker_bg "nohup /home/snowflake/bin/snowflake-proxy \
  -broker http://${BROKER_ADDR} \
  -relay  ws://127.0.0.1:9900 \
  -unsafe-logging \
  >> ~/proxy.log 2>&1 &"

# Verify
sleep 3
echo "== Verifying listeners =="
docker_fg "ss -ltnp | grep -E '(127\\.0\\.0\\.1:8080|127\\.0\\.0\\.1:9900)' || true" || true

echo "== TRIO: sleeping ${TRIO_SECS}s =="
sleep "$TRIO_SECS"

### === PHASE 3: START CLIENT ===
phase_mark "PHASE:LOAD_START"
echo "== Starting client (prefers snowflake-client; falls back to Tor) =="

HAS_CLIENT=$(docker_fg "[ -x /home/snowflake/bin/snowflake-client ] && echo yes || echo no")
if [[ "$HAS_CLIENT" == "yes" ]]; then
  docker_bg "nohup /home/snowflake/bin/snowflake-client \
    -broker http://${BROKER_ADDR} \
    -stun ${STUN} \
    >> ~/client.log 2>&1 &"
  phase_mark "CLIENT: snowflake-client started"
else
  echo "!! Standalone snowflake-client not found. Attempting Tor fallback (requires snowflake-client)."
  docker_bg "command -v tor >/dev/null || (sudo apt-get update && sudo apt-get install -y tor)"
  docker_bg "cat > ~/torrc-client.local <<'EOF'
UseBridges 1
ClientTransportPlugin snowflake exec /home/snowflake/bin/snowflake-client -broker http://${BROKER_ADDR} -stun ${STUN}
Bridge snowflake 127.0.0.1:1
Log notice stdout
EOF"
  docker_bg "nohup tor -f ~/torrc-client.local >> ~/tor.log 2>&1 &"
  phase_mark "CLIENT: tor started (see tor.log)"
fi

echo "== LOAD: sleeping ${LOAD_SECS}s =="
sleep "$LOAD_SECS"

### === DONE ===
phase_mark "PHASE:END"
echo "== Stopping processes and powermetrics =="
# trap will run cleanup()
exit 0
