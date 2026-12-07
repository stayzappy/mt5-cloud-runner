#!/usr/bin/env bash
# ==============================================================================
# MT5 Cloud Runner Harness - Headless Cloud Session Bootstrapper
# Pulls compiled standalone engine over-the-air (OTA) and executes in window-mode
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"

mkdir -p logs data

# Relay slot identity (set by the workflow; defaults to blue). Distinct slots let
# a replacement runner boot while the active one keeps trading.
export RUNNER_SLOT="${RUNNER_SLOT:-blue}"
echo "[Cloud Harness] Relay slot: ${RUNNER_SLOT}"

echo "===================================================================="
echo "   STARTING MT5 CLOUD RUNNER HARNESS (HEADLESS MULTI-ACCOUNT)"
echo "   Host Time (UTC): $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "===================================================================="

# Weekend Dormancy Check (Saturday / Sunday in WAT)
DAY_OF_WEEK=$(TZ="Africa/Lagos" date +%u)
WAT_MINUTES=$(TZ="Africa/Lagos" date '+%H %M' | awk '{printf "%d", ($1*60)+$2}')
if [ "$DAY_OF_WEEK" -ge 6 ] && [ "${FORCE_RUN:-false}" != "true" ]; then
    # Pre-market warmup: Sunday 23:45-24:00 WAT boots the fleet ahead of Monday's
    # 00:15 open (the worker dispatches at 23:45; the engine's warmup exit-exemption
    # keeps the runner alive until the open). Saturday stays fully dormant.
    if [ "$DAY_OF_WEEK" -eq 7 ] && [ "$WAT_MINUTES" -ge 1425 ]; then
        echo "[Cloud Harness] Pre-market warmup window (Sun 23:45 WAT): proceeding with Monday pre-boot."
    else
        echo "[Cloud Harness] Weekend Dormancy: Markets closed. Standby until Monday 00:15 WAT. Clean exit."
        exit 0
    fi
fi

# 1. Download compiled standalone engine binary from private release (OTA)
echo "[Cloud Harness] Pulling latest standalone engine binary from private repository..."
gh release download latest-engine \
    --repo stayzappy/mt5-forex-bot \
    --pattern "mt5_trader_engine-linux-x86_64.tar.gz" \
    --clobber

tar -xzf mt5_trader_engine-linux-x86_64.tar.gz
chmod +x mt5_trader_engine

echo "[Cloud Harness] Engine binary verified: $(./mt5_trader_engine --help | head -n 2 | tail -n 1)"

# 2. Pull live account configurations and secrets from Cloudflare Worker
echo "[Cloud Harness] Pulling account profiles and remote configuration from Worker..."
CONTROL_WORKER_URL="${CONTROL_WORKER_URL:-https://mt5-control-studio.zapstream.workers.dev}"

python3 scripts/sync_accounts.py

# 2b. Optional dual-pair rollout override (additive; controlled by file presence).
#     Lists account IDs whose ACTIVE_STRATEGY is switched to DUAL_PLETHORA for this
#     session (Gold + GBPJPY under the Sweet Spot 1 governor). Delete the file (or
#     empty the list) to revert every account to the Worker's gold-only setting.
if [ -f config/dual_pair_accounts.json ]; then
    echo "[Cloud Harness] Applying dual-pair override from config/dual_pair_accounts.json"
    while IFS= read -r aid; do
        [ -z "$aid" ] && continue
        env_file=".env.$aid"
        if [ -f "$env_file" ]; then
            sed -i 's/^ACTIVE_STRATEGY=.*/ACTIVE_STRATEGY=DUAL_PLETHORA/' "$env_file"
            echo "[Cloud Harness] Dual-pair override applied to $aid"
        else
            echo "[Cloud Harness] WARNING: $env_file not found; dual-pair override skipped for $aid"
        fi
    done < <(python3 -c "import json; [print(a) for a in json.load(open('config/dual_pair_accounts.json'))]" 2>/dev/null || true)
fi

