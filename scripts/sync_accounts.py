#!/usr/bin/env python3
import urllib.request
import json
import os
import glob

worker_url = os.getenv('CONTROL_WORKER_URL', 'https://mt5-control-studio.zapstream.workers.dev').rstrip('/')
req = urllib.request.Request(f'{worker_url}/api/dashboard?secrets=true', headers={'User-Agent': 'Mozilla/5.0'})

PORT_TO_CONTAINER = {
    18812: 'mt5_headless',
    18813: 'mt5_headless_b',
    18814: 'mt5_headless_c',
    18815: 'mt5_headless_d',
}

PORT_TO_SERVICE = {
    18812: 'mt5',
    18813: 'mt5_b',
    18814: 'mt5_c',
    18815: 'mt5_d',
}

try:
    raw = urllib.request.urlopen(req, timeout=12).read().decode('utf-8')
    data = json.loads(raw)
    accounts = data.get('accounts', [])
    tg_token = data.get('telegram_bot_token') or os.getenv('TELEGRAM_BOT_TOKEN', '')
    tg_chat = data.get('telegram_chat_id') or os.getenv('TELEGRAM_CHAT_ID', '')

    os.makedirs('data', exist_ok=True)
    os.makedirs('logs', exist_ok=True)

    # Clean up stale .env files
    for old_env in glob.glob('.env.*'):
        try:
            os.remove(old_env)
        except OSError:
            pass

    target_filter = os.getenv('TARGET_ACCOUNT', '').strip()
    active_accounts = []

    for acc in accounts:
        aid = acc.get('id')
        if not aid:
            continue
        if target_filter and aid != target_filter:
            continue
        # Skip explicitly disabled accounts or accounts without a login
        if acc.get('enabled') is False:
            continue
        login = acc.get('mt5_login')
        if not login or str(login).strip().lower() in ('none', '0', ''):
            continue

        rpyc_port = int(acc.get('rpyc_port', 18812))
        container_name = PORT_TO_CONTAINER.get(rpyc_port, 'mt5_headless')

        env_file = f'.env.{aid}'
        is_w80 = aid == 'weekly80' or acc.get('weekly80_mode') is True
        strat_name = str(acc.get('name', aid)).replace(' ', '_')
        with open(env_file, 'w') as f:
            f.write(f'ACCOUNT_ID={aid}\n')
            f.write(f'MT5_LOGIN={login}\n')
            f.write(f'MT5_PASSWORD={acc.get("mt5_password", "")}\n')
            srv = acc.get("mt5_server", "Exness-MT5Trial9")
            if srv.startswith("Exness-MT5") or srv == "AiwaCapital-Server":
                pass
            elif "aiwa" in srv.lower() or "aiwa" in aid.lower():
                srv = "AiwaCapital-Server"
            elif "real21" in srv.lower() or "cent" in aid.lower():
                srv = "Exness-MT5Real21"
            elif "trial9" in srv.lower() or "trial" in srv.lower() or "funded" in aid.lower():
                srv = "Exness-MT5Trial9"
            f.write(f'MT5_SERVER={srv}\n')
            f.write(f'RPYC_HOST=localhost\n')
            f.write(f'RPYC_PORT={rpyc_port}\n')
            f.write(f'MAGIC_NUMBER={acc.get("magic_number", 1001)}\n')
            f.write(f'SYMBOL={acc.get("symbol", "EURUSDm")}\n')
            f.write(f'CURRENCY={acc.get("currency", "USC" if "cent" in aid else "NGN")}\n')
            f.write(f'STRATEGY_MODE={acc.get("strategy_mode", "STANDARD")}\n')
            f.write(f'STRATEGY_NAME={strat_name}\n')
            f.write(f'RISK_MODE={acc.get("risk_mode", "FLUID_6_BULLET")}\n')
            f.write(f'TOP_ANCHOR={acc.get("top_anchor", 200000.0)}\n')
            f.write(f'MAX_DRAWDOWN={acc.get("max_drawdown", 200000.0)}\n')
            f.write(f'EQUITY_HARD_FLOOR={acc.get("equity_hard_floor", acc.get("hard_floor", 400000.0 if aid == "funded_500k" else 0.0))}\n')
            f.write(f'GOAL_TARGET_PCT={acc.get("goal_target_pct", 15.0)}\n')
            f.write(f'GOAL_EQUITY_CEILING={acc.get("goal_equity_ceiling", float(acc.get("top_anchor", 200000.0)) * (1.0 + float(acc.get("goal_target_pct", 15.0)) / 100.0))}\n')
            f.write(f'ACTIVE_STRATEGY={acc.get("active_strategy", "FINAL_18" if is_w80 else "7_VARIATIONS")}\n')
            f.write(f'ACCOUNT_TYPE={acc.get("account_type", "ACE_PROP_FUNDED" if aid == "funded_500k" else "LEGACY")}\n')
            f.write(f'HARD_FLOOR={acc.get("hard_floor", 400000.0 if aid == "funded_500k" else 0.0)}\n')
            f.write(f'PROTECTED_ACCOUNT={acc.get("protected_account", True if aid == "funded_500k" else False)}\n')
            f.write(f'MAX_WEEKLY_TRADES={acc.get("max_weekly_trades", 3)}\n')
            f.write(f'MAX_WEEKLY_WINS={acc.get("max_weekly_wins", 2)}\n')
            f.write(f'MAX_WEEKLY_LOSSES={acc.get("max_weekly_losses", 2)}\n')
            f.write(f'MAX_DAILY_TRADES={acc.get("max_daily_trades", 1)}\n')
            f.write(f'WEEKLY80_MODE={is_w80}\n')
            f.write(f'LOCK_GREEN_WEEK={is_w80}\n')
            f.write(f'ENFORCE_CASHOUT_FLOOR={not is_w80}\n')
            f.write(f'ENVELOPE_GATE_ENABLED={"disabled" if is_w80 else "enforce"}\n')
            f.write(f'SL_PIPS={acc.get("sl_pips", 6.3)}\n')
            f.write(f'TP_PIPS={acc.get("tp_pips", 9.5)}\n')
            f.write(f'BE_TRIGGER_PIPS={acc.get("be_trigger_pips", 999.0 if is_w80 else 999.0)}\n')
            f.write(f'BE_LOCK_PIPS={acc.get("be_lock_pips", 0.0 if is_w80 else 0.2)}\n')
            f.write(f'PROFIT_LOCK_TRIGGER_PIPS={acc.get("profit_lock_trigger_pips", 99.0)}\n')
            f.write(f'PROFIT_LOCK_SL_PIPS={acc.get("profit_lock_sl_pips", 99.0)}\n')
            f.write(f'HOR_BARS={acc.get("hor_bars", 48 if "XAU" in str(acc.get("symbol", "")).upper() else 32)}\n')
            f.write(f'SPREAD_PIPS={acc.get("spread_pips", 2.4 if "XAU" in str(acc.get("symbol", "")).upper() else 0.8)}\n')
            f.write(f'MAX_SPREAD_PIPS={acc.get("max_spread_pips", 5.0 if "XAU" in str(acc.get("symbol", "")).upper() else 1.0)}\n')
            if acc.get("target_trade_payout"):
                f.write(f'TARGET_TRADE_PAYOUT={acc.get("target_trade_payout")}\n')
            if acc.get("max_single_trade_payout"):
                f.write(f'MAX_SINGLE_TRADE_PAYOUT={acc.get("max_single_trade_payout")}\n')
            if acc.get("max_daily_wins"):
                f.write(f'MAX_DAILY_WINS={acc.get("max_daily_wins")}\n')
            if acc.get("reward_ratio"):
                f.write(f'REWARD_RATIO={acc.get("reward_ratio", 3.0)}\n')
            if acc.get("kinetic_fraction"):
                f.write(f'KINETIC_FRACTION={acc.get("kinetic_fraction", 0.12)}\n')
            f.write(f'SESSION_START_TIME={acc.get("session_start_time", "07:00")}\n')
            f.write(f'ENTRY_CUTOFF_TIME={acc.get("entry_cutoff_time", "17:30")}\n')
            f.write(f'EOD_CLOSE_TIME={acc.get("eod_close_time", "21:15")}\n')
            f.write(f'TELEGRAM_BOT_TOKEN={tg_token}\n')
            f.write(f'TELEGRAM_CHAT_ID={tg_chat}\n')
            f.write(f'STATE_FILE=data/state_{aid}.json\n')
            f.write(f'LOG_FILE=logs/{aid}.log\n')
            f.write(f'CONTROL_WORKER_URL={worker_url}\n')

        service_name = PORT_TO_SERVICE.get(rpyc_port, 'mt5')

        active_accounts.append({
            'id': aid,
            'rpyc_port': rpyc_port,
            'container': container_name,
            'service': service_name,
            'env_file': env_file,
        })

    with open('data/active_accounts.json', 'w') as f:
        json.dump(active_accounts, f, indent=2)

    with open('data/active_accounts.txt', 'w') as f:
        for a in active_accounts:
            f.write(f"{a['id']}\n")

    with open('data/active_services.txt', 'w') as f:
        services = sorted(set(a['service'] for a in active_accounts))
        for s in services:
            f.write(f"{s}\n")

    print(f'Successfully loaded {len(active_accounts)} active dynamic account profiles with live Telegram credentials.')
except Exception as e:
    print(f'Warning: Could not fetch accounts from Worker: {e}')

