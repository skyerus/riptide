import argparse
import asyncio
import base64
from functools import partial
import json
import ssl
import time
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed


WORKSPACE = "/riptide-ux-fixture"
CHAT = "busy-fixture-thread"
TURN = "busy-fixture-turn"
TOKEN = "fixture-" + "x" * 40
PINNED_SECTION = "01984de2-8f74-7c91-a3b2-5c5e937cf318"
SEARCH_TEXT = "The mangrove budget belongs to the November plan."

MODELS = [
    {"model": "gpt-6.2-sol", "displayName": "GPT-6.2 Sol", "defaultReasoningEffort": "xhigh",
     "supportedReasoningEfforts": [{"reasoningEffort": value} for value in ("medium", "high", "xhigh", "ultra")],
     "serviceTiers": [{"id": "priority", "name": "Fast"}]},
    {"model": "gpt-6.2-astra", "displayName": "GPT-6.2 Astra", "defaultReasoningEffort": "medium",
     "supportedReasoningEfforts": [{"reasoningEffort": value} for value in ("medium", "high")]},
]


REVIEW_SOURCE = """// Greeting used by the workspace onboarding flow.

import Foundation
let greeting = "Hello, and welcome to the release preview of our workspace tools."

func personalizedGreeting(for name: String) -> String {
    return greeting + " " + name
}
"""

REVIEW_HISTORY = {
    "id": "fixture-review-turn", "status": "completed", "items": [
        {"id": "fixture-review-request", "type": "userMessage",
         "content": [{"type": "text", "text": "Update the welcome message."}]},
        {"id": "fixture-review-changes", "type": "fileChange", "status": "completed", "changes": [
            {"path": "Sources/Welcome.swift", "kind": {"type": "update", "move_path": "Sources/Greeting.swift"},
             "diff": '@@ -3,2 +3,2 @@\n import Foundation\n-let greeting = "Welcome"\n'
                     '+let greeting = "Hello, and welcome to the release preview of our workspace tools."\n'},
            {"path": "README.md", "kind": {"type": "update"},
             "diff": "@@ -1 +1 @@\n-Release draft\n+Release preview\n"},
            {"path": "Sources/Legacy.swift", "kind": {"type": "delete"}, "diff": "let legacyGreeting = true\n"},
        ]},
        {"id": "fixture-review-result", "type": "agentMessage", "phase": "final_answer",
         "text": "Updated the welcome message and release notes."},
    ],
}


class ChatManagementFixture:
    def __init__(self):
        self.threads = {
            CHAT: self.thread(CHAT, "Fixture planning"),
            "fixture-side-thread": self.thread("fixture-side-thread", "Fixture side chat"),
        }
        self.archived = {"fixture-archived-thread"}
        self.threads["fixture-archived-thread"] = self.thread("fixture-archived-thread", "Older fixture notes")
        self.pinned = []
        self.forks = 0

    @staticmethod
    def thread(id, name, attached_to=None):
        return {"id": id, "name": name, "cwd": WORKSPACE, "status": {"type": "idle"},
                "attachedToThreadId": attached_to, "historyMode": "paginated"}

    def dispatch(self, method, params, settings):
        id = params.get("threadId")
        if method in ("thread/list", "thread/search"):
            rows = [row for key, row in self.threads.items()
                    if (key in self.archived) == params.get("archived", False)
                    and row["attachedToThreadId"] == params.get("attachedToThreadId")]
            if params.get("sectionId") == PINNED_SECTION:
                rows = [self.threads[key] for key in self.pinned if key not in self.archived]
            if method == "thread/search":
                term = params["searchTerm"].casefold()
                rows = [
                    {"thread": row, "snippet": SEARCH_TEXT if row["id"] == "fixture-side-thread" else ""}
                    for row in rows if term in row["name"].casefold()
                    or row["id"] == "fixture-side-thread" and term in SEARCH_TEXT.casefold()
                ]
            return {"data": rows, "nextCursor": None}
        if method == "threadSection/list":
            return {"data": [{"id": PINNED_SECTION, "name": "Pinned", "appearance": None}], "nextCursor": None}
        if id not in self.threads:
            return None
        thread = self.threads[id]
        if method == "thread/read" or method == "thread/resume" and id not in self.archived:
            return {"thread": thread, **settings}
        if method == "thread/turns/list":
            text = SEARCH_TEXT if id.startswith(("fixture-side", "fixture-fork")) else "Planning is ready."
            return {"data": [{"id": "management-turn", "status": "completed", "items": [
                {"id": "management-reply", "type": "agentMessage", "phase": "final_answer", "text": text},
            ]}], "nextCursor": None}
        if method == "thread/name/set":
            thread["name"] = params["name"]
            return {}
        if method == "thread/fork":
            self.forks += 1
            attached_to = id if params.get("attachToSource") else None
            prefix = "Linked to" if attached_to else "Fork of"
            fork = self.thread(f"fixture-fork-{self.forks}", f"{prefix} {thread['name']}", attached_to)
            self.threads[fork["id"]] = fork
            return {"thread": fork, **settings}
        if method == "thread/archive":
            self.archived.add(id)
            return {}
        if method == "thread/unarchive":
            self.archived.discard(id)
            return {"thread": thread}
        if method == "thread/section/move":
            if id in self.pinned:
                self.pinned.remove(id)
            if params.get("sectionId") == PINNED_SECTION:
                self.pinned.append(id)
            return {}
        return None


