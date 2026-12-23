#!/usr/bin/env bash
# Host mlx-community/Inkling-2-Mini-oQ3e-mtp on the 16 GB M1 MacBook Air with oMLX (Lightning MTP on).
#
# From this Mac (the only commands you normally need):
#   ./inkling_host.sh air-setup        # ONE command: copies this script to the Air and runs `setup` there
#                                      # (asks for the Air's sudo password once, for the GPU memory limit)
#   ./inkling_host.sh codex            # Codex TUI on Inkling (your ~/.codex config untouched)
#   ./inkling_host.sh chat             # plain interactive chat in the terminal (history, streaming)
#   ./inkling_host.sh ask "prompt"     # one-shot question (runs through SSH; nothing exposed on the network)
#   ./inkling_host.sh tunnel           # localhost:8000 here -> the Air's server, for OpenAI-compatible clients
#   ./inkling_host.sh air-status       # server state, memory, recent log
#
# On the Air (air-setup runs `setup`, which runs all of these):
#   install   oMLX 0.8.4 via uv tool install (Homebrew's build is broken on macOS 26.2)
#   download  ~13.7 GB into the HF cache (resumable)
#   tune [MB] sudo sysctl iogpu.wired_limit_mb (default 14336) + LaunchDaemon so it survives reboots
#   start     LaunchAgent that keeps the server up, but yields the GPU to training: while train.py,
#             ablate.py or sft.py runs or ~/nanogpt-chat/queue has a running/pending job, oMLX is stopped;
#             it starts again when they finish
#   stop      remove the LaunchAgent and stop the server
#   status    limit, memory, server health, log tail
#   undo      stop + GPU limit back to the macOS default + remove the LaunchDaemon
#
# Memory: the weights are 12.74 GiB. macOS lets Metal wire only ~2/3 of RAM (~10.7 GiB) by default, so the
# model can't load without raising iogpu.wired_limit_mb. 14336 MB leaves ~2 GiB for macOS: OK headless, not
# with Firefox open. If you see jetsam kills / heavy swap: ./inkling_host.sh tune 13824 (on the Air).
set -euo pipefail

MODEL="mlx-community/Inkling-2-Mini-oQ3e-mtp"
MODEL_ID="mlx-community--Inkling-2-Mini-oQ3e-mtp"   # oMLX's id for an HF-cache model
LIMIT_MB_DEFAULT=14336
PORT=8000
OMLX="$HOME/.local/bin/omlx"   # uv tool install (Homebrew python@3.11 breaks on macOS 26.2: pyexpat)
KEYFILE="$HOME/.omlx/inkling_api_key"
LOG="$HOME/.omlx/inkling.log"
AGENT_LABEL=local.inkling.omlx
AGENT="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
DAEMON=/Library/LaunchDaemons/local.iogpu-wired-limit.plist
GPU_JOBS='train\.py|ablate\.py|sft\.py'
JOBQ="$HOME/nanogpt-chat/queue"   # jobq.sh: anything running or pending there gets the GPU first
AIR="${INKLING_AIR:-air}"   # ssh host alias of the Air (from this Mac)

key() { cat "$KEYFILE"; }
gpu_busy() { pgrep -f "$GPU_JOBS" >/dev/null || [ -n "$(find "$JOBQ/running" "$JOBQ/pending" -type f 2>/dev/null | head -1)" ]; }

install_omlx() {
  # Not Homebrew: its python@3.11 bottle needs a newer /usr/lib/libexpat than macOS 26.2 ships (ensurepip fails).
  # uv's managed Python bundles its own expat. Same version the Homebrew formula pins.
  [ -x "$OMLX" ] || uv tool install --python 3.11 --managed-python "omlx @ git+https://github.com/jundot/omlx@v0.8.4"
  "$OMLX" --version
}

download() { uvx --from huggingface_hub hf download "$MODEL" </dev/null; }

tune() {
  local mb="${1:-$LIMIT_MB_DEFAULT}" total_mb
  total_mb=$(( $(sysctl -n hw.memsize) / 1024 / 1024 ))
  [ "$mb" -le $(( total_mb - 1536 )) ] || { echo "refusing: $mb MB leaves <1.5 GiB for macOS" >&2; exit 1; }
  sudo sysctl iogpu.wired_limit_mb="$mb"
  sudo tee "$DAEMON" >/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.iogpu-wired-limit</string>
  <key>ProgramArguments</key><array><string>/usr/sbin/sysctl</string><string>iogpu.wired_limit_mb=$mb</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
  sudo chown root:wheel "$DAEMON"; sudo chmod 644 "$DAEMON"
  echo "iogpu.wired_limit_mb=$mb (reapplied at boot)"
}

