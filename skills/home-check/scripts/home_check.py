#!/usr/bin/env python3
"""Read-only security check of devices on the user's own home network.

  home_check.py network [CIDR]   list the devices (at most a /24)
  home_check.py router IP        ports, admin page, UPnP and NAT-PMP
  home_check.py device IP        ports and web page of any other device

It never tries a password, sends an exploit or changes a setting. Only private
IPv4 addresses are accepted. The time limits below add up to less than the 120 s
that ARTEX gives one command by default.
"""
import argparse
import html
import http.client
import ipaddress
import os
import re
import socket
import ssl
import subprocess
import sys
import time
import urllib.parse
import xml.etree.ElementTree as ET

PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
MAX_BODY = 256 * 1024
MAX_MAPPINGS = 32

TCP_PORTS = (
    "21,22,23,53,80,81,88,111,135,139,443,445,515,548,554,631,873,1080,1433,1723,1883,1900,2049,2323,"
    "2375,3000,3306,3389,4567,5000,5001,5060,5357,5432,5555,5900,5901,5985,6379,7547,7681,8000,8008,"
    "8080,8081,8088,8123,8181,8291,8443,8554,8728,8883,8888,9000,9090,9100,9200,10000,11434,27017,"
    "32400,37777,49152,52869"
)
WEB_PORTS = {80, 81, 88, 443, 5000, 5001, 8000, 8080, 8081, 8088, 8443, 8888}
TLS_PORTS = {443, 5001, 8443}

# port -> (severity, problem, fix). "info" is a question for the owner, not a finding.
RISKS = {
    21: ("medium", "FTP sends passwords and files without encryption", "turn FTP off, or use SFTP"),
    22: ("info", "SSH remote access is on", "turn it off if you do not use it"),
    23: ("medium", "Telnet remote access sends passwords without encryption", "turn Telnet off"),
    111: ("info", "an RPC service is reachable", "turn off NFS/RPC if you do not use it"),
    139: ("info", "Windows/Samba file sharing is on", "share only what you need, with a password"),
    445: ("info", "Windows/Samba file sharing is on", "share only what you need, with a password"),
    554: ("info", "a camera video stream (RTSP) is reachable", "require a password for the video stream"),
    873: ("info", "rsync file copying is reachable", "turn it off or require a password"),
    1433: ("medium", "a database is reachable from the network", "limit it to the device itself"),
    1723: ("medium", "PPTP VPN uses broken encryption", "replace it with WireGuard or OpenVPN"),
    1883: ("info", "MQTT smart-home messages travel without encryption", "require a password, or use port 8883"),
    2049: ("info", "NFS file sharing is on", "limit it to the devices that need it"),
    2323: ("medium", "a port often used by Telnet, without encryption, is open", "turn Telnet off"),
    2375: ("high", "the port Docker uses for control without encryption is open", "close port 2375 in Docker"),
    3306: ("medium", "a database is reachable from the network", "limit it to the device itself"),
    3389: ("info", "Windows Remote Desktop is on", "turn it off if you do not use it"),
    5432: ("medium", "a database is reachable from the network", "limit it to the device itself"),
    5555: ("medium", "the port Android uses for network debugging (ADB) is open", "turn off wireless debugging"),
    5900: ("info", "VNC screen sharing is on", "turn it off or use a strong password"),
    5901: ("info", "VNC screen sharing is on", "turn it off or use a strong password"),
    6379: ("medium", "a database is reachable from the network", "limit it to the device itself"),
    7547: ("info", "the provider's remote management port (TR-069) is open inside the network",
           "ask the provider whether only they can use it"),
    8291: ("info", "MikroTik management (Winbox) is on", "limit it to one trusted device"),
    8728: ("info", "MikroTik management (API) is on", "turn it off if you do not use it"),
    9200: ("medium", "a database is reachable from the network", "limit it to the device itself"),
    11434: ("medium", "the port of the Ollama AI server, which has no password of its own, is open",
            "limit it to the device itself"),
    27017: ("medium", "a database is reachable from the network", "limit it to the device itself"),
}
SEVERITIES = ("high", "medium", "low", "info")