# 2b. Prepare lprett/mt5linux:mt5-installed with Wine 11.0 + MT5 build 6328 + MetaTrader5 5.0.6231
# Evidence (2026-12-07):
# - Base image build 5616 fails Themida on Wine >=10 and fails Exness broker check ("Old version").
# - Build 6328 (from mt5_modern_build.tar.gz) boots cleanly on Wine 11.0 without Themida or
#   Wine-version warnings, and pairs with MetaTrader5 >= 5.0.6231.
# - LiveUpdate must be neutered so 6328 does not auto-upgrade to 6380 across container restarts.
# - wineboot -u and pip install must run under --security-opt seccomp=unconfined (Docker build lacks it).
if [ "${SKIP_WINE_UPGRADE:-false}" != "true" ]; then
    echo "[Cloud Harness] Ensuring container image has Wine 11.0 + MT5 6328 + MetaTrader5 5.0.6231..."
    docker pull lprett/mt5linux:mt5-installed
    CURRENT_WINE=$(docker run --rm --entrypoint wine lprett/mt5linux:mt5-installed --version 2>/dev/null || echo "unknown")
    echo "[Cloud Harness] Base image Wine version: ${CURRENT_WINE}"
    if echo "$CURRENT_WINE" | grep -qE '^wine-11\.'; then
        echo "[Cloud Harness] Image already runs ${CURRENT_WINE}; skipping Wine upgrade."
    else
        if [ ! -f "data/mt5_modern_build.tar.gz" ]; then
            echo "[Cloud Harness] Downloading mt5_modern_build.tar.gz (build 6328) on cloud runner..."
            gh release download latest-engine \
                --repo stayzappy/mt5-forex-bot \
                --pattern "mt5_modern_build.tar.gz" \
                --dir data \
                --clobber
        fi
        WINE_BUILD_DIR=$(mktemp -d)
        tar -xzf data/mt5_modern_build.tar.gz -C "${WINE_BUILD_DIR}"
        cat << 'DOCKERFILE_EOF' > "${WINE_BUILD_DIR}/Dockerfile"
FROM lprett/mt5linux:mt5-installed
ENV WINEDLLOVERRIDES="mscoree,mshtml="
COPY terminal64.exe MetaEditor64.exe metatester64.exe /tmp/mt5_6328/
RUN set -eu; \
    cp -f /tmp/mt5_6328/* "/opt/wineprefix/drive_c/Program Files/MetaTrader 5/"; \
    rm -rf /tmp/mt5_6328; \
    apt-get update; \
    apt-get install -y --no-install-recommends curl ca-certificates gnupg; \
    mkdir -p /etc/apt/keyrings; \
    curl -fsSL https://dl.winehq.org/wine-builds/winehq.key | gpg --dearmor --yes -o /etc/apt/keyrings/winehq-archive.key; \
    rm -f /etc/apt/sources.list.d/winehq*.sources /etc/apt/sources.list.d/winehq*.list; \
    curl -fsSL https://dl.winehq.org/wine-builds/debian/dists/bookworm/winehq-bookworm.sources -o /etc/apt/sources.list.d/winehq-bookworm.sources; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get remove -y winehq-devel wine-devel wine-devel-amd64 wine-devel-i386:i386 || true; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --install-recommends \
        winehq-stable wine-stable wine-stable-amd64 wine-stable-i386:i386; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*; \
    WVER=$(wine --version); \
    echo "[Wine Upgrade] Installed ${WVER}"; \
    echo "$WVER" | grep -qE '^wine-11\.'
DOCKERFILE_EOF
        docker build -t mt5_wine11_base "${WINE_BUILD_DIR}"
        rm -rf "${WINE_BUILD_DIR}"

        echo "[Cloud Harness] Migrating Wine 11 prefix, upgrading MetaTrader5 package, and pinning build 6328..."
        docker rm -f mt5_prep_ctr 2>/dev/null || true
        docker run -d --name mt5_prep_ctr --security-opt seccomp=unconfined --entrypoint sh mt5_wine11_base -c "sleep 300"
        docker exec mt5_prep_ctr sh -c '
            set -eu
            WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" wineboot -u
            WINEDEBUG=-all wine python -m pip install -q -U MetaTrader5
            WINEDEBUG=-all wine python -m pip show MetaTrader5 | grep Version
            for d in /opt/wineprefix/drive_c/users/root/AppData/Roaming/MetaQuotes/Terminal/*/ "/opt/wineprefix/drive_c/Program Files/MetaTrader 5/"; do
                rm -rf "${d}liveupdate" && touch "${d}liveupdate" && chmod 444 "${d}liveupdate"
            done
            (WINEDEBUG=-all wineserver -k || true)
            (WINEDEBUG=-all wineserver -w || true)
        '
        docker commit --change 'ENTRYPOINT ["./start.sh"]' --change 'CMD []' mt5_prep_ctr lprett/mt5linux:mt5-installed
        docker rm -f mt5_prep_ctr
    fi