start() {
  mkdir -p "$HOME/.omlx" "$HOME/Library/LaunchAgents"
  [ -s "$KEYFILE" ] || { (umask 077; openssl rand -hex 24 > "$KEYFILE"); }
  cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME/inkling_host.sh</string><string>_run</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
EOF
  launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$AGENT"
  echo "server agent installed; log: $LOG"
}

stop() {
  launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
  rm -f "$AGENT"
  pkill -f "omlx serve --host 127.0.0.1 --port $PORT" 2>/dev/null || true
  echo "server stopped"
}

# LaunchAgent body: wait for the GPU to be free, serve, enable MTP; stop serving if training starts.
_run() {
  local k; k=$(key)
  while gpu_busy; do
    echo "$(date '+%F %T') GPU busy (training or jobq queue); waiting"; sleep 60
  done
  [ "$(sysctl -n iogpu.wired_limit_mb)" -ge 13000 ] || echo "WARN: iogpu.wired_limit_mb is low; the model may not load"
  echo "$(date '+%F %T') starting oMLX"
  caffeinate -is -w $$ &
  # loopback only: reach it through SSH (ask / tunnel). balanced guard would keep 3+ GB free -> too much here.
  "$OMLX" serve --host 127.0.0.1 --port "$PORT" --api-key "$k" --memory-guard aggressive \
    --max-concurrent-requests 1 --no-cache &
  local pid=$!
  for _ in $(seq 60); do curl -sf "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 2; done
  curl -sf -X PUT -H "Authorization: Bearer $k" -H 'Content-Type: application/json' \
    -d '{"mtp_enabled": true}' "http://127.0.0.1:$PORT/admin/api/models/$MODEL_ID/settings" >/dev/null \
    && echo "Lightning MTP enabled for $MODEL_ID" || echo "WARN: could not enable MTP (model not discovered yet?)"
  while kill -0 "$pid" 2>/dev/null; do
    if gpu_busy; then
      echo "$(date '+%F %T') training/queue job started; stopping oMLX to free memory"; kill "$pid"; wait "$pid" || true; exit 0
    fi
    sleep 10
  done
  wait "$pid"
}

status() {
  echo "iogpu.wired_limit_mb=$(sysctl -n iogpu.wired_limit_mb) | $(memory_pressure | tail -1)"
  echo "disk free: $(df -h "$HOME" | awk 'NR==2{print $4}') | model: $(du -shL ~/.cache/huggingface/hub/models--${MODEL_ID}/snapshots 2>/dev/null | cut -f1) of 13.7G"
  pgrep -fl "$GPU_JOBS" | cut -c1-120 || true
  echo "jobq: $(find "$JOBQ/running" -type f 2>/dev/null | wc -l | tr -d " ") running, $(find "$JOBQ/pending" -type f 2>/dev/null | wc -l | tr -d " ") pending"
  if curl -sf "http://127.0.0.1:$PORT/health" >/dev/null; then echo "server: UP on 127.0.0.1:$PORT"; else echo "server: down"; fi
  if [ -f "$LOG" ]; then tail -5 "$LOG"; fi
}

case "${1:-}" in
  # ---- run on this Mac
  air-setup)
    scp -q "$0" "$AIR:inkling_host.sh"
    ssh -t "$AIR" 'chmod +x ~/inkling_host.sh && ~/inkling_host.sh setup'
    ;;
  ask)
    shift; [ $# -gt 0 ] || { echo "usage: $0 ask \"prompt\"" >&2; exit 1; }
    body=$(python3 -I -c 'import json,sys; print(json.dumps({"model": sys.argv[1], "max_tokens": 1024,
      "messages": [{"role": "user", "content": sys.argv[2]}]}))' "$MODEL_ID" "$*")
    printf '%s' "$body" | ssh "$AIR" "curl -sS -H \"Authorization: Bearer \$(cat ~/.omlx/inkling_api_key)\" \
      -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:$PORT/v1/chat/completions" |
      python3 -I -c '
