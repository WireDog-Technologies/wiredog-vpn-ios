#!/usr/bin/env python3
"""Checks one case's packet capture for traffic outside the tunnel.

    leakcheck.py --pcap FILE --marks FILE --mode guard|steady|expect-leak --allow FILE [--lan]

Marks come from the UI test (`WDMARK name epoch`). The windows checked are the pairs
`guard-start`/`guard-end` (mode guard), `steady-start`/`steady-end` (mode steady), or the guard
pairs in expect-leak mode (Test 0, where direct traffic is expected and must be seen).

Inside a window a packet is a leak if it went outside the tunnel and is not on the always-allowed
list: VPN nodes, the rescue relay and the int API (from --allow), DHCP, ARP, IPv6 neighbor
discovery, local network traffic when --lan is given, and Apple push (17.0.0.0/8, TCP 5223).
DNS (port 53) outside the tunnel is always a leak, even to the local router.

Exit: 0 pass (expect-leak: a leak was seen), 1 fail, 2 could not judge.
"""
import argparse
import collections
import ipaddress
import json
import subprocess
import sys

TUNNEL_PREFIXES = ("utun", "ipsec", "tun")
IFACE_FIELDS = ("pktap.ifname", "frame.interface_name")
MARGIN = 1.0  # seconds trimmed off each window edge (phone and Mac clocks differ slightly)
APPLE = ipaddress.ip_network("17.0.0.0/8")


def tshark_fields():
    out = subprocess.run(["tshark", "-G", "fields"], capture_output=True, text=True).stdout
    return {line.split("\t")[2] for line in out.splitlines() if line.count("\t") >= 2}


def read_packets(pcap):
    known = tshark_fields()
    iface_field = next((f for f in IFACE_FIELDS if f in known), None)
    fields = ["frame.time_epoch", "ip.src", "ip.dst", "ipv6.src", "ipv6.dst",
              "udp.srcport", "udp.dstport", "tcp.srcport", "tcp.dstport", "icmpv6.type", "dns.qry.name"]
    if iface_field:
        fields.append(iface_field)
    cmd = ["tshark", "-r", pcap, "-T", "fields", "-E", "separator=\t", "-E", "occurrence=f"]
    for f in fields:
        cmd += ["-e", f]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip()[:300])
    packets = []
    for line in proc.stdout.splitlines():
        values = line.split("\t") + [""] * len(fields)
        packets.append(dict(zip(fields, values)))
    return packets, iface_field


def windows(marks_file, mode):
    prefix = "steady" if mode == "steady" else "guard"
    result, start = [], None
    with open(marks_file) as f:
        for line in f:
            parts = line.split()
            if len(parts) != 2:
                continue
            name, epoch = parts[0], float(parts[1])
            if name == f"{prefix}-start":
                start = epoch
            elif name == f"{prefix}-end" and start is not None:
                result.append((start + MARGIN, epoch - MARGIN))
                start = None
    return [(a, b) for a, b in result if b > a]


def ip(value):
    try:
        return ipaddress.ip_address(value) if value else None
    except ValueError:
        return None


def is_local(addr):
    return addr is not None and (addr.is_private or addr.is_link_local or addr.is_multicast
                                 or str(addr) == "255.255.255.255")


def port(p, *names):
    for name in names:
        if p.get(name, "").isdigit():
            yield int(p[name])


def phone_lan_ip(packets, allow):
    """The phone's Wi-Fi address: the source of WireGuard packets to a VPN node, else the most
    common private source talking to the internet."""
    wg = collections.Counter(p["ip.src"] for p in packets
                             if p["ip.dst"] in allow and 443 in port(p, "udp.dstport"))
    if wg:
        return wg.most_common(1)[0][0]
    out = collections.Counter(p["ip.src"] for p in packets
                              if is_local(ip(p["ip.src"])) and not is_local(ip(p["ip.dst"])))
    return out.most_common(1)[0][0] if out else None


