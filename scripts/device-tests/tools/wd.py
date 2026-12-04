#!/usr/bin/env python3
"""Int backend, test accounts and device helpers for the WireDog device tests.

Standard library only. Reads ../config.local.env and keeps accounts in ../accounts.local.json
(both gitignored). Refuses to talk to any backend but int.

    wd.py config-check          validate config, refuse anything but int
    wd.py health                int backend health (wakes a sleeping service)
    wd.py admin-verify          the admin key works
    wd.py home-ip               this Mac's public IP, as int sees it
    wd.py allow-ips             addresses the leak checker allows (VPN nodes, relays, int API)
    wd.py servers-healthy       number of int VPN servers reported healthy
    wd.py accounts-setup        create the missing test accounts (sign-up allows 3 per hour)
    wd.py accounts-add ID EMAIL PASSWORD   use an account made by hand
    wd.py accounts-status       each account exists, has a plan if it should, is not revoked
    wd.py accounts-sheet        write accounts-sheet.local.md: sign-in details and purpose of each
    wd.py account-env ID [PREFIX]  shell exports for the UI test runner
    wd.py recovery-used ID      drop the recovery code a 2FA case just spent
    wd.py ext-pid FILE          tunnel extension PID from `devicectl device info processes`
    wd.py count-get ID | count-set ID N | revoke ID | restore ID
    wd.py device-pick FILE      pick the USB iPhone from `devicectl list devices --json-output`
    wd.py sim-pick              pick an available iPhone Simulator for the unit tests
    wd.py totp SECRET           current 2FA code
"""
import base64
import hashlib
import hmac
import json
import os
import secrets
import socket
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
CONFIG_FILE = os.path.join(ROOT, "config.local.env")
ACCOUNTS_FILE = os.path.join(ROOT, "accounts.local.json")

# The only backend these tests may touch (decision D6). Never production.
INT_HOST = "intapi.wiredogvpn.com"

# Accounts the cases use (doc: "Test accounts"). Made in this order, since sign-up allows 3 per hour.
ACCOUNTS = [
    {"id": "T1", "kind": "standard", "plan": True},
    {"id": "T2", "kind": "standard", "plan": True},
    {"id": "T7", "kind": "standard", "plan": True},
    {"id": "T6", "kind": "standard", "plan": False},
    {"id": "T3", "kind": "anonymous", "plan": True},
    {"id": "T4", "kind": "standard", "plan": True, "totp": True},
    {"id": "T5", "kind": "anonymous", "plan": True, "totp": True},
]


class Fail(Exception):
    pass


# ---------------------------------------------------------------- config

def load_config():
    cfg = {}
    if os.path.exists(CONFIG_FILE):
        with open(CONFIG_FILE) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                cfg[key.strip()] = value.split(" #")[0].strip().strip('"').strip("'")
    for key in list(cfg):
        cfg[key] = os.environ.get(key, cfg[key])
    return cfg


def api_base(cfg):
    base = cfg.get("INT_API_BASE", "").rstrip("/")
    host = urllib.parse.urlparse(base).hostname
    if host != INT_HOST:
        raise Fail(f"INT_API_BASE host is {host!r}; these tests only run against {INT_HOST}")
    return base


# ---------------------------------------------------------------- http

def call(cfg, method, path, body=None, admin=False, token=None, timeout=20):
    url = api_base(cfg) + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Accept", "application/json")
    req.add_header("User-Agent", "wiredog-device-tests")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if admin:
        key = cfg.get("INT_ADMIN_KEY", "")
        if not key:
            raise Fail("INT_ADMIN_KEY is empty in config.local.env")
        req.add_header("X-Admin-Key", key)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            payload = json.loads(raw) if raw else None
        except ValueError:
            payload = {"error": raw[:200].decode(errors="replace")}
        return e.code, payload


def ok(status, payload, what):
    if status >= 300:
        msg = payload.get("error") if isinstance(payload, dict) else payload
        raise Fail(f"{what}: HTTP {status} {msg}")
    return payload


# ---------------------------------------------------------------- accounts

def load_accounts():
    if not os.path.exists(ACCOUNTS_FILE):
        return {}
    with open(ACCOUNTS_FILE) as f:
        return json.load(f)


