import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


HOST = Path(__file__).resolve().parent
TOOL = HOST / "acp_setup.py"
FIXTURE = r'''
import json
from pathlib import Path
import sys

workspace, state, mode = sys.argv[1:]
for line in sys.stdin:
    request = json.loads(line)
    method = request["method"]
    if method == "initialize":
        caps = {"loadSession": True, "sessionCapabilities": {"list": {}}}
        if mode == "no-list":
            caps.pop("sessionCapabilities")
        result = {"protocolVersion": 1, "agentCapabilities": caps}
    elif method == "session/list":
        rows = [
            {"sessionId": "main", "cwd": workspace, "title": "Selected main chat"},
            {"sessionId": "other", "cwd": "/different/workspace", "title": "must not leak"},
        ]
        if Path(state).exists():
            rows.append({"sessionId": "created-empty", "cwd": workspace})
        result = {"sessions": rows if mode != "foreign-only" else rows[1:]}
    elif method == "session/new":
        Path(state).write_text("created")
        result = {"sessionId": "created-empty"}
    elif method == "session/load":
        wanted = request["params"]["sessionId"]
        if wanted == "created-empty" and not Path(state).exists():
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "error": {"code": -1}}), flush=True)
            continue
        result = {"sessionId": wanted}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
'''


class ACPSetupTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.workspace = Path(self.tmp.name, "workspace")
        self.workspace.mkdir()
        self.fixture = Path(self.tmp.name, "fixture.py")
        self.fixture.write_text(FIXTURE)
        self.state = Path(self.tmp.name, "state")

    def invoke(self, *args, mode="normal"):
        workspace = str(self.workspace.resolve())
        return subprocess.run([sys.executable, str(TOOL), "--workspace", workspace, *args,
                               "--", sys.executable, str(self.fixture), workspace, str(self.state), mode],
                              text=True, capture_output=True, timeout=10)

    def test_session_load_reports_only_the_selected_workspace(self):
        completed = self.invoke("--session", "main")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        report = json.loads(completed.stdout)
        self.assertEqual(report["implementation"], "ACP v1 stdio")
        self.assertEqual(report["capabilities"], {"loadSession": True, "listSessions": True})
        self.assertEqual(report["sessions"], [{"sessionId": "main", "workspace": str(self.workspace.resolve())}])
        self.assertEqual(report["loadedSession"], {"sessionId": "main", "workspace": str(self.workspace.resolve())})

    def test_create_replays_the_empty_session_in_a_fresh_process(self):
        completed = self.invoke("--create")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        report = json.loads(completed.stdout)
        self.assertEqual(report["createdSession"], {"sessionId": "created-empty", "workspace": str(self.workspace.resolve())})
        self.assertEqual(report["replayValidated"], report["createdSession"])

    def test_load_works_when_the_optional_catalog_is_not_advertised(self):
        completed = self.invoke("--session", "main", mode="no-list")
        self.assertEqual(completed.returncode, 0, completed.stderr)
        report = json.loads(completed.stdout)
        self.assertNotIn("sessions", report)
        self.assertEqual(report["loadedSession"]["sessionId"], "main")

    def test_catalog_rejects_a_session_from_another_workspace_before_load(self):
        completed = self.invoke("--session", "other", mode="foreign-only")
        self.assertEqual(completed.returncode, 2)
        self.assertIn("not in the selected workspace catalog", completed.stderr)

    def test_requires_an_absolute_existing_workspace(self):
        completed = subprocess.run([sys.executable, str(TOOL), "--workspace", "relative", "--", sys.executable],
                                   text=True, capture_output=True, timeout=10)
        self.assertEqual(completed.returncode, 2)
        self.assertIn("existing absolute directory", completed.stderr)


if __name__ == "__main__":
    unittest.main()