class CheckError(Exception):
    pass


NET_ERRORS = (OSError, http.client.HTTPException, ValueError, CheckError)


def private_host(value):
    try:
        ip = ipaddress.IPv4Address(value)
    except ValueError:
        raise CheckError(f"{value!r} is not an IPv4 address such as 192.168.0.1") from None
    if not any(ip in net for net in PRIVATE):
        raise CheckError(f"{ip} is not a home network address; this check is only for the user's own network")
    if int(ip) & 0xFF in (0, 255):
        raise CheckError(f"{ip} is normally a whole network, not a device; run: home_check.py network")
    return str(ip)


def private_network(value):
    try:
        net = ipaddress.IPv4Network(value, strict=False)
    except ValueError:
        raise CheckError(f"{value!r} is not a network such as 192.168.0.0/24") from None
    if net.prefixlen < 24:
        raise CheckError(f"{net} is too large; use a /24 such as 192.168.0.0/24")
    if not any(net.subnet_of(p) for p in PRIVATE):
        raise CheckError(f"{net} is not a home network; this check is only for the user's own network")
    return net


def own_address(target="192.0.2.1"):
    """Address this machine uses to reach `target`. connect() on UDP sends nothing."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect((target, 9))
            return s.getsockname()[0]
        except OSError:
            return None


def run_nmap(args, xml, limit):
    """Run nmap and return its parsed XML."""
    try:
        done = subprocess.run(["nmap", "-n", "-T4", "-oX", xml, *args],
                              capture_output=True, text=True, timeout=limit)
    except FileNotFoundError:
        raise CheckError("nmap is not installed") from None
    except subprocess.TimeoutExpired:
        raise CheckError(f"nmap did not finish within {limit} s") from None
    if done.returncode == 0:
        try:
            return ET.parse(xml).getroot()
        except (OSError, ET.ParseError):
            pass
    lines = (done.stderr or done.stdout).strip().splitlines()
    raise CheckError("nmap failed: " + (lines[-1] if lines else "no output"))


def clean(text, limit=80):
    """Device-supplied text as one short printable line."""
    text = "".join(c if c.isprintable() else " " for c in text or "")
    return " ".join(text.split())[:limit]


def open_ports(root):
    ports = {}
    for port in root.iterfind("host/ports/port"):
        if port.find("state").get("state") != "open":
            continue
        service = port.find("service")
        attrs = service.attrib if service is not None else {}
        ports[int(port.get("portid"))] = {
            "service": attrs.get("name", "unknown"),
            "tls": attrs.get("tunnel") == "ssl" or "https" in attrs.get("name", ""),
            "product": clean(f"{attrs.get('product', '')} {attrs.get('version', '')}"),
        }
    return ports


def scan_ports(ip):
    """Find the open ports, then ask only those for their version."""
    xml = f"home-check-{ip}.xml"
    root = run_nmap(["-Pn", "-sT", "--host-timeout", "30s", "-p", TCP_PORTS, ip], xml, 35)
    host = root.find("host")
    if host is None or host.get("timedout") == "true":
        raise CheckError(f"{ip} did not answer in time")
    ports = open_ports(root)
    if not ports:
        states = [*root.iterfind("host/ports/extraports"), *root.iterfind("host/ports/port/state")]
        if not any(s.get("state") == "closed" for s in states):
            raise CheckError(f"no answer from {ip}: the address may be wrong, the device may be off, "
                             "or a firewall hides it. This does not prove that it is safe")
        return ports, xml
    versions = f"home-check-{ip}-versions.xml"
    try:
        root = run_nmap(["-Pn", "-sT", "-sV", "--version-light", "--host-timeout", "25s",
                         "-p", ",".join(map(str, ports)), ip], versions, 30)
        detailed = open_ports(root)
        if set(detailed) == set(ports):
            return detailed, versions
    except CheckError:
        pass
    return ports, xml


def fetch(url, host, method="GET", body=None, headers=None):
    """One direct request, to `host` only."""
    parts = urllib.parse.urlsplit(url)
    if parts.hostname != host or parts.scheme not in ("http", "https"):
        raise CheckError("the device pointed to another address")
    if parts.scheme == "https":
        # Home devices use self-signed certificates, and nothing secret is sent.
        context = ssl.create_default_context()
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        conn = http.client.HTTPSConnection(host, parts.port, timeout=3, context=context)
    else:
        conn = http.client.HTTPConnection(host, parts.port, timeout=3)
    agent = os.environ.get("ARTEX_HTTP_USER_AGENT", "").strip()
    if not (agent and agent.isascii() and agent.isprintable()):
        agent = "Mozilla/5.0"
    path = urllib.parse.quote(parts.path or "/", safe="/%:@!$&'()*+,;=~")
    if parts.query:
        path += "?" + urllib.parse.quote(parts.query, safe="/%:@!$&'()*+,;=~?")
    try:
        conn.request(method, path, body=body, headers={"User-Agent": agent, **(headers or {})})
        reply = conn.getresponse()
        return reply.status, reply.headers, reply.read(MAX_BODY).decode("utf-8", "replace")
    finally:
        conn.close()


def web_page(ip, port, tls, end):
    """What the first page of a web interface shows without signing in."""
    url = f"{'https' if tls else 'http'}://{ip}:{port}/"
    page = None
    for _ in range(4):
        if time.monotonic() > end:
            break
        try:
            status, headers, body = fetch(url, ip)
        except NET_ERRORS:
            break  # keep what the last page showed
        title = re.search(r"<title[^>]*>(.*?)</title>", body, re.I | re.S)
        auth = headers.get("WWW-Authenticate", "")
        realm = re.search(r'realm="?([^",]*)', auth)
        page = {
            "url": url.split("?")[0],
            "status": status,
            "title": clean(html.unescape(title.group(1))) if title else "",
            "server": clean(headers.get("Server")),
            "realm": clean(realm.group(1)) if realm else "",
            "login": bool(auth) or bool(re.search(r"type\s*=\s*[\"']?password", body, re.I)),
        }
        target = headers.get("Location")
        if status not in (301, 302, 303, 307, 308) or not target:
            break
        url = urllib.parse.urljoin(url, target)
    return page


def device_xml(text):
    if "<!DOCTYPE" in text or "<!ENTITY" in text:
        raise CheckError("unexpected XML")
    try:
        root = ET.fromstring(text)
    except ET.ParseError:
        raise CheckError("unreadable XML") from None
    for element in root.iter():
        element.tag = element.tag.rsplit("}", 1)[-1]
    return root


def upnp_location(ip, port):
    """Ask for the router's UPnP description, and accept an answer only from it."""
    message = "\r\n".join((
        "M-SEARCH * HTTP/1.1", "HOST: 239.255.255.250:1900", 'MAN: "ssdp:discover"', "MX: 1",
        "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1", "", "")).encode()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        for target in (ip, "239.255.255.250"):
            try:
                s.sendto(message, (target, port))
            except OSError:
                pass
        end = time.monotonic() + 3
        while (left := end - time.monotonic()) > 0:
            s.settimeout(left)
            try:
                data, sender = s.recvfrom(4096)
            except ConnectionError:
                continue
            except OSError:
                break
            found = re.search(rb"^location:\s*(\S+)", data, re.I | re.M)
            if sender[0] == ip and found:
                return found.group(1).decode("ascii", "replace")
    return None