async def fixture(socket, live=False, watch_progress=False, compaction=False, voice=False, side_chats=False, management=None, review=False, approval_parity=False):
    async def send(body):
        await socket.send(json.dumps(body))

    async def notify(method, params):
        await send({"method": method, "params": {"threadId": CHAT, **params}})

    async def notify_usage():
        await notify("thread/tokenUsage/updated", {"turnId": turn_id, "tokenUsage": {
            "last": {"totalTokens": 8_000}, "modelContextWindow": 32_000,
        }})

    files = {}

    async def user_message(inputs, message_id):
        await notify("item/completed", {"turnId": turn_id, "item": {
            "id": message_id, "type": "userMessage", "content": inputs,
        }})

    async def conclude(text):
        nonlocal started
        await notify("item/completed", {"turnId": turn_id, "item": {
            "id": "fixture-reply", "type": "agentMessage", "phase": "final_answer", "text": text,
        }})
        started = False
        await notify("turn/completed", {"turn": {"id": turn_id, "status": "completed"}})

    async def send_approval(request_id, method, details):
        await send({"id": request_id, "method": method, "params": {
            "threadId": CHAT, "turnId": turn_id, **details,
        }})

    async def continue_turn(needs_approval):
        try:
            await asyncio.sleep(6)
            if approval_parity:
                await send_approval("fixture-network", "item/commandExecution/requestApproval", {
                    "itemId": "fixture-network-item", "kind": "command",
                    "networkApprovalContext": {"host": "packages.example.test", "protocol": "https"},
                    "reason": "Fetch the read-only project index.",
                    "availableDecisions": ["accept", "acceptForSession", "decline", "cancel"],
                })
            elif needs_approval:
                await send({"id": "fixture-approval", "method": "item/commandExecution/requestApproval", "params": {
                    "threadId": CHAT, "turnId": turn_id, "itemId": "fixture-tool", "command": "echo fixture",
                    "availableDecisions": ["accept", "decline"],
                }})
            else:
                await conclude("I reviewed the draft and posted the changes." if voice
                               else "A reply finished in the other workspace.")
        except ConnectionClosed:
            return

    async def show_live_feedback():
        try:
            await asyncio.sleep(3)
            await notify("item/completed", {"turnId": turn_id, "item": {
                "id": "fixture-note", "type": "agentMessage", "phase": "commentary", "text": "Checking the current changes.",
            }})
            await asyncio.sleep(6)
            steps = [{"step": "Inspect the fixture workspace", "status": "inProgress"},
                     {"step": "Summarize the changes", "status": "pending"}]
            await notify("turn/plan/updated", {"turnId": turn_id, "plan": steps})
            command = {"id": "fixture-tool", "type": "commandExecution", "command": "git status --short"}
            await notify("item/started", {"turnId": turn_id, "item": command})
            await notify("item/commandExecution/outputDelta", {
                "turnId": turn_id, "itemId": command["id"], "delta": "Fixture output is ready.",
            })
            await notify("turn/diff/updated", {"turnId": turn_id, "diff": "--- a/demo.txt\n+++ b/demo.txt\n@@ -1 +1 @@\n-old\n+new\n"})
            await asyncio.sleep(12)
            await notify("item/completed", {"turnId": turn_id, "item": {**command, "status": "completed", "exitCode": 0}})
            await notify("turn/plan/updated", {"turnId": turn_id, "plan": [{**step, "status": "completed"} for step in steps]})
            await conclude("The fixture turn is complete.")
        except ConnectionClosed:
            return

    async def compact_context():
        try:
            await asyncio.sleep(1)
            started_at = int(time.time() * 1000)
            item = {"id": "fixture-live-compaction", "type": "contextCompaction", "startedAtMs": started_at}
            await notify("item/started", {"turnId": turn_id, "item": item})
            await asyncio.sleep(7)
            await notify("item/completed", {"turnId": turn_id, "item": {**item, "completedAtMs": started_at + 7000}})
            await conclude("The release draft is ready.")
        except ConnectionClosed:
            return

    thread = {"id": CHAT, "name": "Release draft review" if voice else "Busy Codex fixture", "cwd": WORKSPACE,
              "status": {"type": "active" if live else "idle"}}
    side_thread = {**thread, "id": "fixture-side-thread", "name": "Fixture side chat", "status": {"type": "idle"}}
    thread_settings = {"model": "gpt-6.2-sol", "effort": "xhigh", "serviceTier": None}
    approval = None
    started = live
    turn_number = 1 if live else 0
    steering_number = 0
    turn_id = f"{TURN}-1" if live else None
    try:
        async for raw in socket:
            packet = json.loads(raw)
            method, request = packet.get("method"), packet.get("id")
            params = packet.get("params", {})
            if method == "initialized":
                continue
            if approval_parity and method is None and request == "fixture-network" and started:
                decision = packet.get("result", {}).get("decision")
                if decision in ("decline", "cancel", "accept"):
                    await notify("serverRequest/resolved", {"requestId": request})
                    await conclude(f"Fixture received network decision: {decision}.")
                    continue
                if decision != "acceptForSession":
                    continue
                await notify("serverRequest/resolved", {"requestId": request})
                await send_approval("fixture-files", "item/fileChange/requestApproval", {
                    "itemId": "fixture-file-edit", "reason": "Update the release notes.",
                })
                await notify("item/started", {"turnId": turn_id, "item": {
                    "id": "fixture-file-edit", "type": "fileChange", "status": "inProgress",
                    "changes": [{
                        "path": "/riptide-ux-fixture/release-notes.md", "kind": {"type": "update", "move_path": None},
                        "diff": "@@ -1 +1 @@\n-Draft release notes\n+Reviewed release notes\n",
                    }],
                }})
                continue
            if approval_parity and method is None and request == "fixture-files" and started:
                if packet.get("result", {}).get("decision") != "cancel":
                    continue
                await notify("serverRequest/resolved", {"requestId": request})
                await send_approval("fixture-mcp-tool", "mcpServer/elicitation/request", {
                    "serverName": "fixture_drafts",
                    "mode": "form",
                    "message": "Export the reviewed release notes.",
                    "requestedSchema": {"type": "object", "properties": {}},
                    "_meta": {
                        "codex_approval_kind": "mcp_tool_call", "tool_name": "export_draft",
                        "connector_name": "Release Drafts", "tool_params": {"title": "November notes"},
                        "persist": ["session", "always"],
                    },
                })
                continue
            if approval_parity and method is None and request == "fixture-mcp-tool" and started:
                if packet.get("result") != {"action": "accept", "content": None, "_meta": {"persist": "session"}}:
                    continue
                await notify("serverRequest/resolved", {"requestId": request})
                await send_approval("fixture-permissions", "item/permissions/requestApproval", {
                    "itemId": "fixture-grant-item", "environmentId": "fixture-host", "cwd": WORKSPACE,
                    "reason": "Read the reference notes and write the reviewed export.",
                    "permissions": {"fileSystem": {"read": [f"{WORKSPACE}/reference"], "write": [f"{WORKSPACE}/drafts"]}},
                })
                continue
            if approval_parity and method is None and request == "fixture-permissions" and started:
                if packet.get("result") != {
                    "permissions": {"fileSystem": {"read": [f"{WORKSPACE}/reference"], "write": [f"{WORKSPACE}/drafts"]}},
                    "scope": "turn",
                }:
                    continue
                await notify("serverRequest/resolved", {"requestId": request})
                await conclude("Fixture received the scoped tool and permission grants.")
                continue
            if method is None and request == "fixture-approval" and started:
                if packet.get("result", {}).get("decision") != "decline":
                    continue
                await notify("serverRequest/resolved", {"requestId": request})
                await conclude("This reply survived switching workspaces.")
                continue
            if method == "initialize":
                if not params.get("capabilities", {}).get("experimentalApi"):
                    live = True
                    started = True
                    turn_number = 1
                    turn_id = f"{TURN}-1"
                    thread["status"] = {"type": "active"}
                result = {"codexHome": "/riptide-ux-fixture/codex-home"}
            elif method == "fs/createDirectory":
                result = {}
            elif method == "fs/writeFile":
                files[params["path"]] = params["dataBase64"]
                result = {}
            elif method == "fs/readFile" and params.get("path") in files:
                result = {"dataBase64": files[params["path"]]}
            elif review and method == "command/exec":
                command = params.get("command", [])
                if (len(command) != 9 or command[:5] != ["/usr/bin/env", "python3", "-I", "-S", "-c"]
                        or command[6:] != [WORKSPACE, "Sources/Greeting.swift", "98304"]
                        or params.get("cwd") != WORKSPACE or params.get("timeoutMs") != 5000
                        or params.get("outputBytesCap") != 131328 or "sandboxPolicy" in params):
                    await send({"id": request, "error": {"code": -32602, "message": "Unexpected source read."}})
                    continue
                result = {"exitCode": 0, "stdout": base64.b64encode(REVIEW_SOURCE.encode()).decode(), "stderr": ""}
            elif method == "account/read":
                result = {"account": {"type": "chatgpt"}, "workspaceRouting": {"chatgptAccountId": "fixture-identity"}}
            elif voice and method == "thread/realtime/listVoices":
                result = {"voices": {"v1": ["arbor", "cove"], "v3": ["cove", "juniper", "spruce"]}}
            elif voice and method == "thread/realtime/start" and params.get("threadId") == CHAT:
                if params.get("voice") != "juniper" or "flushTranscriptTailOnSessionEnd" in params:
                    await send({"id": request, "error": {"code": -32602, "message": "Expected the selected voice with standard hangup routing."}})
                    continue
                await notify("thread/realtime/started", {"realtimeSessionId": "fixture-voice", "version": "v3"})
                await notify("thread/realtime/sdp", {"sdp": "v=0 fixture answer"})
                await notify("thread/realtime/transcript/delta", {"role": "user", "delta": "Check the draft"})
                result = {}
            elif voice and method == "thread/realtime/stop" and params.get("threadId") == CHAT:
                for role, text in (("user", "Check the draft."), ("assistant", "I’ll check it and reply here.")):
                    await notify("thread/realtime/item/completed", {"item": {
                        "id": f"fixture-speech-{role}", "type": "transcriptSegment",
                        "realtimeSessionId": "fixture-voice", "role": role, "text": text,
                    }})
                await notify("thread/realtime/closed", {"reason": "requested"})
                if started:
                    approval = asyncio.create_task(continue_turn(False))
                result = {}
            elif management is not None and method in {
                "thread/list", "thread/search", "threadSection/list", "thread/read", "thread/resume", "thread/turns/list",
                "thread/name/set", "thread/fork", "thread/archive", "thread/unarchive", "thread/section/move",
            }:
                result = management.dispatch(method, params, thread_settings)
                if result is None:
                    await send({"id": request, "error": {"code": -32602, "message": "Fixture chat is unavailable."}})
                    continue
            elif method == "thread/list":
                data = [] if params.get("archived") else [thread, side_thread] if side_chats else [thread]
                result = {"data": data}
            elif method == "thread/start":
                result = {"thread": {**thread, "id": "new-fixture-thread", "name": "New Codex fixture"}, **thread_settings}
            elif method == "thread/read":
                current = side_thread if side_chats and params.get("threadId") == side_thread["id"] else thread
                if review:
                    current = {**current, "environments": [{"environmentId": "local", "cwd": WORKSPACE}]}
                result = {"thread": current}
            elif method == "thread/resume":
                result = {"thread": side_thread if side_chats and params.get("threadId") == side_thread["id"] else thread,
                          **thread_settings}
            elif method == "model/list":
                result = {"data": MODELS}
            elif method == "thread/settings/update":
                params = packet.get("params", {})
                options = {key: value for key, value in params.items() if key != "threadId"}
                model = next((row for row in MODELS if row["model"] == options.get("model", thread_settings["model"])), None)
                if (params.get("threadId") != CHAT or not model or options.keys() - thread_settings.keys() or
                        "effort" in options and {"reasoningEffort": options["effort"]} not in model["supportedReasoningEfforts"] or
                        "serviceTier" in options and options["serviceTier"] not in ("priority", "default")):
                    await send({"id": request, "error": {"code": -32602, "message": "Invalid fixture settings."}})
                    continue
                thread_settings.update(options)
                await notify("thread/settings/updated", {"threadSettings": thread_settings})
                result = {}
            elif method == "thread/turns/list":
                history = [{"id": turn_id, "status": "inProgress", "items": [{
                    "id": "fixture-original", "type": "userMessage",
                    "content": [{"type": "text", "text": "Review the release draft"}],
                }]}] if live else []
                if compaction:
                    history.append({"id": "fixture-earlier-turn", "status": "completed", "items": [
                        {"id": "fixture-earlier-compaction", "type": "contextCompaction",
                         "startedAtMs": 1000, "completedAtMs": 25000},
                        {"id": "fixture-earlier-reply", "type": "agentMessage", "phase": "final_answer",
                         "text": "I finished reviewing the draft."},
                    ]})
                if review:
                    history.append(REVIEW_HISTORY)
                result = {"data": history}
                if live:
                    await notify_usage()
                    if (compaction or watch_progress) and params.get("limit") in (3, 30) and approval is None:
                        approval = asyncio.create_task(compact_context() if compaction else show_live_feedback())
            elif method == "turn/start" and not started:
                started = True
                turn_number += 1
                turn_id = f"{TURN}-{turn_number}"
                result = {"turn": {"id": turn_id}}
                inputs = params.get("input", [])
                await notify("turn/started", {"turn": {"id": turn_id}})
                await notify_usage()
                await user_message(inputs, "fixture-user-message")
                feedback = any("show live feedback" in item.get("text", "") for item in inputs)
                needs_approval = not any("finish without approval" in item.get("text", "") for item in inputs)
                if review:
                    draft = " ".join(item.get("text", "") for item in inputs)
                    reference = "Could you check the full greeting?" in draft
                    expected = (('File reference: "Sources/Greeting.swift"', "Could you check the full greeting?")
                                if reference else ('"Sources/Greeting.swift" (new line 4)', "Restore the shorter greeting.",
                                                   "Please keep the heading."))
                    confirmed = params.get("threadId") == CHAT and all(text in draft for text in expected)
                    reply = "Source reference received in this chat." if reference else "Review received in this chat."
                    await conclude(reply if confirmed else "Unexpected review message.")
                elif compaction:
                    approval = asyncio.create_task(compact_context())
                elif not voice:
                    approval = asyncio.create_task(show_live_feedback() if feedback else continue_turn(needs_approval))
            elif method == "turn/steer" and started and params.get("expectedTurnId") == turn_id:
                steering_number += 1
                await user_message(params.get("input", []), f"fixture-steer-{steering_number}")
                result = {"turnId": turn_id}
            else:
                await send({"id": request, "error": {"code": -32601, "message": "Not available in the UX fixture."}})
                continue
            await send({"id": request, "result": result})
    except ConnectionClosed:
        pass
    finally:
        if approval is not None:
            approval.cancel()