def outside_tunnel(p, iface_field, lan_ip):
    """True, False, or None when it cannot be told."""
    if iface_field and p.get(iface_field):
        return not p[iface_field].startswith(TUNNEL_PREFIXES) and not p[iface_field].startswith("lo")
    if p["ip.src"] or p["ip.dst"]:
        return lan_ip is not None and lan_ip in (p["ip.src"], p["ip.dst"])
    if p["ipv6.src"] or p["ipv6.dst"]:
        return None
    return False   # not IP (ARP and the like)


def classify(p, allow, lan):
    """Returns None if allowed, else a short reason."""
    src, dst = ip(p["ip.src"] or p["ipv6.src"]), ip(p["ip.dst"] or p["ipv6.dst"])
    if src is None and dst is None:
        return None                                         # ARP and other non-IP
    ports = set(port(p, "udp.srcport", "udp.dstport", "tcp.srcport", "tcp.dstport"))
    if 53 in ports or p["dns.qry.name"]:
        return f"DNS {p['dns.qry.name'] or ''} to {dst}".strip()
    if ports & {67, 68, 546, 547}:
        return None                                         # DHCP
    if p["icmpv6.type"] in ("133", "134", "135", "136", "137"):
        return None                                         # neighbor discovery
    peers = {str(a) for a in (src, dst) if a is not None}
    if peers & allow:
        return None                                         # VPN node, relay, int API
    if any(a is not None and a in APPLE for a in (src, dst)) or 5223 in ports:
        return None                                         # Apple push
    if lan and all(is_local(a) for a in (src, dst) if a is not None):
        return None                                         # local network, LAN Access on
    return f"{src} -> {dst} ports {sorted(ports)}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pcap", required=True)
    ap.add_argument("--marks", required=True)
    ap.add_argument("--mode", choices=["guard", "steady", "expect-leak"], required=True)
    ap.add_argument("--allow", required=True)
    ap.add_argument("--lan", action="store_true")
    ap.add_argument("--json", help="write details here")
    a = ap.parse_args()

    with open(a.allow) as f:
        allow = {line.strip() for line in f if line.strip()}
    wins = windows(a.marks, a.mode)
    if not wins:
        print("NOT JUDGED: no complete window marks in this case")
        sys.exit(2)
    try:
        packets, iface_field = read_packets(a.pcap)
    except (RuntimeError, FileNotFoundError) as e:
        print(f"NOT JUDGED: could not read the capture: {e}")
        sys.exit(2)

    lan_ip = phone_lan_ip(packets, allow)
    in_window = [p for p in packets
                 if p["frame.time_epoch"] and any(s <= float(p["frame.time_epoch"]) <= e for s, e in wins)]
    leaks, unknown = [], 0
    for p in in_window:
        where = outside_tunnel(p, iface_field, lan_ip)
        if where is None:
            unknown += 1
            continue
        if where:
            reason = classify(p, allow, a.lan)
            if reason:
                leaks.append({"time": p["frame.time_epoch"], "why": reason,
                              "iface": p.get(iface_field, "") if iface_field else ""})

    summary = {"windows": len(wins), "packets_in_windows": len(in_window), "leaks": len(leaks),
               "unclassified_ipv6": unknown, "interface_field": iface_field, "phone_lan_ip": lan_ip,
               "first_leaks": leaks[:20]}
    if a.json:
        with open(a.json, "w") as f:
            json.dump(summary, f, indent=2)

    how = f"interface from {iface_field}" if iface_field else f"by phone Wi-Fi address {lan_ip}"
    print(f"{len(in_window)} packets in {len(wins)} window(s), judged {how}; "
          f"{len(leaks)} outside the tunnel; {unknown} IPv6 not classified")
    for leak in leaks[:5]:
        print(f"  LEAK {leak['time']} {leak['iface']} {leak['why']}")

    if not in_window:
        print("NOT JUDGED: the capture saw nothing during the case")
        sys.exit(2)
    if a.mode == "expect-leak":
        sys.exit(0 if leaks else 1)
    if leaks:
        sys.exit(1)
    if not iface_field and lan_ip is None:
        print("NOT JUDGED: could not tell which packets used Wi-Fi")
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