def save_accounts(accounts):
    tmp = ACCOUNTS_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(accounts, f, indent=2)
    os.replace(tmp, ACCOUNTS_FILE)
    os.chmod(ACCOUNTS_FILE, 0o600)


def account(accounts, account_id):
    if account_id not in accounts:
        raise Fail(f"Account {account_id} not set up. Run: wd.py accounts-setup")
    return accounts[account_id]


def digits(value):
    return "".join(ch for ch in str(value or "") if ch.isdigit())


def find_admin_record(cfg, acct):
    # Int formats account numbers differently in different replies; compare digits only.
    number = digits(acct.get("accountNumber"))
    search = acct.get("email") or number
    q = urllib.parse.urlencode({"search": search, "pageSize": 5})
    payload = ok(*call(cfg, "GET", f"/admin/accounts?{q}", admin=True), f"find {search}")
    for row in payload.get("data", []):
        if acct.get("id") and row["id"] == acct["id"]:
            return row
        if digits(row["accountNumber"]) == number:
            return row
        if acct.get("email") and (row.get("email") or "").lower() == acct["email"].lower():
            return row
    raise Fail(f"Account {search} not found on int")


def login(cfg, acct):
    identifier = acct.get("email") or acct["accountNumber"]
    body = {"identifier": identifier}
    if acct.get("password"):
        body["password"] = acct["password"]
    payload = ok(*call(cfg, "POST", "/auth/login", body), f"login {identifier}")
    if payload.get("requiresTwoFactor"):
        raise Fail(f"{identifier} needs a 2FA step; the setup script signs in before enabling 2FA")
    return payload["token"]


def register_account(cfg, spec):
    """Signs up a new account. Returns the record to save at once, before anything else can fail."""
    domain = cfg.get("TEST_EMAIL_DOMAIN", "example.com")
    acct = {"kind": spec["kind"], "plan": spec["plan"]}
    if spec["kind"] == "standard":
        acct["email"] = f"wd-devtest-{spec['id'].lower()}-{secrets.token_hex(3)}@{domain}"
        acct["password"] = "Wd-" + secrets.token_urlsafe(18)
        status, payload = call(cfg, "POST", "/auth/register/standard",
                               {"email": acct["email"], "password": acct["password"]})
    else:
        status, payload = call(cfg, "POST", "/auth/register/anonymous", {})
    if status == 429:
        raise Fail("Sign-up limit reached (3 per hour from one IP). Change IP or wait an hour, then run again.")
    payload = ok(status, payload, f"create {spec['id']}")
    acct["accountNumber"] = payload["accountNumber"]
    return acct


def finish_account(cfg, spec, acct, save):
    """The steps after sign-up, each saved as it completes, so a rerun picks up where one failed."""
    if not acct.get("id"):
        acct["id"] = find_admin_record(cfg, acct)["id"]
        save()
    if spec["plan"] and not acct.get("planGranted"):
        ok(*call(cfg, "POST", f"/admin/accounts/{acct['id']}/activate",
                 {"paymentMethod": "on_the_house", "billingPeriod": "12mo"}, admin=True),
           f"comp plan for {spec['id']}")
        acct["planGranted"] = True
        save()
    if spec.get("totp") and not acct.get("totpConfirmed"):
        # Setup restarts enrollment, so an unconfirmed earlier attempt is simply redone.
        token = login(cfg, acct)
        setup = ok(*call(cfg, "POST", "/2fa/setup", {}, token=token), "2FA setup")
        acct["totpSecret"] = setup["secret"]
        confirm = ok(*call(cfg, "POST", "/2fa/confirm", {"code": totp(setup["secret"])}, token=token),
                     "2FA confirm")
        acct["recoveryCodes"] = (confirm or {}).get("recoveryCodes")
        acct["totpConfirmed"] = True
        save()


# ---------------------------------------------------------------- totp