fi

# 3. Start Docker containers (Hot Boot model: Wine prefix boots with existing Named Pipes)
ACTIVE_SERVICES=""
if [ -f "data/active_services.txt" ] && [ -s "data/active_services.txt" ]; then
    ACTIVE_SERVICES=$(tr '\n' ' ' < data/active_services.txt)
    echo "[Cloud Harness] Starting active Docker MT5 headless container(s): $ACTIVE_SERVICES..."
    docker compose up -d $ACTIVE_SERVICES
else
    echo "[Cloud Harness] Starting Docker MT5 headless containers..."
    docker compose up -d
fi

echo "[Cloud Harness] Waiting 10s for container initialization..."
sleep 10

# 3b. Pin the terminal build: MT5 build 6380 (auto-updated 2026-12-07) hangs on the
# available Wine builds (9.17 refuses it, 10.14/11.0 hang). Neutering the liveupdate
# binary keeps the proven 6230 terminal from the cached package; the compose
# extra_hosts block is the network-level backstop.
for cname in $ACTIVE_SERVICES mt5 mt5_b mt5_c mt5_d; do
    [ -n "$cname" ] || continue
    docker exec "$cname" sh -c '
        LU=$(ls -d /opt/wineprefix/drive_c/users/root/AppData/Roaming/MetaQuotes/Terminal/*/liveupdate 2>/dev/null | head -1)
        [ -n "$LU" ] && chmod -x "$LU/terminal64.exe" 2>/dev/null && echo "[Cloud Harness] liveupdate binary disabled in '"$cname"'"
    ' 2>/dev/null || true
done

# 4. Bring every container to a verified MT5-ready state before launching the fleet.
#
#    Background: the lprett/mt5linux image now ships an old MT5 terminal build
#    (5616, while brokers require >= ~6230). On first boot the terminal runs its
#    LiveUpdate, which relaunches it at the current build after several minutes.
#    Account profiles injected BEFORE that completes are deleted by the running
#    old terminal ("Accounts deleted due old version") and the account can never
#    authorize afterwards -> initialize() fails with -6 Terminal: Authorization
#    failed. Each cycle therefore: waits for the post-update state, injects the
#    profiles + credentials, restarts, and verifies with a real MT5-level gate.
#    A failed cycle re-waits and re-injects, so a slow runner LiveUpdate
#    self-heals instead of failing permanently.
READY_MARKER="ALL_CONTAINERS_READY"
rm -f logs/deep_gate_*.log
for CYCLE in 1 2 3; do
    echo "[Cloud Harness] === Readiness cycle ${CYCLE}/3 ==="

    # 4a. Wait for the terminal cold first-boot + LiveUpdate to complete
    echo "[Cloud Harness] Waiting for MT5 terminal cold first-boot (LiveUpdate) to complete..."
    python3 << 'EOF'
import json, os, re, subprocess, time

if not os.path.exists('data/active_accounts.json'):
    raise SystemExit(0)

with open('data/active_accounts.json') as f:
    active = json.load(f)

MT5_DIR = "/opt/wineprefix/drive_c/Program Files/MetaTrader 5"

def today_logs(cname):
    # Only consider the CURRENT day's log: the image ships a stale log from its
    # build day which would otherwise produce false "ready" signals. Some builds
    # log under the install dir, others under the AppData terminal hash dir.
    r = subprocess.run(['docker', 'exec', cname, 'sh', '-c', 'date +%Y%m%d'],
                       capture_output=True, text=True)
    today = (r.stdout or '').strip()
    if not today:
        return []
    r = subprocess.run(['docker', 'exec', cname, 'sh', '-c',
                        f'ls "{MT5_DIR}/logs/{today}.log" '
                        f'/opt/wineprefix/drive_c/users/root/AppData/Roaming/MetaQuotes/Terminal/*/logs/{today}.log 2>/dev/null'],
                       capture_output=True, text=True)
    return [l for l in (r.stdout or '').strip().splitlines() if l]

