#!/usr/bin/env python3
"""Safely check whether a stdio ACP v1 launcher can restore Riptide's chat.

This tool intentionally performs no prompts or session-history requests.  A
session load can make an agent replay history internally, but this tool
discards those frames and never prints that content. It is for the host
operator selecting a session in a known workspace. It neither reads nor writes
provider credentials.
"""

import argparse
import asyncio
import json
from pathlib import Path
import sys


TIMEOUT_SECONDS = 8
MAX_FRAME_BYTES = 1024 * 1024
MAX_CATALOG_PAGES = 20


class ACPError(RuntimeError):
    """A concise, safe-to-display ACP setup failure."""


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--workspace", required=True, help="absolute workspace selected by the operator")
    choice = result.add_mutually_exclusive_group()
    choice.add_argument("--session", help="existing ACP session ID to load without reading history")
    choice.add_argument("--create", action="store_true", help="create an empty session, then load it in a fresh process")
    result.add_argument("agent", nargs=argparse.REMAINDER, help="ACP stdio launcher, following --")
    return result


def workspace_path(value):
    path = Path(value)
    if not path.is_absolute() or not path.is_dir():
        raise ACPError("--workspace must name an existing absolute directory")
    return str(path.resolve())


def visible_capabilities(value):
    """Return only the capability fields relevant to opening an ACP session."""
    if not isinstance(value, dict):
        return {"loadSession": False, "listSessions": False}
    sessions = value.get("sessionCapabilities")
    return {
        "loadSession": value.get("loadSession") is True,
        "listSessions": isinstance(sessions, dict) and isinstance(sessions.get("list"), dict),
    }


def safe_sessions(result, workspace):
    if not isinstance(result, dict) or not isinstance(result.get("sessions"), list):
        raise ACPError("ACP session/list returned an invalid catalog")
    rows = []
    for item in result["sessions"]:
        if not isinstance(item, dict) or item.get("cwd") != workspace:
            continue
        session_id = item.get("sessionId")
        if not isinstance(session_id, str) or not session_id:
            continue
        # Do not print provider-controlled titles: they may contain chat content.
        rows.append({"sessionId": session_id, "workspace": workspace})
    return rows


