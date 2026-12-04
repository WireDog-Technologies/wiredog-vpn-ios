# Device tests

Unattended tests for the iOS app on a real iPhone: preflight checks, the unit tests in the
Simulator, then device cases (connect, kill switch, leaks, device count, account loss) against
the **int** environment. One command, then leave it alone; read `results/<run>/report.md`.

Everything runs on the Mac. The phone stays plugged in by USB and on the home Wi-Fi.

## One-time setup

**Mac**

1. Xcode, signed in with the team account (Xcode > Settings > Accounts).
2. Homebrew tools: `brew install libimobiledevice` and `brew install --cask wireshark`.
   Wireshark brings `tshark` and ChmodBPF, which lets `tcpdump` capture without sudo
   (log out and back in after installing).
3. `cp config.example.env config.local.env` and fill it in. Quote values with spaces
   (`HOME_WIFI_SSID="My Network"`). This file and `accounts.local.json` are gitignored: never commit them.
4. Test accounts on int: `python3 tools/wd.py accounts-setup`. Sign-up allows 3 accounts an hour,
   so run it again an hour later until every account exists. `python3 tools/wd.py accounts-status`
   shows them.

**Test iPhone** (a dedicated phone, never a daily one)

- Latest iOS; erased; no personal Apple ID; SIM removed.
- Settings: passcode off, Auto-Lock Never, Low Power Mode off, iCloud Keychain off,
  automatic iOS updates off (an update mid-run moves Settings screens the tests use).
- Battery: the 80% charge limit on iPhone 15 and later; Optimized Battery Charging on older
  phones, since the phone stays plugged in.
- Developer Mode on (Settings > Privacy & Security). Open Settings > Developer once so its
  Network Link Conditioner is there.
- On the home Wi-Fi, plugged into the Mac, "Trust This Computer" accepted, paired in Xcode
  (Window > Devices and Simulators).
- Run the app once from Xcode on the phone and allow the VPN configuration.

## Running

```
./run.sh                    # quick run
./run.sh --full             # also the long cases (account loss, long waits)
./run.sh --only killswitch  # one area or case ID; comma list allowed
./run.sh --preflight-only   # just the checks
./run.sh --list --full      # what a run would do, without touching the phone
```

A quick run is about 57 cases (a few hours); `--full` adds about 44 more, including reboots and
waits of up to 15 minutes (most of a day).

If `./run.sh` is not executable after a pull, run `chmod +x run.sh` once.

The run stops before any test if a preflight check fails; the log says which one and how to fix
it. `--force` goes on anyway (for debugging the tests themselves).

## What a run does

1. Preflight on the Mac (power, tools, disk, clock, config), int (health, admin key, test
   accounts, VPN servers) and the phone (USB, Developer Mode, power, SIM, USB capture).
2. Unit tests on a Simulator. A failure stops the run.
3. Builds the app and UI tests for the phone and confirms the build points at int.
4. Reads the phone's settings with a small UI test: Wi-Fi network, VPN off, Auto-Lock, Low Power
   Mode, Network Link Conditioner, and that the phone shares the Mac's public IP.
5. Runs each case in `cases.tsv`: sets the account's device count, starts a packet capture,
   runs the UI test, stops the capture, checks it for leaks, reads the count.
   - A case that runs past its time limit (15 minutes; 45 in a full run) is stopped and marked TIMEOUT.
   - A device hiccup (phone busy, runner lost) gets one retry before the case counts as failed.
   - After any case that did not pass, a recovery step turns the network conditioner and the VPN
     off and reopens the app, so one failure does not spill into the next case.
   - Failure screenshots are exported to `cases/<ID>/screens/`.
6. Writes `report.md` (with the manual checklist from `cases.tsv`) and `summary.tsv`.

## How cases are judged

- **Test:** the UI test's own assertions (status text, exit IP, internet working).
- **Leak check** (`tools/leakcheck.py`): within the windows the test marks (`guard-*` with the kill
  switch on, `steady-*` while connected), any packet outside the tunnel that is not on the allowed
  list is a leak. Allowed: the int VPN nodes, the rescue relay, the int API, DHCP, ARP, IPv6
  neighbor discovery, local network, Apple push. DNS outside the tunnel is always a leak.
  Case LK-0 runs first and must see a leak with the VPN off. If it does not, the checker is blind,
  and no leak result in that run is trusted.
- **Device count:** read through the int admin API after the case and compared with `end_count`.
  Higher means a session was never released; lower means a double release. Each case starts
  from its own `start_count`, so a wrong count never blocks the next case. A failed reset stops
  the run.

## Adding a case

1. Add a test method in `wiredog-vpnUITests/` (helpers are in `Support/`).
2. Mark the leak windows with `mark("guard-start")` / `mark("guard-end")` (or `steady-*`).
3. Add a row to `cases.tsv`. The `options` column takes a semicolon list:
   - `profile=P0..P3`: kill switch / Auto-Connect profile, read by the test (`applyCaseProfile`)
   - `repeat=N`: run it N times (timing-sensitive cases)
   - `timeout=SECONDS`: a longer or shorter limit than the default
   - `also=T2:2`: a second account, set to that count before and checked after
4. Steps joined by `>` run in order, with Mac actions between them: `reboot`, `wait:SECONDS`.
5. A test can ask the Mac to act mid-case by calling `request(...)`: `revoke`, `restore`,
   `kill-extension` (stops the tunnel extension), `recovery-used`.
6. Mode `manual` rows are not run; they are listed in the report's checklist.

## Files

| Path | What it is |
| --- | --- |
| `run.sh` | The run |
| `cases.tsv` | The case catalog |
| `tools/wd.py` | Int API, test accounts, device helpers |
| `tools/leakcheck.py` | Leak rules for one capture |
| `config.example.env` | Template for `config.local.env` |
| `../../wiredog-vpnUITests/` | The UI tests that run on the phone |
| `results/` | Run output (gitignored) |
