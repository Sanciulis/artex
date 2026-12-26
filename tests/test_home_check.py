"""Offline tests for the home-check skill. Only loopback fixtures are contacted."""
import contextlib
import http.server
import importlib.util
import io
from pathlib import Path
import socket
import threading
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('home_check', ROOT / 'skills/home-check/scripts/home_check.py')
home_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(home_check)

SERVICE = 'urn:schemas-upnp-org:service:WANIPConnection:1'
DESCRIPTION = f'''<?xml version="1.0"?><root xmlns="urn:schemas-upnp-org:device-1-0"><device>
<manufacturer>Acme</manufacturer><modelName>R1</modelName><serviceList><service>
<serviceType>{SERVICE}</serviceType><controlURL>/ctl</controlURL></service></serviceList></device></root>'''
MAPPING = '''<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
<u:GetGenericPortMappingEntryResponse xmlns:u="x"><NewExternalPort>8080</NewExternalPort>
<NewProtocol>TCP</NewProtocol><NewInternalPort>80</NewInternalPort><NewInternalClient>192.168.0.5</NewInternalClient>
<NewEnabled>1</NewEnabled><NewPortMappingDescription>cam</NewPortMappingDescription>
</u:GetGenericPortMappingEntryResponse></s:Body></s:Envelope>'''


class Router(http.server.BaseHTTPRequestHandler):
    seen = []

    def reply(self, status, body='', **headers):
        self.send_response(status)
        for key, value in headers.items():
            self.send_header(key, value)
        self.send_header('Content-Length', str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        self.seen.append(('GET', self.path))
        if self.path == '/':
            self.reply(302, Location='/login')
        elif self.path == '/desc.xml':
            self.reply(200, DESCRIPTION)
        else:
            self.reply(200, '<title>My\n Router &amp; co</title><input type="password">')

    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length'])).decode()
        self.seen.append(('POST', self.headers['SOAPAction']))
        if '<NewPortMappingIndex>0<' in body:
            self.reply(200, MAPPING)
        else:
            self.reply(500, '<errorCode>713</errorCode>')

    def log_message(self, *args):
        pass


class HomeCheckTests(unittest.TestCase):
    def setUp(self):
        Router.seen = []
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Router)
        self.port = self.server.server_port
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def udp(self, answer):
        """A UDP fixture that answers every datagram; returns its port."""
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(('127.0.0.1', 0))

        def serve():
            with contextlib.suppress(OSError):
                while True:
                    _, sender = sock.recvfrom(4096)
                    sock.sendto(answer, sender)
        threading.Thread(target=serve, daemon=True).start()
        self.addCleanup(sock.close)
        return sock.getsockname()[1]

    def test_only_home_addresses(self):
        self.assertEqual(home_check.private_host('192.168.0.1'), '192.168.0.1')
        for bad in ('8.8.8.8', '127.0.0.1', '169.254.169.254', '192.168.0.0', '192.168.0.255',
                    'example.com', '-iL', '192.168.0.1/24'):
            with self.assertRaises(home_check.CheckError, msg=bad):
                home_check.private_host(bad)
        self.assertEqual(str(home_check.private_network('192.168.0.117/24')), '192.168.0.0/24')
        for bad in ('192.168.0.0/16', '0.0.0.0/0', '8.8.8.0/24', 'x'):
            with self.assertRaises(home_check.CheckError, msg=bad):
                home_check.private_network(bad)

    def test_web_page_follows_redirects_only_on_the_same_device(self):
        end = home_check.time.monotonic() + 10
        page = home_check.web_page('127.0.0.1', self.port, False, end)
        self.assertEqual(page['title'], 'My Router & co')
        self.assertTrue(page['login'])
        self.assertTrue(page['url'].endswith('/login'))
        with self.assertRaises(home_check.CheckError):
            home_check.fetch('http://203.0.113.9/', '127.0.0.1')

    def test_upnp_reads_model_and_mappings(self):
        location = f'HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:{self.port}/desc.xml\r\n\r\n'
        result = home_check.upnp('127.0.0.1', self.udp(location.encode()))
        self.assertEqual(result, {'model': 'Acme R1', 'mappings': ["8080/TCP to 192.168.0.5:80 'cam'"]})
        actions = {name for method, name in Router.seen if method == 'POST'}
        self.assertEqual(actions, {f'"{SERVICE}#GetGenericPortMappingEntry"'})

    def test_upnp_ignores_a_description_on_another_host(self):
        location = b'HTTP/1.1 200 OK\r\nLOCATION: http://203.0.113.9/desc.xml\r\n\r\n'
        result = home_check.upnp('127.0.0.1', self.udp(location))
        self.assertEqual(result, {'model': '', 'mappings': None})

    def test_xml_entities_are_refused(self):
        with self.assertRaises(home_check.CheckError):
            home_check.device_xml('<!DOCTYPE a [<!ENTITY b "c">]><a>&b;</a>')

    def test_nat_pmp(self):
        self.assertTrue(home_check.nat_pmp('127.0.0.1', self.udp(b'\0\x80\0\0' + bytes(8))))
        self.assertFalse(home_check.nat_pmp('127.0.0.1', self.udp(b'\0\x80\0\2' + bytes(8))))

    def run_main(self, xml, *args):
        out = io.StringIO()
        with patch.object(home_check, 'run_nmap', return_value=ET.fromstring(xml)), \
                patch.object(home_check, 'web_page', return_value=None), \
                contextlib.redirect_stdout(out):
            return home_check.main(list(args)), out.getvalue()

    def test_silent_device_is_an_error_and_not_a_clean_result(self):
        xml = '<nmaprun><host><ports><extraports state="filtered" count="64"/></ports></host></nmaprun>'
        code, out = self.run_main(xml, 'device', '192.168.0.9')
        self.assertEqual(code, 1)
        self.assertIn('does not prove that it is safe', out)

    def test_report_groups_ports_with_the_same_problem(self):
        port = '<port protocol="tcp" portid="{}"><state state="open"/><service name="{}"/></port>'
        xml = ('<nmaprun><host><ports>' + port.format(3306, 'mysql') + port.format(5432, 'postgresql') +
               port.format(445, 'microsoft-ds') + '</ports></host></nmaprun>')
        code, out = self.run_main(xml, 'device', '192.168.0.9')
        self.assertEqual(code, 0)
        self.assertEqual(out.count('[medium]'), 1)
        self.assertIn('3306/tcp, 5432/tcp', out)
        self.assertLess(out.index('[medium]'), out.index('[info]'))


if __name__ == '__main__':
    unittest.main()