def totp(secret, step=30, digits=6, at=None):
    key = base64.b32decode(secret.upper() + "=" * (-len(secret) % 8))
    counter = int((at or time.time()) // step)
    digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = (struct.unpack(">I", digest[offset:offset + 4])[0] & 0x7FFFFFFF) % (10 ** digits)
    return str(code).zfill(digits)


# ---------------------------------------------------------------- commands

def cmd_config_check(cfg, args):
    if not os.path.exists(CONFIG_FILE):
        raise Fail(f"Missing {CONFIG_FILE}. Copy config.example.env to config.local.env and fill it in.")
    api_base(cfg)
    missing = [k for k in ("INT_ADMIN_KEY", "HOME_WIFI_SSID") if not cfg.get(k)]
    if missing:
        raise Fail("Empty in config.local.env: " + ", ".join(missing))
    print("ok")


def cmd_health(cfg, args):
    # A sleeping Render service can take a minute to answer the first call.
    for attempt in range(6):
        try:
            status, payload = call(cfg, "GET", "/health", timeout=30)
            if status == 200:
                print("ok", (payload or {}).get("version", ""))
                return
        except (urllib.error.URLError, socket.timeout):
            pass
        time.sleep(10)
    raise Fail("int backend did not answer /health after about 3 minutes")


def cmd_admin_verify(cfg, args):
    ok(*call(cfg, "GET", "/admin/verify", admin=True), "admin key")
    print("ok")


def cmd_home_ip(cfg, args):
    payload = ok(*call(cfg, "GET", "/app/whoami"), "whoami")
    if not payload or not payload.get("ip"):
        raise Fail("whoami returned no address")
    print(payload["ip"])


def admin_servers(cfg):
    payload = ok(*call(cfg, "GET", "/admin/servers", admin=True), "server list")
    return payload if isinstance(payload, list) else payload.get("data", payload.get("servers", []))


def cmd_allow_ips(cfg, args):
    ips = set()
    for server in admin_servers(cfg):
        if server.get("ipAddress"):
            ips.add(server["ipAddress"])
    status, config = call(cfg, "GET", "/app/config")
    if status == 200 and isinstance(config, dict):
        ips.update(config.get("apiRelays") or [])
    for info in socket.getaddrinfo(INT_HOST, 443, proto=socket.IPPROTO_TCP):
        ips.add(info[4][0])
    for ip in sorted(ips):
        print(ip)


def cmd_servers_healthy(cfg, args):
    # The admin list reports online, degraded (busy) or offline.
    print(len([s for s in admin_servers(cfg) if s.get("status") != "offline"]))


def cmd_accounts_setup(cfg, args):
    accounts = load_accounts()
    save = lambda: save_accounts(accounts)
    for spec in ACCOUNTS:
        acct = accounts.get(spec["id"])
        if acct is None:
            acct = accounts[spec["id"]] = register_account(cfg, spec)
            save()
            state = "created"
        else:
            state = "exists"
        finish_account(cfg, spec, acct, save)
        print(f"{spec['id']}: {state}, ready ({acct.get('email') or 'anonymous'})")


def cmd_accounts_add(cfg, args):
    if len(args) != 3:
        raise Fail("usage: accounts-add ID EMAIL PASSWORD")
    account_id, email, password = args
    accounts = load_accounts()
    acct = {"kind": "standard", "plan": True, "email": email, "password": password}
    token = login(cfg, acct)
    me = ok(*call(cfg, "GET", "/auth/me", token=token), "profile")
    user = me.get("user", me)
    acct["accountNumber"] = user.get("accountNumber", "")
    acct["id"] = find_admin_record(cfg, acct)["id"]
    accounts[account_id] = acct
    save_accounts(accounts)
    print(f"{account_id}: added {email}")


def cmd_accounts_status(cfg, args):
    accounts = load_accounts()
    problems = []
    for spec in ACCOUNTS:
        acct = accounts.get(spec["id"])
        if not acct:
            problems.append(f"{spec['id']} missing")
            continue
        row = find_admin_record(cfg, acct)
        if row.get("revokedAt"):
            problems.append(f"{spec['id']} revoked")
        if spec["plan"] and row.get("paymentStatus") not in ("active", "trialing", "paid"):
            problems.append(f"{spec['id']} has no active plan (paymentStatus={row.get('paymentStatus')})")
        print(f"{spec['id']}: id={row['id']} count={row['activeConnectionCounter']} "
              f"payment={row.get('paymentStatus')} expires={row.get('subscriptionExpiresAt')}")
    if problems:
        raise Fail("; ".join(problems))


def cmd_account_env(cfg, args):
    """Exports for the UI test runner. Optional second argument: the prefix (default
    TEST_RUNNER_WD_ACCOUNT_; cases with a second account use TEST_RUNNER_WD_ACCOUNT2_)."""
    acct = account(load_accounts(), args[0])
    prefix = args[1] if len(args) > 1 else "TEST_RUNNER_WD_ACCOUNT_"
    values = {
        "EMAIL": acct.get("email", ""),
        "PASSWORD": acct.get("password", ""),
        "NUMBER": acct["accountNumber"],
        "TOTP_SECRET": acct.get("totpSecret") or "",
        # One unused recovery code; the 2FA case that spends it marks it used afterwards.
        "RECOVERY_CODE": next(iter(acct.get("recoveryCodes") or []), ""),
    }
    for key, value in values.items():
        print(f"export {prefix}{key}={json.dumps(value)}")


PURPOSES = {
    "T1": "Main account: connect, kill switch, leaks, device count, switching, logs, most cases",
    "T2": "Second account for two-account cases (DC-9: a pending release must not follow sign-in)",
    "T3": "Anonymous sign-in (SI-2)",
    "T4": "2FA sign-in, wrong code, recovery code (SI-3, SI-6, SI-7)",
    "T5": "Anonymous account with 2FA (SI-4)",
    "T6": "No plan on purpose: paywall (PW-1)",
    "T7": "Gets revoked and restored by the account-loss cases (AL-1 to AL-7)",
}
SHEET_FILE = os.path.join(ROOT, "accounts-sheet.local.md")


def cmd_accounts_sheet(cfg, args):
    """Writes accounts-sheet.local.md (gitignored): every test account, how to sign in, what it is for."""
    accounts = load_accounts()
    lines = ["# WireDog int test accounts", "",
             f"Backend: {api_base(cfg)}. Made by `tools/wd.py accounts-setup`. Int only; never production.",
             "Keep this file off git and out of chat. Regenerate: `python3 tools/wd.py accounts-sheet`.", "",
             "| ID | Type | Sign in with | Password | Plan | 2FA | Used for |",
             "| --- | --- | --- | --- | --- | --- | --- |"]
    for spec in ACCOUNTS:
        acct = accounts.get(spec["id"])
        if not acct:
            lines.append(f"| {spec['id']} | not created yet | | | | | {PURPOSES.get(spec['id'], '')} |")
            continue
        login_with = acct.get("email") or f"account number {acct['accountNumber']}"
        lines.append(f"| {spec['id']} | {spec['kind']} | {login_with} | {acct.get('password') or '(none: number only)'} "
                     f"| {'paid, 12 months' if spec['plan'] else 'none'} | {'yes' if acct.get('totpSecret') else 'no'} "
                     f"| {PURPOSES.get(spec['id'], '')} |")
    totp_accounts = [(k, v) for k, v in accounts.items() if v.get("totpSecret")]
    if totp_accounts:
        lines += ["", "## 2FA", "",
                  "Current code: `python3 tools/wd.py totp SECRET`, or add the secret to an authenticator app.", ""]
        for account_id, acct in totp_accounts:
            codes = ", ".join(acct.get("recoveryCodes") or []) or "none left"
            lines += [f"- **{account_id}** secret `{acct['totpSecret']}`. Unused recovery codes: {codes}"]
    lines += ["", "Account numbers are also accepted with dashes (XXXX-XXXX-XXXX-XXXX).", ""]
    with open(SHEET_FILE, "w") as f:
        f.write("\n".join(lines))
    os.chmod(SHEET_FILE, 0o600)
    print(SHEET_FILE)


def cmd_recovery_used(cfg, args):
    accounts = load_accounts()
    acct = account(accounts, args[0])
    if acct.get("recoveryCodes"):
        acct["recoveryCodes"] = acct["recoveryCodes"][1:]
        save_accounts(accounts)
    print(f"{len(acct.get('recoveryCodes') or [])} recovery codes left")


def cmd_ext_pid(cfg, args):
    """PID of the tunnel extension, from `devicectl device info processes --json-output`."""
    with open(args[0]) as f:
        processes = json.load(f).get("result", {}).get("runningProcesses", [])
    for proc in processes:
        if "WireDogTunnel" in str(proc.get("executable", "")):
            print(proc["processIdentifier"])
            return
    raise Fail("The tunnel extension is not running")


def cmd_count_get(cfg, args):
    print(find_admin_record(cfg, account(load_accounts(), args[0]))["activeConnectionCounter"])


def cmd_count_set(cfg, args):
    acct = account(load_accounts(), args[0])
    ok(*call(cfg, "PATCH", f"/admin/accounts/{acct['id']}",
             {"activeConnectionCounter": int(args[1])}, admin=True), "set count")
    print("ok")


def cmd_revoke(cfg, args):
    acct = account(load_accounts(), args[0])
    ok(*call(cfg, "POST", f"/admin/accounts/{acct['id']}/revoke", {"reason": "abuse"}, admin=True), "revoke")
    print("ok")


def cmd_restore(cfg, args):
    acct = account(load_accounts(), args[0])
    status, payload = call(cfg, "POST", f"/admin/accounts/{acct['id']}/restore", {}, admin=True)
    if status >= 300 and status != 404:   # 404: not revoked, nothing to restore
        ok(status, payload, "restore")
    print("ok")


def cmd_device_pick(cfg, args):
    """Prints UDID, NAME, OS, DEVMODE, TRANSPORT for the first paired iPhone on USB."""
    with open(args[0]) as f:
        devices = json.load(f).get("result", {}).get("devices", [])
    wanted = cfg.get("DEVICE_UDID", "")
    for d in devices:
        hw, props, conn = d.get("hardwareProperties", {}), d.get("deviceProperties", {}), d.get("connectionProperties", {})
        if hw.get("platform") != "iOS" or hw.get("deviceType") not in (None, "iPhone"):
            continue
        if wanted and hw.get("udid") != wanted:
            continue
        print(f"UDID={hw.get('udid', '')}")
        print(f"NAME={json.dumps(props.get('name', ''))}")
        print(f"OS={props.get('osVersionNumber', '')}")
        print(f"DEVMODE={props.get('developerModeStatus', '')}")
        print(f"TRANSPORT={conn.get('transportType', '')}")
        print(f"PAIRING={conn.get('pairingState', '')}")
        return
    raise Fail("No paired iPhone found" + (f" with UDID {wanted}" if wanted else ""))


def cmd_sim_pick(cfg, args):
    import subprocess
    out = subprocess.run(["xcrun", "simctl", "list", "devices", "available", "--json"],
                         capture_output=True, text=True, check=True).stdout
    devices = json.loads(out)["devices"]
    for runtime in sorted(devices, reverse=True):
        if "iOS" not in runtime:
            continue
        for d in devices[runtime]:
            if d["name"].startswith("iPhone"):
                print(d["udid"])
                return
    raise Fail("No iPhone Simulator available")


def cmd_totp(cfg, args):
    print(totp(args[0]))


COMMANDS = {
    "config-check": cmd_config_check, "health": cmd_health, "admin-verify": cmd_admin_verify,
    "home-ip": cmd_home_ip, "allow-ips": cmd_allow_ips, "servers-healthy": cmd_servers_healthy,
    "accounts-setup": cmd_accounts_setup, "accounts-add": cmd_accounts_add,
    "accounts-status": cmd_accounts_status, "account-env": cmd_account_env,
    "count-get": cmd_count_get, "count-set": cmd_count_set, "revoke": cmd_revoke, "restore": cmd_restore,
    "device-pick": cmd_device_pick, "sim-pick": cmd_sim_pick, "totp": cmd_totp,
    "recovery-used": cmd_recovery_used, "ext-pid": cmd_ext_pid, "accounts-sheet": cmd_accounts_sheet,
}


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        print(__doc__)
        sys.exit(2)
    try:
        COMMANDS[sys.argv[1]](load_config(), sys.argv[2:])
    except Fail as e:
        print(f"FAIL: {e}", file=sys.stderr)
        sys.exit(1)
    except (urllib.error.URLError, socket.timeout) as e:
        print(f"FAIL: network: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
