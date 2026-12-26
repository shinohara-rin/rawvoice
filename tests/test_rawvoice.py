#!/usr/bin/env python3
"""End-to-end tests for rawvoice single-binary CLI, MCP server, daemon start/stop, and setup/uninstall."""

import base64
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / "bin" / "rawvoice"


class RawVoiceTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(BIN.exists(), f"Binary not built yet: {BIN}")

    def _mcp_exchange(self, messages):
        proc = subprocess.Popen(
            [str(BIN), "--mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        payload = "\n".join(json.dumps(m) for m in messages) + "\n"
        out, err = proc.communicate(payload, timeout=10)
        self.assertEqual(proc.returncode, 0, f"MCP exited {proc.returncode}: {err}")
        return [json.loads(line) for line in out.splitlines() if line.strip()]

    def test_mcp_initialize_and_tools_list(self):
        resps = self._mcp_exchange([
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
            {"jsonrpc": "2.0", "id": 3, "method": "ping", "params": {}},
        ])
        self.assertEqual(len(resps), 3)
        self.assertEqual(resps[0]["result"]["serverInfo"]["name"], "rawvoice")
        tools = resps[1]["result"]["tools"]
        self.assertEqual(len(tools), 1)
        self.assertEqual(tools[0]["name"], "listen_audio")
        self.assertTrue(tools[0]["annotations"]["readOnlyHint"])
        self.assertEqual(resps[2]["id"], 3)

    def test_mcp_listen_audio_reads_m4a_and_rejects_bad_files(self):
        with tempfile.TemporaryDirectory() as td:
            sample = Path(td) / "clip.m4a"
            raw_bytes = b"\x00\x00\x00\x18ftypM4A \x00\x00\x00\x00M4A mp42isom"
            sample.write_bytes(raw_bytes)
            bad = Path(td) / "secret.txt"
            bad.write_text("nope")

            resps = self._mcp_exchange([
                {
                    "jsonrpc": "2.0",
                    "id": 10,
                    "method": "tools/call",
                    "params": {"name": "listen_audio", "arguments": {"path": str(sample)}},
                },
                {
                    "jsonrpc": "2.0",
                    "id": 11,
                    "method": "tools/call",
                    "params": {"name": "listen_audio", "arguments": {"path": str(bad)}},
                },
                {
                    "jsonrpc": "2.0",
                    "id": 12,
                    "method": "tools/call",
                    "params": {"name": "listen_audio", "arguments": {"path": str(Path(td) / "missing.m4a")}},
                },
            ])
            content = resps[0]["result"]["content"]
            self.assertEqual(content[0]["type"], "audio")
            self.assertEqual(content[0]["mimeType"], "audio/mp4")
            self.assertEqual(base64.b64decode(content[0]["data"]), raw_bytes)

            self.assertTrue(resps[1]["result"]["isError"])
            self.assertTrue(resps[2]["result"]["isError"])

    def test_setup_is_idempotent_and_uninstall_cleans_up(self):
        with tempfile.TemporaryDirectory() as td:
            codex_home = Path(td) / "codex"
            gemini_cfg = Path(td) / "gemini_config"
            codex_home.mkdir()
            existing_agents = codex_home / "AGENTS.md"
            existing_agents.write_text("# My Existing Rules\n\nKeep this untouched.\n")

            env = os.environ.copy()
            env["CODEX_HOME"] = str(codex_home)
            env["GEMINI_CONFIG_DIR"] = str(gemini_cfg)
            env["RAWVOICE_BIN"] = str(BIN)

            for _ in range(2):
                r = subprocess.run([str(BIN), "setup"], env=env, capture_output=True, text=True, check=True)
                self.assertIn("Antigravity plugin", r.stdout)

            agents_text = existing_agents.read_text()
            self.assertIn("Keep this untouched.", agents_text)
            self.assertEqual(agents_text.count("<!-- rawvoice:start -->"), 1)
            self.assertTrue((gemini_cfg / "plugins" / "rawvoice" / "plugin.json").exists())
            self.assertTrue((gemini_cfg / "plugins" / "rawvoice" / "rules" / "AGENTS.md").exists())
            self.assertIn("rawvoice", (codex_home / "config.toml").read_text())

            subprocess.run([str(BIN), "uninstall"], env=env, capture_output=True, text=True, check=True)
            after = existing_agents.read_text()
            self.assertIn("Keep this untouched.", after)
            self.assertNotIn("<!-- rawvoice:start -->", after)
            self.assertFalse((gemini_cfg / "plugins" / "rawvoice").exists())

    def test_daemon_start_status_stop_lifecycle(self):
        with tempfile.TemporaryDirectory() as td:
            env = os.environ.copy()
            env["RAWVOICE_DATA_DIR"] = td
            env["RAWVOICE_CONFIG_DIR"] = td
            try:
                r1 = subprocess.run(
                    [str(BIN), "start", "--no-hud", "--no-preview", "--hotkey", "right_control"],
                    env=env, capture_output=True, text=True, check=True,
                )
                self.assertIn("Started rawvoice", r1.stdout)

                st = json.loads(subprocess.check_output([str(BIN), "status"], env=env, text=True))
                self.assertTrue(st["running"])
                self.assertIsInstance(st["pid"], int)

                # Idempotent start while already running
                r2 = subprocess.run([str(BIN), "start", "--no-hud"], env=env, capture_output=True, text=True, check=True)
                self.assertIn("already running", r2.stdout)

                r3 = subprocess.run([str(BIN), "stop"], env=env, capture_output=True, text=True, check=True)
                self.assertIn("Stopped rawvoice", r3.stdout)

                st2 = json.loads(subprocess.check_output([str(BIN), "status"], env=env, text=True))
                self.assertFalse(st2["running"])
            finally:
                subprocess.run([str(BIN), "stop"], env=env, capture_output=True, text=True)


if __name__ == "__main__":
    unittest.main()
