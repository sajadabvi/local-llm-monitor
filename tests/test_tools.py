#!/usr/bin/env python3
import http.client
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]


def wait_for_health(port, timeout=5):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=0.25)
            connection.request("GET", "/_monitor/health")
            response = connection.getresponse()
            response.read()
            connection.close()
            if response.status == 200:
                return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError("proxy did not become healthy")


class ToolTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.events = pathlib.Path(self.temp.name) / "events.jsonl"

    def tearDown(self):
        self.temp.cleanup()

    def test_monitorctl_writes_agent_hierarchy_event(self):
        result = subprocess.run([
            sys.executable, str(ROOT / "tools" / "monitorctl.py"),
            "subagent", "start", "--id", "researcher", "--parent-id", "root-task",
            "--title", "Researcher", "--model", "test-model:latest",
            "--event-file", str(self.events),
        ], check=True, capture_output=True, text=True)
        output = json.loads(result.stdout)
        event = json.loads(self.events.read_text().strip())
        self.assertTrue(output["ok"])
        self.assertEqual(event["type"], "subagent.started")
        self.assertEqual(event["parent_id"], "root-task")
        self.assertEqual(event["model"], "test-model:latest")

    def test_proxy_streams_and_records_metrics(self):
        mock_port = 21434
        proxy_port = 21435
        environment = os.environ.copy()
        environment["LLM_MONITOR_EVENT_FILE"] = str(self.events)
        mock = subprocess.Popen([
            sys.executable, str(ROOT / "tests" / "mock_ollama.py"), "--port", str(mock_port)
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        proxy = subprocess.Popen([
            sys.executable, str(ROOT / "tools" / "ollama_monitor_proxy.py"),
            "--port", str(proxy_port), "--upstream-port", str(mock_port),
        ], env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            wait_for_health(proxy_port)
            body = json.dumps({"model": "test-model:latest", "prompt": "not logged", "options": {"num_ctx": 8192}})
            connection = http.client.HTTPConnection("127.0.0.1", proxy_port, timeout=5)
            connection.request("POST", "/api/generate", body=body, headers={"Content-Type": "application/json"})
            response = connection.getresponse()
            response_body = response.read().decode("utf-8")
            connection.close()
            self.assertEqual(response.status, 200)
            self.assertIn('"done": true', response_body)

            lines = [json.loads(line) for line in self.events.read_text().splitlines() if line.strip()]
            self.assertEqual([line["type"] for line in lines], ["request.started", "request.completed"])
            completed = lines[-1]
            self.assertEqual(completed["context_used"], 5)
            self.assertEqual(completed["context_limit"], 8192)
            self.assertEqual(completed["tokens_per_second"], 10.0)
            serialized = self.events.read_text()
            self.assertNotIn("not logged", serialized)
            self.assertNotIn("hello", serialized)
        finally:
            proxy.terminate()
            mock.terminate()
            proxy.wait(timeout=3)
            mock.wait(timeout=3)


if __name__ == "__main__":
    unittest.main()