def boot_count(cname, logpath):
    # strip NUL bytes so UTF-16LE log lines decode as plain ASCII
    r = subprocess.run(['docker', 'exec', cname, 'sh', '-c',
                        f'cat "{logpath}" 2>/dev/null | tr -d "\\000"'],
                       capture_output=True)
    txt = (r.stdout or b'').decode('utf-8', errors='ignore')
    boots = txt.lower().count('successfully initialized')
    # A terminal start line with MT5 build >= 6000 proves the LiveUpdate relaunch
    # happened (the image ships build 5616, which brokers reject as "Old version").
    mt5_builds = [int(m) for m in re.findall(r'MetaTrader 5[^\n]*?build\s+(\d{3,5})', txt, re.IGNORECASE)]
    updated = any(b >= 6000 for b in mt5_builds)
    return max(boots, 2 if updated else 0)

BUILD_PROBE = r'''
import rpyc
try:
    c = rpyc.classic.connect("127.0.0.1", 18812)
    m = c.modules["MetaTrader5"]
    ti = m.terminal_info()
    build = int(getattr(ti, "build", 0) or 0)
    connected = bool(getattr(ti, "connected", False))
    print("BUILD_PROBE", build, connected, flush=True)
    c.close()
except Exception as e:
    print("BUILD_PROBE_ERROR", e, flush=True)
'''