def read_mappings(url, ip, service):
    """Ports the router opened on request, or None when it does not say."""
    action = "GetGenericPortMappingEntry"
    mappings = []
    end = time.monotonic() + 8
    for index in range(MAX_MAPPINGS):
        if time.monotonic() > end:
            break
        envelope = (
            '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
            f'<u:{action} xmlns:u="{service}"><NewPortMappingIndex>{index}</NewPortMappingIndex>'
            f"</u:{action}></s:Body></s:Envelope>")
        status, _, body = fetch(url, ip, "POST", envelope.encode(), {
            "Content-Type": 'text/xml; charset="utf-8"', "SOAPAction": f'"{service}#{action}"'})
        if status != 200:
            # 713 is the standard "no more entries" answer.
            return mappings if mappings or re.search(r"errorCode>\s*713\s*<", body) else None
        entry = {e.tag: clean(e.text, 40) for e in device_xml(body).iter()}
        if entry.get("NewEnabled") != "0":
            mappings.append(f"{entry.get('NewExternalPort')}/{entry.get('NewProtocol')} to "
                            f"{entry.get('NewInternalClient')}:{entry.get('NewInternalPort')} "
                            f"{entry.get('NewPortMappingDescription', '')!r}")
    return mappings


def upnp(ip, port=1900):
    """The UPnP model and the ports it opened, or None without UPnP. Only reads."""
    location = upnp_location(ip, port)
    if not location:
        return None
    result = {"model": "", "mappings": None}
    try:
        status, _, body = fetch(location, ip)
        if status != 200:
            return result
        root = device_xml(body)
    except NET_ERRORS:
        return result
    names = [clean(root.findtext(f".//{key}")) for key in ("manufacturer", "modelName", "modelNumber")]
    result["model"] = " ".join(dict.fromkeys(n for n in names if n))
    base = root.findtext("URLBase") or location
    for service in root.iter("service"):
        kind = service.findtext("serviceType") or ""
        if not re.fullmatch(r"urn:schemas-upnp-org:service:WAN(IP|PPP)Connection:\d", kind):
            continue
        try:
            url = urllib.parse.urljoin(base, service.findtext("controlURL") or "")
            mappings = read_mappings(url, ip, kind)
        except NET_ERRORS:
            continue
        if mappings is not None:
            result["mappings"] = (result["mappings"] or []) + mappings
    return result


