import argparse
import asyncio
import json
from http import HTTPStatus
from pathlib import Path

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from ux_codex_fixture import MODELS, TOKEN, WORKSPACE


SOURCE_ID = "prompt-edit-source"
FORK_ID = "prompt-edit-fork"
LATEST_ID = "original-prompt-turn"
ORIGINAL_PROMPT = "Draft a short release note."
SETTINGS = {"model": "gpt-6.2-sol", "effort": "xhigh", "serviceTier": "default"}


def thread(identifier, name, **fields):
    return {"id": identifier, "name": name, "cwd": WORKSPACE, "historyMode": "paginated",
            "status": {"type": "idle"}, **fields}


def message(identifier, text):
    return {"id": identifier, "type": "userMessage", "content": [{"type": "text", "text": text}]}


def reply(identifier, text):
    return {"id": identifier, "type": "agentMessage", "text": text, "phase": "final_answer"}


async def run(port_file):
    threads = {SOURCE_ID: thread(SOURCE_ID, "Release notes fixture")}
    history = {SOURCE_ID: [
        {"id": "retained-turn", "status": "completed", "items": [
            message("retained-prompt", "List the release goals."),
            reply("retained-reply", "The release improves draft review."),
        ]},
        {"id": LATEST_ID, "status": "completed", "items": [
            message("original-prompt", ORIGINAL_PROMPT),
            reply("original-reply", "Here is the original release note."),
        ]},
    ]}

    def authenticate(connection, request):
        if request.headers.get("Authorization") != f"Bearer {TOKEN}":
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Fixture credential required.\n")

    async def connect(socket):
        async def send(packet):
            await socket.send(json.dumps(packet))

        try:
            async for raw in socket:
                packet = json.loads(raw)
                request = packet.get("id")
                if request is None:
                    continue
                method = packet.get("method")
                params = packet.get("params", {})
                identifier = params.get("threadId")
                finished = None
                if method == "initialize":
                    result = {"userAgent": "prompt-edit-fixture"}
                elif method == "account/read":
                    result = {"account": {"type": "chatgpt", "email": "fixture@example.invalid", "planType": "plus"}}
                elif method == "model/list":
                    result = {"data": MODELS}
                elif method == "thread/list":
                    active = [] if params.get("archived") else list(threads.values())
                    result = {"data": active, "nextCursor": None}
                elif method in ("thread/read", "thread/resume") and identifier in threads:
                    result = {"thread": threads[identifier], **SETTINGS}
                elif method == "thread/turns/list" and identifier in history:
                    result = {"data": list(reversed(history[identifier]))[:params["limit"]], "nextCursor": None}
                elif (method == "thread/fork" and identifier == SOURCE_ID and FORK_ID not in threads
                      and params.get("beforeTurnId") == LATEST_ID and params.get("deferGoalContinuation")
                      and params.get("excludeTurns") and not params.get("ephemeral")):
                    threads[FORK_ID] = thread(FORK_ID, "Release note revision", forkedFromId=SOURCE_ID)
                    history[FORK_ID] = history[SOURCE_ID][:-1]
                    result = {"thread": threads[FORK_ID], **SETTINGS}
                elif method == "turn/start" and identifier == FORK_ID and len(history[FORK_ID]) == 1:
                    inputs = params["input"]
                    prompt = {"id": "replacement-prompt", "type": "userMessage", "content": inputs}
                    finished = {"id": "replacement-turn", "status": "completed", "items": [
                        prompt, reply("replacement-reply", "The fixture received the edited prompt.")
                    ]}
                    history[FORK_ID].append(finished)
                    result = {"turn": {"id": finished["id"], "status": "inProgress", "items": []}}
                else:
                    await send({"id": request, "error": {"code": -32601, "message": "Unsupported fixture request"}})
                    continue
                await send({"id": request, "result": result})
                if finished:
                    for item in finished["items"]:
                        await send({"method": "item/completed", "params": {
                            "threadId": FORK_ID, "turnId": finished["id"], "item": item
                        }})
                    await send({"method": "turn/completed", "params": {"threadId": FORK_ID, "turn": finished}})
        except ConnectionClosed:
            pass

    async with serve(connect, "127.0.0.1", 0, process_request=authenticate) as service:
        port_file.write_text(str(service.sockets[0].getsockname()[1]), encoding="utf-8")
        await service.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Loopback App Server fixture for editing Codex prompts.")
    parser.add_argument("--port-file", required=True, type=Path)
    asyncio.run(run(parser.parse_args().port_file))