async def run(port_file, tls=None, live=False, watch_progress=False, compaction=False, voice=False, side_chats=False,
              chat_management=False, review=False, approval_parity=False):
    def authenticate(connection, request):
        if request.headers.get("Authorization") != f"Bearer {TOKEN}":
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Fixture credential required.\n")

    handler = partial(fixture, live=live, watch_progress=watch_progress, compaction=compaction, voice=voice,
                      side_chats=side_chats, management=ChatManagementFixture() if chat_management else None, review=review,
                      approval_parity=approval_parity)
    async with serve(handler, "127.0.0.1", 0, process_request=authenticate, ssl=tls) as service:
        port_file.write_text(str(service.sockets[0].getsockname()[1]), encoding="utf-8")
        await service.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Loopback-only App Server fixture for Riptide UI tests.")
    parser.add_argument("--port-file", required=True, type=Path)
    parser.add_argument("--tls-cert", type=Path)
    parser.add_argument("--tls-key", type=Path)
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--watch-progress", action="store_true")
    parser.add_argument("--compaction", action="store_true")
    parser.add_argument("--voice", action="store_true")
    parser.add_argument("--side-chats", action="store_true")
    parser.add_argument("--chat-management", action="store_true")
    parser.add_argument("--review", action="store_true")
    parser.add_argument("--approval-parity", action="store_true")
    args = parser.parse_args()
    if bool(args.tls_cert) != bool(args.tls_key):
        parser.error("--tls-cert and --tls-key must be used together")
    tls = None
    if args.tls_cert:
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(args.tls_cert, args.tls_key)
    asyncio.run(run(args.port_file, tls, args.live, args.watch_progress, args.compaction, args.voice, args.side_chats,
                    args.chat_management, args.review, args.approval_parity))