def nat_pmp(ip, port=5351):
    """True when the router answers the NAT-PMP address question."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(1)
        for _ in range(2):
            try:
                s.sendto(b"\0\0", (ip, port))
                data, sender = s.recvfrom(64)
            except OSError:
                continue
            if sender[0] == ip and data[:4] == b"\0\x80\0\0":
                return True
    return False


def port_opening(ip):
    """Print whether devices can open ports by themselves; return the points to review."""
    points = []
    print("\nAUTOMATIC PORT OPENING")
    info = upnp(ip)
    if info is None:
        print("- UPnP: no answer")
    else:
        print("- UPnP: on" + (f", model {info['model']!r}" if info["model"] else ""))
        points.append(("low", "UPnP on", "any app or malware at home can ask the router to open ports",
                       f"UPnP answer from {ip}", "turn UPnP off if no game or app needs it"))
        if info["mappings"] is None:
            print("- ports opened through UPnP: the router did not say")
        else:
            print(f"- ports opened through UPnP: {len(info['mappings'])}")
            for mapping in info["mappings"]:
                points.append(("info", "port opened through UPnP", "an app asked to be reachable from outside",
                               mapping, "remove it if you do not recognize the device or app"))
    if nat_pmp(ip):
        print("- NAT-PMP: on")
        points.append(("low", "NAT-PMP on", "any app or malware at home can ask the router to open ports",
                       f"NAT-PMP answer from {ip}", "turn it off if no game or app needs it"))
    else:
        print("- NAT-PMP: no answer")
    return points


def check_host(ip, router):
    ports, xml = scan_ports(ip)
    points = {}  # problem -> [severity, name, evidence, fix]; one entry per problem
    print(f"RESULT {'router' if router else 'device'} {ip}")
    print(f"\nOPEN TCP PORTS ({len(ports)} open of {len(TCP_PORTS.split(','))} checked)")
    pages = []
    web_end = time.monotonic() + 15
    for number, port in sorted(ports.items()):
        print(f"- {number}/tcp {port['service']}" + (f" ({port['product']})" if port["product"] else ""))
        if number in RISKS:
            severity, problem, fix = RISKS[number]
            if problem in points:
                points[problem][2] += f", {number}/tcp"
            else:
                points[problem] = [severity, f"port {number} open", f"open on {ip}: {number}/tcp", fix]
        if time.monotonic() < web_end and (number in WEB_PORTS or port["service"].startswith("http")):
            page = web_page(ip, number, port["tls"] or number in TLS_PORTS, web_end)
            if page:
                pages.append(page)
    print("\nWEB PAGES")
    for page in pages:
        details = [f"status {page['status']}", "asks for a password" if page["login"] else "no password field seen"]
        details += [f"{key} {page[key]!r}" for key in ("title", "server", "realm") if page[key]]
        print(f"- {page['url']}: " + ", ".join(details))
    if not pages:
        print("- none")
    plain = [page["url"] for page in pages if page["login"] and page["url"].startswith("http://")]
    if plain:
        points["the sign-in page does not use encryption"] = [
            "low", "sign-in page without HTTPS", ", ".join(plain), "use HTTPS if the device offers it"]
    lines = [(severity, name, problem, evidence, fix)
             for problem, (severity, name, evidence, fix) in points.items()]
    if router:
        lines += port_opening(ip)
    print("\nPOINTS TO REVIEW")
    for severity, name, problem, evidence, fix in sorted(lines, key=lambda p: SEVERITIES.index(p[0])):
        print(f"- [{severity}] {name}: {problem}. Evidence: {evidence}. Fix: {fix}.")
    if not lines:
        print("- none in what was checked")
    print("\nNOT CHECKED: password strength, firmware version, Wi-Fi settings, other ports, "
          "and what is reachable from the internet.")
    print(f"SCAN FILE: {xml}")


def maker(mac):
    if mac is not None and mac.get("vendor"):
        return "maker " + clean(mac.get("vendor"))
    if mac is not None and int(mac.get("addr").split(":")[0], 16) & 2:
        return "random address, usually a phone, tablet or laptop"
    return "maker unknown"


def check_network(value):
    if value is None:
        own = own_address()
        if own is None:
            raise CheckError("no network connection; pass the network, such as 192.168.0.0/24")
        value = f"{own}/24"
    net = private_network(value)
    own = own_address(str(net[1] if net.num_addresses > 1 else net[0]))
    xml = "home-check-network.xml"
    try:
        root = run_nmap(["-sn", str(net)], xml, 60)
    except CheckError:
        root = run_nmap(["-sn", "--unprivileged", str(net)], xml, 45)  # no raw sockets here
    hosts = {}
    for host in root.iterfind("host"):
        address = {a.get("addrtype"): a for a in host.iterfind("address")}
        if host.find("status").get("state") == "up" and "ipv4" in address:
            ip = address["ipv4"].get("addr")
            hosts[ipaddress.IPv4Address(ip)] = (
                "this device, where ARTEX runs" if ip == own else maker(address.get("mac")))
    print(f"RESULT network {net}\n\nDEVICES FOUND ({len(hosts)})")
    for ip, note in sorted(hosts.items()):
        print(f"- {ip}: {note}")
    print("\nNOT CHECKED: open ports. Sleeping phones and devices on a guest Wi-Fi may be missing. "
          "Only the owner can say which devices are known.")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Read-only check of the user's own home network")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("network").add_argument("cidr", nargs="?")
    commands.add_parser("router").add_argument("ip")
    commands.add_parser("device").add_argument("ip")
    args = parser.parse_args(argv)
    try:
        if args.command == "network":
            check_network(args.cidr)
        else:
            check_host(private_host(args.ip), args.command == "router")
    except CheckError as error:
        print(f"ERROR: {error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
