"""Loopback fixture for the iPhone Codex project flow."""
import argparse
import asyncio
from http import HTTPStatus
import json
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed


TOKEN = "projects-fixture-" + "x" * 32
MODELS = [{
    "model": "gpt-6.2-sol", "displayName": "GPT-6.2 Sol", "defaultReasoningEffort": "medium",
    "supportedReasoningEfforts": [{"reasoningEffort": "medium"}],
}]


class ProjectsFixture:
    def __init__(self, writer_lock=False):
        self.projects = {
            "studio": self.project("studio", "Studio", "/fixtures/studio"),
            "research": self.project("research", "Research", "/fixtures/research"),
        }
        self.projects["studio"]["roots"].append({"path": "/fixtures/studio/docs"})
        self.worktrees = set()
        self.archived = set()
        self.chats = {
            "studio-main": self.chat("studio-main", "Studio briefing", "studio", "/fixtures/studio"),
            "studio-legacy": self.chat("studio-legacy", "Earlier studio notes", None, "/fixtures/studio/docs"),
            "research-main": self.chat("research-main", "Research briefing", "research", "/fixtures/research"),
            "research-shared-folder": self.chat("research-shared-folder", "Assigned research notes", "research", "/fixtures/studio"),
            "unassigned-other": self.chat("unassigned-other", "Unassigned notes", None, "/fixtures/other"),
            "studio-checklist": self.chat("studio-checklist", "Retired checklist", "studio", "/fixtures/studio"),
        }
        self.writer_lock = writer_lock

    @staticmethod
    def project(identifier, name, folder):
        return {"id": identifier, "name": name, "roots": [{"path": folder}],
                "metadata": {}, "createdAt": 1, "updatedAt": 1, "recencyAt": None}

    @staticmethod
    def chat(identifier, name, project_id, cwd):
        return {"id": identifier, "name": name, "projectId": project_id,
                "cwd": cwd, "status": {"type": "idle"}}

    def turn_page(self, params):
        chat = self.chats[params["threadId"]]
        if chat["id"] == "studio-legacy":
            reply = "Reply from the earlier studio chat."
        else:
            reply = f"Reply from {self.projects[chat['projectId']]['name']}."
        cursor = None
        turn_id = "briefing"
        if chat["id"] == "studio-main":
            if params.get("cursor") == "earlier":
                reply, turn_id = "The earlier Studio reply.", "earlier-briefing"
            else:
                cursor = "earlier"
        return {"data": [] if chat["id"].endswith("-new") else [{
            "id": turn_id, "status": "completed",
            "items": [{"id": turn_id + "-reply", "type": "agentMessage", "phase": "final_answer", "text": reply}],
        }], "nextCursor": cursor}

    def dispatch(self, method, params):
        if method == "initialize":
            assert params["capabilities"]["experimentalApi"]
            return {"codexHome": "/fixtures/codex-home"}
        if method == "account/read":
            return {"account": {"type": "chatgpt"}, "workspaceRouting": {"chatgptAccountId": "projects-fixture"}}
        if method == "configRequirements/read":
            return {"requirements": {"allowedApprovalPolicies": ["untrusted", "on-request"]}}
        if method == "project/list":
            assert params["sortKey"] == "position"
            return {"data": list(self.projects.values()), "nextCursor": None}
        if method == "project/read":
            return {"project": self.projects[params["projectId"]]}
        if method == "project/create":
            assert params["idempotencyKey"]
            project = self.project("fieldwork", params["name"], params["roots"][0]["path"])
            self.projects[project["id"]] = project
            return {"project": project}
        if method == "project/update":
            project = self.projects[params["projectId"]]
            project["name"] = params["name"]
            return {"project": project}
        if method == "project/delete":
            project_id = params["projectId"]
            del self.projects[project_id]
            for chat in self.chats.values():
                if chat["projectId"] == project_id:
                    chat["projectId"] = None
            return {}
        if method == "fs/getMetadata":
            return {"isDirectory": params["path"] in ("/fixtures", "/fixtures/fieldwork"),
                    "isSymlink": False, "isFile": False}
        if method == "fs/readDirectory":
            return {"entries": [{"fileName": "fieldwork", "isDirectory": True, "isFile": False}]
                    if params["path"] == "/fixtures" else []}
        if method == "command/exec":
            assert "sandboxPolicy" not in params and "permissionProfile" not in params
            args = params["command"]
            cwd = params["cwd"]
            assert args[0] == "git" and "core.hooksPath=/dev/null" in args
            stdout = ""
            commit = "a" * 40
            if "--show-prefix" in args:
                stdout = "docs/\n" if cwd.endswith("/docs") else "\n"
            elif "for-each-ref" in args:
                stdout = f"refs/heads/main\0\0{commit}\nrefs/heads/release\0\0{commit}\n"
            elif "--porcelain" in args:
                stdout = f"worktree /fixtures/studio\0HEAD {commit}\0branch refs/heads/main\0\0"
                stdout += "".join(f"worktree {path}\0HEAD {commit}\0detached\0\0" for path in self.worktrees)
            elif "--end-of-options" in args:
                assert args[-1] == "refs/heads/release^{commit}"
                stdout = f"{commit}\n"
            elif "cat-file" in args:
                stdout = "tree\n"
            elif "--no-checkout" in args:
                assert args[-2].startswith("/fixtures/codex-home/worktrees/riptide-")
                if cwd.endswith("/docs"):
                    return {"exitCode": 128, "stdout": "", "stderr": "Operation not permitted"}
                self.worktrees.add(args[-2])
            elif "--get-regexp" in args:
                return {"exitCode": 1, "stdout": "", "stderr": ""}
            elif "reset" in args:
                assert cwd in self.worktrees
            else:
                raise LookupError(args[-1])
            return {"exitCode": 0, "stdout": stdout, "stderr": ""}
        if method == "thread/list":
            assert params["currentAccountOnly"]
            directories = params.get("cwd")
            if isinstance(directories, str):
                directories = [directories]
            return {"data": [
                chat for chat in self.chats.values()
                if ("projectId" not in params or chat["projectId"] == params["projectId"])
                and (directories is None or chat["cwd"] in directories)
                and ((chat["id"] in self.archived) == params.get("archived", False))
            ], "nextCursor": None}
        if method == "thread/search":
            assert params["currentAccountOnly"]
            query = params["searchTerm"].lower()
            return {"data": [
                {"thread": chat} for chat in self.chats.values()
                if query in chat["name"].lower()
                and ((chat["id"] in self.archived) == params.get("archived", False))
            ], "nextCursor": None}
        if method == "thread/archive":
            self.archived.add(self.chats[params["threadId"]]["id"])
            return {}
        if method in ("thread/read", "thread/resume"):
            result = {"thread": self.chats[params["threadId"]], "model": "gpt-6.2-sol", "effort": "medium"}
            if method == "thread/resume" and params.get("initialTurnsPage"):
                result["initialTurnsPage"] = self.turn_page(params)
            return result
        if method == "thread/start":
            project = self.projects[params["projectId"]]
            assert params["cwd"] in [root["path"] for root in project["roots"]] or params["cwd"] in self.worktrees
            assert params["ephemeral"] is False
            identifier = f"{project['id']}-new"
            chat = self.chat(identifier, "New chat", project["id"], params["cwd"])
            self.chats[identifier] = chat
            return {"thread": chat, "model": "gpt-6.2-sol", "effort": "medium",
                    "approvalPolicy": params.get("approvalPolicy", "on-request")}
        if method == "thread/turns/list":
            return self.turn_page(params)
        if method == "model/list":
            return {"data": MODELS, "nextCursor": None}
        raise LookupError(method)

    async def connection(self, socket):
        delayed_resume = None

        async def reject_resume(request_id):
            await asyncio.sleep(4)
            self.writer_lock = False
            await socket.send(json.dumps({"id": request_id, "error": {
                "code": -32600, "message": "thread studio-main already has an active writer",
            }}))

        try:
            async for raw in socket:
                packet = json.loads(raw)
                if packet.get("method") == "initialized":
                    await socket.send(json.dumps({
                        "method": "account/updated",
                        "params": {"authMode": "chatgpt", "planType": "plus", "reason": "workspaceRoutingReady"},
                    }))
                if "id" not in packet:
                    continue
                if (self.writer_lock and packet["method"] == "thread/resume"
                        and packet.get("params", {}).get("threadId") == "studio-main"):
                    delayed_resume = asyncio.create_task(reject_resume(packet["id"]))
                    continue
                try:
                    reply = {"result": self.dispatch(packet["method"], packet.get("params", {}))}
                except (AssertionError, KeyError, LookupError) as error:
                    reply = {"error": {"code": -32602, "message": f"Unsupported fixture request: {error}"}}
                await socket.send(json.dumps({"id": packet["id"], **reply}))
        except ConnectionClosed:
            pass
        finally:
            if delayed_resume:
                delayed_resume.cancel()
                await asyncio.gather(delayed_resume, return_exceptions=True)


def authenticate(connection, request):
    if request.headers.get("Authorization") != f"Bearer {TOKEN}":
        return connection.respond(HTTPStatus.UNAUTHORIZED, "Invalid fixture token\n")
    return None


async def run(port_file, writer_lock):
    fixture = ProjectsFixture(writer_lock)
    async with serve(fixture.connection, "127.0.0.1", 0, process_request=authenticate) as server:
        port_file.write_text(str(server.sockets[0].getsockname()[1]))
        await server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port-file", required=True, type=Path)
    parser.add_argument("--writer-lock", action="store_true")
    args = parser.parse_args()
    asyncio.run(run(args.port_file, args.writer_lock))
