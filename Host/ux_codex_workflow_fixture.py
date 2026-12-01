import argparse
import asyncio
import json
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from ux_codex_fixture import MODELS, TOKEN, WORKSPACE


THREAD_ID = "workflow-fixture-chat"
THREAD = {"id": THREAD_ID, "cwd": WORKSPACE, "name": "Codex workflow fixture", "status": {"type": "idle"}}
SKILL_PATH = f"{WORKSPACE}/.agents/skills/release-check/SKILL.md"
NATIVE_TOOLS = [
    {"type": "skill", "name": "release-check", "path": SKILL_PATH},
    {"type": "mention", "name": "Issue Board", "path": "plugin://issue-board@team"},
]


def reply_item(identifier, text):
    return {"type": "agentMessage", "id": identifier, "text": text, "phase": "final_answer"}


class Fixture:
    def __init__(self):
        self.goal = None
        self.turn = None
        self.history = [
            {"id": f"recent-{index}", "status": "completed", "items": [
                reply_item(f"recent-reply-{index}", f"Recent fixture message {index}.")
            ]}
            for index in range(1, 7)
        ]
        self.settings = {"model": "gpt-6.2-sol", "effort": "xhigh", "serviceTier": "default"}
        self.mode = {"mode": "default"}
        self.next_turn = 0

    async def connect(self, socket):
        running = None

        async def send(obj):
            await socket.send(json.dumps(obj))

        async def notify(method, params):
            await send({"method": method, "params": {"threadId": THREAD_ID, **params}})

        async def usage(turn):
            await notify("thread/tokenUsage/updated", {"turnId": turn, "tokenUsage": {
                "last": {"totalTokens": 8_000}, "modelContextWindow": 32_000
            }})

        async def start_turn():
            self.next_turn += 1
            self.turn = {"id": f"workflow-turn-{self.next_turn}", "status": "inProgress", "items": []}
            self.history.append(self.turn)
            await notify("turn/started", {"turn": self.turn})
            return self.turn

        async def item(method, value):
            if method == "item/completed":
                self.turn["items"].append(value)
            await notify(method, {"turnId": self.turn["id"], "item": value})

        async def finish(status="completed"):
            turn = self.turn
            self.turn = None
            turn["status"] = status
            await notify("turn/completed", {"turn": turn})

        async def do_compaction():
            try:
                turn = await start_turn()
                compact = {"type": "contextCompaction", "id": f"{turn['id']}-compact"}
                await item("item/started", compact)
                await asyncio.sleep(2.5)
                await item("item/completed", compact)
                await finish()
            except ConnectionClosed:
                return

        async def do_plan_or_send(inputs, plan):
            try:
                turn = await start_turn()
                await item("item/completed", {"id": f"{turn['id']}-prompt", "type": "userMessage", "content": inputs})
                await usage(turn["id"])
                if plan:
                    plan_id = f"{turn['id']}-plan"
                    await item("item/started", {"type": "plan", "id": plan_id, "text": ""})
                    await notify("item/plan/delta", {"turnId": turn["id"], "itemId": plan_id, "delta": "1. Inspect the draft."})
                    await item("item/completed", {"type": "plan", "id": plan_id, "text":
                                                  "1. Inspect the draft.\n2. Check the tests.\n3. Confirm the scope."})
                else:
                    reply = ("The fixture received the skill and plugin selections." if inputs == NATIVE_TOOLS
                             else "The fixture completed your follow-up.")
                    await item("item/completed", reply_item(f"{turn['id']}-reply", reply))
                await finish()
            except ConnectionClosed:
                return

        async def do_review(target):
            try:
                await item("item/started", {"type": "enteredReviewMode", "id": self.turn["id"], "review": target})
                await asyncio.sleep(1)
                await item("item/completed", {"type": "exitedReviewMode", "id": self.turn["id"],
                                              "review": "No findings in these changes."})
                await finish()
            except ConnectionClosed:
                return

        try:
            async for message in socket:
                packet = json.loads(message)
                request = packet.get("id")
                method = packet.get("method")
                params = packet.get("params", {})
                if request is None:
                    continue
                if method == "initialize":
                    result = {"userAgent": "workflow-fixture"}
                elif method == "account/read":
                    result = {"account": {"type": "chatgpt", "email": "fixture@example.invalid", "planType": "plus"}}
                elif method == "account/rateLimits/read":
                    result = {"rateLimits": {
                        "limitId": "codex", "limitName": "Codex",
                        "primary": {"usedPercent": 32, "windowDurationMins": 300},
                        "secondary": {"usedPercent": 12, "windowDurationMins": 10080},
                    }}
                elif method == "thread/list":
                    result = {"data": [THREAD], "nextCursor": None}
                elif method == "thread/read":
                    result = {"thread": THREAD}
                elif method == "thread/resume":
                    result = {"thread": THREAD, "collaborationMode": self.mode, **self.settings}
                elif method == "thread/turns/list":
                    if params.get("cursor") == "earlier":
                        result = {"data": [{"id": "oldest-turn", "status": "completed", "items": [
                            reply_item("oldest-reply", "An earlier fixture message.")
                        ]}], "nextCursor": None}
                    else:
                        result = {"data": list(reversed(self.history)), "nextCursor": "earlier"}
                        await usage(self.history[-1]["id"])
                elif method == "skills/list" and params.get("cwds") == [WORKSPACE]:
                    result = {"data": [{"cwd": WORKSPACE, "errors": [], "skills": [
                        {"name": "release-check", "path": SKILL_PATH, "enabled": True,
                         "description": "Verify a release before sending.",
                         "interface": {"displayName": "Release Check"}},
                        {"name": "disabled-skill", "path": f"{WORKSPACE}/disabled/SKILL.md", "enabled": False},
                    ]}]}
                elif method == "plugin/installed" and params.get("cwds") == [WORKSPACE]:
                    result = {"marketplaces": [{"name": "team", "plugins": [
                        {"id": "issue-board@team", "name": "issue-board", "installed": True, "enabled": True,
                         "availability": "AVAILABLE", "interface": {"displayName": "Issue Board"}},
                        {"id": "catalog-only@team", "name": "Catalog Only", "installed": False, "enabled": True},
                    ]}]}
                elif method == "model/list":
                    result = {"data": MODELS}
                elif method == "collaborationMode/list":
                    result = {"data": [
                        {"name": "Default", "mode": "default", "model": None, "reasoning_effort": None},
                        {"name": "Plan", "mode": "plan", "model": None, "reasoning_effort": "xhigh"},
                    ]}
                elif method == "thread/settings/update" and params.get("collaborationMode", {}).get("mode") in ("plan", "default"):
                    self.mode = params["collaborationMode"]
                    await notify("thread/settings/updated", {"threadSettings": {"collaborationMode": self.mode, **self.settings}})
                    result = {}
                elif method == "thread/goal/get":
                    result = {"goal": self.goal}
                elif method == "thread/goal/set" and params.get("origin") == "user":
                    objective = params.get("objective", (self.goal or {}).get("objective"))
                    self.goal = {"threadId": THREAD_ID, "objective": objective, "status": params["status"],
                                 "tokensUsed": 180, "timeUsedSeconds": 90}
                    await notify("thread/goal/updated", {"goal": self.goal})
                    result = {"goal": self.goal}
                elif method == "thread/goal/clear" and params.get("origin") == "user":
                    self.goal = None
                    await notify("thread/goal/cleared", {})
                    result = {"cleared": True}
                elif method == "review/start" and self.turn is None and params.get("delivery") == "inline":
                    target = params["target"]
                    name = target.get("branch", "uncommitted changes")
                    turn = await start_turn()
                    running = asyncio.create_task(do_review(name))
                    result = {"reviewThreadId": THREAD_ID, "turn": turn}
                elif method == "thread/compact/start" and self.turn is None:
                    running = asyncio.create_task(do_compaction())
                    result = {}
                elif method == "turn/start" and self.turn is None:
                    plan = params.get("collaborationMode", {}).get("mode") == "plan"
                    running = asyncio.create_task(do_plan_or_send(params["input"], plan))
                    result = {"turn": {"id": f"workflow-turn-{self.next_turn + 1}"}}
                elif method == "turn/interrupt" and self.turn and params.get("turnId") == self.turn["id"]:
                    if running:
                        running.cancel()
                    await finish("interrupted")
                    result = {}
                else:
                    await send({"id": request, "error": {"code": -32601, "message": "Unsupported fixture request"}})
                    continue
                await send({"id": request, "result": result})
        except ConnectionClosed:
            pass
        finally:
            if running is not None:
                running.cancel()


async def run(port_file):
    def authenticate(connection, request):
        if request.headers.get("Authorization") != f"Bearer {TOKEN}":
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Fixture credential required.\n")

    fixture = Fixture()
    async with serve(fixture.connect, "127.0.0.1", 0, process_request=authenticate) as service:
        port_file.write_text(str(service.sockets[0].getsockname()[1]), encoding="utf-8")
        await service.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Loopback App Server fixture for Codex chat workflow UI tests.")
    parser.add_argument("--port-file", required=True, type=Path)
    args = parser.parse_args()
    asyncio.run(run(args.port_file))