import json, sys
raw = sys.stdin.read()
try: r = json.loads(raw)
except ValueError: sys.exit("no reply from the server on the Air (is it up? ./inkling_host.sh air-status)" + (": " + raw[:200] if raw.strip() else ""))
print(r["choices"][0]["message"]["content"] if "choices" in r else r)'
    ;;
  chat)
    # terminal chat with history, streamed; tunnels to the Air for the session. /reset clears, /quit or Ctrl-D exits
    LPORT=18000
    ssh -o BatchMode=yes "$AIR" "curl -sf http://127.0.0.1:$PORT/health >/dev/null" \
      || { echo "server is not up on the Air (check: $0 air-status)" >&2; exit 1; }
    ssh -N -o ExitOnForwardFailure=yes -L "$LPORT:127.0.0.1:$PORT" "$AIR" & TPID=$!
    trap 'kill $TPID 2>/dev/null' EXIT
    INKLING_KEY=$(ssh "$AIR" 'cat ~/.omlx/inkling_api_key') && export INKLING_KEY
    for _ in $(seq 20); do curl -sf "http://127.0.0.1:$LPORT/health" >/dev/null && break; sleep 0.3; done
    PY=$(cat <<'PY'
import json, os, sys, urllib.request
url, model, key = sys.argv[1], sys.argv[2], os.environ["INKLING_KEY"]
msgs = []
print(f"chatting with {model}  (/reset clears history, /quit or Ctrl-D exits)")
while True:
    try:
        text = input("\n\033[1myou>\033[0m ").strip()
    except (EOFError, KeyboardInterrupt):
        print(); break
    if not text: continue
    if text == "/quit": break
    if text == "/reset": msgs.clear(); print("(history cleared)"); continue
    msgs.append({"role": "user", "content": text})
    req = urllib.request.Request(url, json.dumps({"model": model, "messages": msgs, "stream": True,
        "max_tokens": 4096}).encode(), {"Content-Type": "application/json", "Authorization": f"Bearer {key}"})
    reply, thinking = "", False
    print("\033[1minkling>\033[0m ", end="", flush=True)
    try:
        with urllib.request.urlopen(req, timeout=600) as r:
            for line in r:
                line = line.decode().strip()
                if not line.startswith("data: ") or line == "data: [DONE]": continue
                ch = json.loads(line[6:]).get("choices") or [{}]
                d = ch[0].get("delta", {})
                if d.get("reasoning_content"):          # thinking, shown dimmed
                    if not thinking: print("\033[2m", end=""); thinking = True
                    print(d["reasoning_content"], end="", flush=True)
                if d.get("content"):
                    if thinking: print("\033[0m\n", end=""); thinking = False
                    print(d["content"], end="", flush=True); reply += d["content"]
    except KeyboardInterrupt:
        print("\033[0m\n(interrupted)")
    except Exception as e:
        print(f"\033[0m\n(error: {e})"); msgs.pop(); continue
    print("\033[0m")
    msgs.append({"role": "assistant", "content": reply})
PY
)
    python3 -I -c "$PY" "http://127.0.0.1:$LPORT/v1/chat/completions" "$MODEL_ID"
    ;;
  codex)
    # Codex's TUI against the Air (oMLX serves /v1/responses). Provider passed with -c: ~/.codex/config.toml
    # is not touched. Read-only sandbox: it can look at files but not change them. Extra args go to codex.
    shift
    LPORT=18000
    ssh -o BatchMode=yes "$AIR" "curl -sf http://127.0.0.1:$PORT/health >/dev/null" \
      || { echo "server is not up on the Air (check: $0 air-status)" >&2; exit 1; }
    ssh -N -o ExitOnForwardFailure=yes -L "$LPORT:127.0.0.1:$PORT" "$AIR" & TPID=$!
    trap 'kill $TPID 2>/dev/null' EXIT
    INKLING_API_KEY=$(ssh "$AIR" 'cat ~/.omlx/inkling_api_key') && export INKLING_API_KEY
    for _ in $(seq 20); do curl -sf "http://127.0.0.1:$LPORT/health" >/dev/null && break; sleep 0.3; done
    SANDBOX=(-s read-only); for a in "$@"; do case "$a" in -s|--sandbox|--sandbox=*) SANDBOX=();; esac; done
    codex ${SANDBOX[@]+"${SANDBOX[@]}"} \
      -c model_provider=inkling \
      -c 'model_providers.inkling.name="Inkling on the Air (oMLX)"' \
      -c "model_providers.inkling.base_url=\"http://127.0.0.1:$LPORT/v1\"" \
      -c 'model_providers.inkling.env_key="INKLING_API_KEY"' \
      -c 'model_providers.inkling.wire_api="responses"' \
      -m "$MODEL_ID" "$@"
    ;;
  tunnel)
    echo "OpenAI-compatible: base_url=http://127.0.0.1:$PORT/v1  model=$MODEL_ID"
    echo "api key: $(ssh "$AIR" 'cat ~/.omlx/inkling_api_key')   (Ctrl-C closes the tunnel)"
    exec ssh -N -L "$PORT:127.0.0.1:$PORT" "$AIR"
    ;;
  air-status) ssh "$AIR" '~/inkling_host.sh status' ;;
  # ---- run on the Air
  setup)
    install_omlx
    download
    tune "${2:-$LIMIT_MB_DEFAULT}"
    start
    status
    ;;
  install) install_omlx ;;
  download) download ;;
  tune) tune "${2:-$LIMIT_MB_DEFAULT}" ;;
  start) start ;;
  stop) stop ;;
  _run) _run ;;
  status) status ;;
  undo)
    stop
    sudo sysctl iogpu.wired_limit_mb=0
    sudo rm -f "$DAEMON"
    ;;
  *) sed -n '2,22p' "$0"; exit 1 ;;
esac