def terminal_build(cname):
    """Fast deterministic readiness: ask the in-container MT5 bridge for the
    terminal build directly (Exness logs 'authorized on ... build 6230' in
    UTF-16, which the log regex above cannot match -> the old 600s stall)."""
    p = subprocess.Popen(['docker', 'exec', '-i', cname, 'sh', '-c',
                          'cat > /tmp/mt5_build_probe.py && cd /mt5linux && wine python /tmp/mt5_build_probe.py'],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        out, _ = p.communicate(input=BUILD_PROBE.encode(), timeout=90)
    except subprocess.TimeoutExpired:
        p.kill()
        return 0
    txt = (out or b'').decode('utf-8', errors='ignore')
    for line in txt.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[0] == 'BUILD_PROBE':
            try:
                return int(parts[1])
            except ValueError:
                return 0
    return 0

from concurrent.futures import ThreadPoolExecutor

# Poll ALL containers in parallel (containers boot concurrently; a sequential
# per-container deadline would multiply the total wait by the account count).
# Primary signal: in-container RPyC terminal build >= 6000 (LiveUpdate relaunch
# done). Fallback: the UTF-16 terminal log boot counter.
deadline = time.time() + 120
pending = {a['container'] for a in active}
last_counts = {}
diagnosed = set()
build_confirmed = set()
while pending and time.time() < deadline:
    for cname in list(pending):
        logs = today_logs(cname)
        if logs and cname not in diagnosed:
            print(f'[Cloud Harness] {cname} terminal log(s): {logs}', flush=True)
            diagnosed.add(cname)
        count = max((boot_count(cname, l) for l in logs), default=0)
        last_counts[cname] = count
        if count >= 2:
            pending.discard(cname)
    if pending:
        with ThreadPoolExecutor(max_workers=min(4, len(pending))) as pool:
            probe_results = dict(zip(pending, pool.map(terminal_build, list(pending))))
        for cname in list(pending):
            if probe_results.get(cname, 0) >= 6000:
                build_confirmed.add(cname)
                pending.discard(cname)
    if pending:
        time.sleep(5)

for cname in sorted(build_confirmed | set(last_counts)):
    if cname in build_confirmed:
        print(f'[Cloud Harness] Container {cname}: terminal cold first-boot complete (RPyC build probe confirmed LiveUpdate relaunch).', flush=True)
    elif last_counts.get(cname, 0) >= 2:
        print(f'[Cloud Harness] Container {cname}: terminal cold first-boot complete ({last_counts[cname]} boot(s) logged).', flush=True)
    else:
        print(f'[Cloud Harness] WARNING: container {cname} first-boot not confirmed within 420s; proceeding anyway (deep gate may retry).', flush=True)
EOF

    # 4b. Inject auto-login mt5cfg.ini, profiles, bases, registry into running containers
    echo "[Cloud Harness] Configuring auto-login mt5cfg.ini and Exness servers for active accounts..."
    python3 << 'EOF'
import json, subprocess, os, sys

if not os.path.exists('data/active_accounts.json'):
    print('[Cloud Harness] No active accounts found. Exiting cleanly.')
    sys.exit(0)

with open('data/active_accounts.json') as f:
    active = json.load(f)

for a in active:
    cname = a['container']
    env_file = a['env_file']
    print(f'[Cloud Harness] Injecting config for {a["id"]} into container {cname}...')
    with open(env_file) as ef:
        lines = dict(line.strip().split('=', 1) for line in ef if '=' in line and not line.startswith('#'))
    login = lines.get('MT5_LOGIN', '')
    pwd = lines.get('MT5_PASSWORD', '')
    srv = lines.get('MT5_SERVER', 'Exness-MT5Trial9')

    target_dir = "/opt/wineprefix/drive_c/Program Files/MetaTrader 5"
    subprocess.run(['docker', 'exec', cname, 'mkdir', '-p', f'{target_dir}/Config', f'{target_dir}/Bases'], stderr=subprocess.DEVNULL)

    # 0. Inject verified Config/ from pre-authenticated profiles (accounts.dat, servers.dat, terminal.ini)
    profile_cfg = os.path.join('config', 'profiles', cname, 'Config')
    if os.path.isdir(profile_cfg):
        subprocess.run(['docker', 'cp', f'{profile_cfg}/.', f'{cname}:{target_dir}/Config/'], stderr=subprocess.DEVNULL)
    elif os.path.exists('config/servers.dat'):
        subprocess.run(['docker', 'cp', 'config/servers.dat', f'{cname}:{target_dir}/Config/servers.dat'], stderr=subprocess.DEVNULL)

    # 1. Inject all broker Bases (Exness-MT5Real21, Exness-MT5Trial9, AiwaCapital-Server)
    if os.path.isdir('config/bases'):
        for b_name in os.listdir('config/bases'):
            b_src = os.path.join('config/bases', b_name)
            if os.path.isdir(b_src):
                subprocess.run(['docker', 'cp', b_src, f'{cname}:{target_dir}/Bases/'], stderr=subprocess.DEVNULL)

    # 2. Inject AppData Roaming terminal preferences
    profile_appdata = os.path.join('config', 'profiles', cname, 'AppData')
    if os.path.isdir(profile_appdata):
        roaming_target = "/opt/wineprefix/drive_c/users/root/AppData"
        subprocess.run(['docker', 'cp', f'{profile_appdata}/.', f'{cname}:{roaming_target}/'], stderr=subprocess.DEVNULL)

    # 3. Inject Wine registry state (user.reg / system.reg) for IPC parity
    for reg in ('user.reg', 'system.reg'):
        reg_src = os.path.join('config', 'profiles', cname, reg)
        if os.path.exists(reg_src):
            subprocess.run(['docker', 'cp', reg_src, f'{cname}:/opt/wineprefix/{reg}'], stderr=subprocess.DEVNULL)

    cfg_content = f'''[Common]
Login={login}
Password={pwd}
Server={srv}
NewsEnable=0
Profile=Blank
ProxyEnable=0
[Charts]
MaxBars=1000000
SelectOneClick=1
[Experts]
Enabled=1
Account=0
Profile=0
Chart=0
Api=0
[Events]
Enable=0
NewsEnable=0
'''
    p = subprocess.Popen(['docker', 'exec', '-i', cname, 'sh', '-c', f'cat > "{target_dir}/mt5cfg.ini" && cp "{target_dir}/mt5cfg.ini" /mt5linux/mt5cfg.ini'], stdin=subprocess.PIPE)
    p.communicate(input=cfg_content.encode())

    # Ensure AppData/profile copy never restored a liveupdate binary or folder
    subprocess.run(['docker', 'exec', cname, 'sh', '-c',
                    'for d in /opt/wineprefix/drive_c/users/root/AppData/Roaming/MetaQuotes/Terminal/*/ "/opt/wineprefix/drive_c/Program Files/MetaTrader 5/"; do rm -rf "${d}liveupdate" && touch "${d}liveupdate" && chmod 444 "${d}liveupdate"; done'],
                   stderr=subprocess.DEVNULL)

    print(f'[Cloud Harness] Restarting container {cname} to load MT5 configuration...')
    subprocess.run(['docker', 'restart', cname], check=True)
    subprocess.run(['docker', 'exec', '-d', '-e', 'DISPLAY=:100', cname, 'python3', '/mt5linux/modal_suppressor.py'], stderr=subprocess.DEVNULL)
EOF

    echo "[Cloud Harness] Waiting 20s for restarted MT5 + RPyC bridge initialization..."
    sleep 20

    # 4c. Deep MT5-level readiness gate through each container's RPyC bridge
    echo "[Cloud Harness] Validating active MT5 bridges (MT5-level deep gate, cycle ${CYCLE})..."
    set +e
    python3 << 'EOF' 2>&1 | tee "logs/deep_gate_${CYCLE}.log"
import json, os, subprocess, sys, time

if not os.path.exists('data/active_accounts.json'):
    raise SystemExit(0)

with open('data/active_accounts.json') as f:
    active = json.load(f)

PROBE = r'''
import rpyc
try:
    c = rpyc.classic.connect("127.0.0.1", 18812)
    c._config["sync_request_timeout"] = 20
    m = c.modules["MetaTrader5"]
    ok = m.initialize()
    acc = m.account_info()
    print("GATE_RESULT", ok, m.last_error(), (acc.login, acc.server, round(acc.balance, 2)) if acc else None, flush=True)
    c.close()
except Exception as e:
    print("GATE_ERROR", e, flush=True)
'''

def run_gate(cname):
    # stage the probe into the container via stdin (avoids sh -c quoting issues)
    p = subprocess.Popen(['docker', 'exec', '-i', cname, 'sh', '-c',
                          'cat > /tmp/mt5_gate.py && cd /mt5linux && wine python /tmp/mt5_gate.py'],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        out, _ = p.communicate(input=PROBE.encode(), timeout=35)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
        return 'GATE_ERROR subprocess timeout (35s)'
    return (out or b'').decode('utf-8', errors='ignore')

def dump_diag(cname, aid):
    print(f'=== DIAGNOSTICS for {cname} ({aid}) ===', file=sys.stderr)
    subprocess.run(['docker', 'exec', cname, 'sh', '-c', 'ps aux | grep -E "terminal64|mt5linux" | grep -v grep'])
    subprocess.run(['docker', 'exec', cname, 'sh', '-c',
                    'cat "/opt/wineprefix/drive_c/Program Files/MetaTrader 5/mt5cfg.ini" 2>/dev/null | tr -d "\\000" | head -8'])
    subprocess.run(['docker', 'exec', cname, 'sh', '-c',
                    'LOG=$(ls -t "/opt/wineprefix/drive_c/Program Files/MetaTrader 5/logs/"*.log /opt/wineprefix/drive_c/users/root/AppData/Roaming/MetaQuotes/Terminal/*/logs/*.log 2>/dev/null | head -1); [ -n "$LOG" ] && echo "LOG:$LOG" && tail -30 "$LOG" | tr -d "\\000" | tail -25'])
    subprocess.run(['docker', 'logs', '--tail', '30', cname])

failed = []
for a in active:
    cname = a['container']
    port = int(a['rpyc_port'])
    aid = a['id']
    expected_login = None
    env_file = a.get('env_file')
    if env_file and os.path.exists(env_file):
        for line in open(env_file):
            if line.startswith('MT5_LOGIN='):
                try:
                    expected_login = int(line.split('=', 1)[1].strip())
                except ValueError:
                    expected_login = None
    print(f'[Cloud Harness] Deep-gating MT5 bridge in container {cname} (port 18812 / host {port} for {aid})...', flush=True)
    ok = False
    for attempt in range(1, 9):
        try:
            out = run_gate(cname)
            if 'GATE_RESULT True' in out:
                if expected_login is None or f'({expected_login},' in out.replace('GATE_RESULT True ', '('):
                    print(f'[Cloud Harness] Container {cname}: MT5 READY (attempt {attempt}). {out.strip().splitlines()[-1]}', flush=True)
                    ok = True
                    break
            elif attempt % 3 == 0:
                print(f'[Cloud Harness] Container {cname} not ready yet (attempt {attempt}): {out.strip().splitlines()[-1] if out.strip() else "no output"}', flush=True)
        except Exception as e:
            pass
        time.sleep(10)
    if not ok:
        print(f'[Cloud Harness] ERROR: Container {cname} failed MT5 readiness gate within 300s.', file=sys.stderr)
        dump_diag(cname, aid)
        failed.append(cname)

if failed:
    print(f'GATE_FAILED_CONTAINERS: {failed}')
else:
    print('ALL_CONTAINERS_READY')
EOF
    GATE_RC=${PIPESTATUS[0]}
    set -e

    if [ "${GATE_RC}" -eq 0 ] && grep -q "ALL_CONTAINERS_READY" "logs/deep_gate_${CYCLE}.log"; then
        echo "[Cloud Harness] All containers passed the deep MT5 gate on cycle ${CYCLE}."
        break
    fi
    echo "[Cloud Harness] Cycle ${CYCLE} exited (${GATE_RC}) without all containers ready; retrying after 30s."
    tail -30 "logs/deep_gate_${CYCLE}.log" || true
    sleep 30
done

# 5. Fail loudly if no cycle reached a verified ready state
if ! grep -qh "ALL_CONTAINERS_READY" logs/deep_gate_*.log 2>/dev/null; then
    echo "[Cloud Harness] FATAL: no container reached a verified MT5-ready state after 3 cycles." >&2
    exit 1
fi

# 6. Launch bots dynamically for active accounts
RUN_FLAGS=""
if [ "${DRY_RUN:-false}" = "true" ]; then
    echo "[Cloud Harness] DRY RUN MODE ENABLED: Bot will simulate operations without live order execution."
    RUN_FLAGS="$RUN_FLAGS --dry-run"
fi

if [ "${WINDOW_MODE:-false}" = "true" ] || [ "${EVENT_NAME:-}" = "schedule" ] || [ "${EVENT_NAME:-}" = "repository_dispatch" ]; then
    echo "[Cloud Harness] Running with auto-exit --window-mode..."
    RUN_FLAGS="$RUN_FLAGS --window-mode"
else
    echo "[Cloud Harness] Discretionary / Manual session triggered (Event: ${EVENT_NAME:-manual}). Running in CONTINUOUS mode..."
fi

NUM_ACCOUNTS=0
if [ -f "data/active_accounts.txt" ]; then
    NUM_ACCOUNTS=$(grep -c '[^[:space:]]' data/active_accounts.txt || echo 0)
fi

if [ "$NUM_ACCOUNTS" -eq 0 ]; then
    echo "[Cloud Harness] No active accounts to run. Clean exit."
    exit 0
fi

if [ "$NUM_ACCOUNTS" -gt 1 ]; then
    echo "[Cloud Harness] Launching Unified Master-Slave Fleet Runner ($NUM_ACCOUNTS accounts, Flags: '$RUN_FLAGS')..."
    ./mt5_trader_engine --fleet $RUN_FLAGS
else
    PIDS=()
    while IFS= read -r aid; do
        [ -z "$aid" ] && continue
        env_file=".env.$aid"
        if [ -f "$env_file" ]; then
            echo "[Cloud Harness] Launching bot for $aid via native binary (Flags: '$RUN_FLAGS')..."
            ./mt5_trader_engine --env "$env_file" $RUN_FLAGS &
            PIDS+=($!)
        fi
    done < data/active_accounts.txt
    echo "[Cloud Harness] ${#PIDS[@]} bot(s) executing in background (PIDs: ${PIDS[*]})."
    wait "${PIDS[@]}"
fi
echo "[Cloud Harness] Session complete. Clean exit."