class ACPProcess:
    def __init__(self, argv, workspace):
        self.argv = argv
        self.workspace = workspace
        self.process = None
        self.next_id = 1

    async def __aenter__(self):
        try:
            self.process = await asyncio.create_subprocess_exec(
                *self.argv, cwd=self.workspace, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                limit=MAX_FRAME_BYTES + 1,
            )
        except (OSError, ValueError) as error:
            raise ACPError("could not start the ACP launcher") from error
        return self

    async def __aexit__(self, *_):
        if self.process is not None and self.process.returncode is None:
            try:
                self.process.terminate()
            except ProcessLookupError:
                return
            try:
                await asyncio.wait_for(self.process.wait(), 2)
            except asyncio.TimeoutError:
                try:
                    self.process.kill()
                except ProcessLookupError:
                    pass
                await self.process.wait()

    async def call(self, method, params):
        if self.process is None or self.process.stdin is None or self.process.stdout is None:
            raise ACPError("ACP launcher is unavailable")
        request_id = self.next_id
        self.next_id += 1
        frame = {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}
        try:
            # One deadline covers the complete exchange, including any untrusted
            # notifications the launcher emits before our matching response.
            async with asyncio.timeout(TIMEOUT_SECONDS):
                self.process.stdin.write(json.dumps(frame, separators=(",", ":")).encode() + b"\n")
                await self.process.stdin.drain()
                while True:
                    line = await self.process.stdout.readline()
                    if not line:
                        raise ACPError("ACP launcher closed before responding")
                    if len(line) > MAX_FRAME_BYTES or not line.endswith(b"\n"):
                        raise ACPError("ACP launcher sent an invalid response frame")
                    try:
                        response = json.loads(line)
                    except (UnicodeDecodeError, json.JSONDecodeError) as error:
                        raise ACPError("ACP launcher sent an invalid JSON response") from error
                    if (not isinstance(response, dict) or response.get("jsonrpc") != "2.0"
                            or "method" in response or type(response.get("id")) is not int
                            or response["id"] != request_id):
                        continue
                    if isinstance(response.get("error"), dict):
                        raise ACPError("ACP launcher rejected " + method)
                    if "result" not in response:
                        raise ACPError("ACP launcher returned no result for " + method)
                    return response["result"]
        except (BrokenPipeError, ConnectionError, ValueError, asyncio.TimeoutError) as error:
            raise ACPError("ACP launcher did not respond to " + method) from error

    async def initialize(self):
        result = await self.call("initialize", {
            "protocolVersion": 1,
            "clientCapabilities": {},
            "clientInfo": {"name": "Riptide ACP setup", "version": "1"},
        })
        if not isinstance(result, dict) or result.get("protocolVersion") != 1:
            raise ACPError("launcher is not compatible with ACP v1")
        return visible_capabilities(result.get("agentCapabilities"))

    async def catalog(self):
        sessions, cursor, seen = [], None, set()
        for _ in range(MAX_CATALOG_PAGES):
            params = {} if cursor is None else {"cursor": cursor}
            result = await self.call("session/list", params)
            sessions.extend(safe_sessions(result, self.workspace))
            cursor = result.get("nextCursor") if isinstance(result, dict) else None
            if cursor is None:
                return sessions
            if not isinstance(cursor, str) or not cursor or cursor in seen:
                raise ACPError("ACP session/list returned an invalid cursor")
            seen.add(cursor)
        raise ACPError("ACP session/list exceeded the catalog page limit")

    async def load(self, session_id):
        await self.call("session/load", {"sessionId": session_id, "cwd": self.workspace, "mcpServers": []})

    async def create(self):
        result = await self.call("session/new", {"cwd": self.workspace, "mcpServers": []})
        if not isinstance(result, dict) or not isinstance(result.get("sessionId"), str) or not result["sessionId"]:
            raise ACPError("ACP session/new did not return a session ID for replay")
        return result["sessionId"]


async def run(options):
    workspace = workspace_path(options.workspace)
    argv = options.agent
    if argv[:1] == ["--"]:
        argv = argv[1:]
    if not argv:
        raise ACPError("provide an ACP stdio launcher after --")
    report = {"workspace": workspace, "implementation": "ACP v1 stdio", "capabilities": None}
    async with ACPProcess(argv, workspace) as agent:
        capabilities = await agent.initialize()
        report["capabilities"] = capabilities
        sessions = None
        if capabilities["listSessions"]:
            sessions = await agent.catalog()
            report["sessions"] = sessions
        if options.session:
            if not capabilities["loadSession"]:
                raise ACPError("launcher does not advertise ACP session/load")
            if sessions is not None and not any(row["sessionId"] == options.session for row in sessions):
                raise ACPError("requested session is not in the selected workspace catalog")
            await agent.load(options.session)
            report["loadedSession"] = {"sessionId": options.session, "workspace": workspace}
        elif options.create:
            if not capabilities["loadSession"]:
                raise ACPError("launcher must advertise ACP session/load for --create replay validation")
            session_id = await agent.create()
            report["createdSession"] = {"sessionId": session_id, "workspace": workspace}
    if options.create:
        async with ACPProcess(argv, workspace) as fresh_agent:
            fresh_capabilities = await fresh_agent.initialize()
            if not fresh_capabilities["loadSession"]:
                raise ACPError("fresh launcher no longer advertises ACP session/load")
            if fresh_capabilities["listSessions"]:
                sessions = await fresh_agent.catalog()
                if not any(row["sessionId"] == session_id for row in sessions):
                    raise ACPError("the created session is missing from the fresh workspace catalog")
            await fresh_agent.load(session_id)
        report["replayValidated"] = {"sessionId": session_id, "workspace": workspace}
    return report


def main(argv=None):
    options = parser().parse_args(argv)
    try:
        print(json.dumps(asyncio.run(run(options)), separators=(",", ":")))
    except ACPError as error:
        print("acp_setup: " + str(error), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
