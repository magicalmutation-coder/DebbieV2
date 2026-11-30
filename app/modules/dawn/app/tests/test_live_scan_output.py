import io
import subprocess
import unittest
from unittest.mock import patch

from app.services.nmap_service import NmapRunner, ScanError


class _Writer:
    def __init__(self):
        self.rows = []

    def write(self, scan_id, result):
        self.rows.append((scan_id, result))


class _FakeProcess:
    def __init__(self, stdout, stderr, wait_result=0, timeout=False):
        self.stdout = io.StringIO(stdout)
        self.stderr = io.StringIO(stderr)
        self.wait_result = wait_result
        self.timeout = timeout
        self.killed = False
        self.wait_count = 0

    def wait(self, timeout=None):
        self.wait_count += 1
        if self.timeout and self.wait_count == 1:
            raise subprocess.TimeoutExpired(['nmap'], timeout)
        return self.wait_result

    def poll(self):
        return None if self.timeout and not self.killed else self.wait_result

    def kill(self):
        self.killed = True


class LiveNmapOutputTests(unittest.TestCase):
    XML = ('<nmaprun>\n<host>\n<status state="up"/>\n'
           '<address addr="192.0.2.4"/>\n<ports>\n'
           '<port protocol="tcp" portid="80"><state state="open"/>'
           '<service name="http"/></port>\n</ports>\n</host>\n</nmaprun>\n')

    def test_streams_stdout_stderr_and_preserves_report_output(self):
        writer = _Writer()
        proc = _FakeProcess(self.XML, 'Nmap warning: test notice\n')
        lines = []
        runner = NmapRunner(writer, timeout=10)
        runner._build_command = lambda target, options: ['nmap', target]

        with patch('app.services.nmap_service.subprocess.Popen', return_value=proc):
            report = runner.run_scan('192.0.2.4', {'mode': 'passive'}, 'scan-live', lines.append)

        self.assertTrue(any('Nmap stdout: <nmaprun>' in line for line in lines))
        self.assertTrue(any('Nmap stderr: Nmap warning' in line for line in lines))
        self.assertEqual(report['raw_output'], self.XML)
        self.assertEqual(report['findings'][0]['host'], '192.0.2.4')
        self.assertEqual(writer.rows[-1][1]['status'], 'completed')

    def test_timeout_persists_partial_xml_and_reaps_process(self):
        writer = _Writer()
        partial = '<nmaprun>\n'
        proc = _FakeProcess(partial, 'partial warning\n', wait_result=-9, timeout=True)
        runner = NmapRunner(writer, timeout=1)
        runner._build_command = lambda target, options: ['nmap', target]

        with patch('app.services.nmap_service.subprocess.Popen', return_value=proc):
            with self.assertRaises(ScanError):
                runner.run_scan('192.0.2.4', {'mode': 'passive'}, 'scan-timeout')

        self.assertTrue(proc.killed)
        saved = writer.rows[-1][1]
        self.assertEqual(saved['status'], 'timeout')
        self.assertEqual(saved['raw_output'], partial)
        self.assertEqual(saved['stderr'], 'partial warning\n')


if __name__ == '__main__':
    unittest.main()
