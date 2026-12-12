"""Launch a disposable Chrome and loopback SSH fixture for RemoteBrowserUITests.

Run with a Chrome for Testing executable and an output file for the runner:
python ux_browser_fixture.py --chrome /path/to/chrome --endpoint /tmp/browser-test
Requires asyncssh and websockets. Only test data belongs in this browser.
"""

import argparse
import asyncio
import json
import os
from pathlib import Path
import secrets
import signal
import tempfile

import asyncssh

from mobile_chrome import MobileChrome


PAGE = """<!doctype html>
<html lang="en"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Reading list</title>
<style>
body {margin:0;background:#faf9f6;color:#232720;font:16px system-ui}
header,article {padding:20px 0;border-bottom:1px solid #d7dbd2}
header {font-weight:600;display:flex;justify-content:space-between}
main {margin:0 auto;max-width:520px;padding:0 24px}
h1 {font:40px Georgia;margin:30px 0 18px;letter-spacing:-1.2px}
input {width:100%;font:16px system-ui;box-sizing:border-box;padding:13px 16px;
border-radius:13px;border:1px solid #d7dbd2;outline-color:#34694e}
h2 {font:22px Georgia;line-height:1.2;margin:5px 0}
p {font-size:14px;color:#646b60;margin:0}
small {color:#397354;font-size:13px}
</style>
<main><header>Bookmarks <small>12 saved</small></header>
<h1>Reading list</h1>
<input type=search placeholder="Search articles" aria-label="Search articles" autocomplete=off>
<div></div></main>
<script>
const items=[
['The secret life of kelp forests','Marine biology','8 min'],
['A field guide to the night sky','Astronomy','6 min'],
['How the tides shape our coasts','Earth science','12 min'],
['Following the Arctic tern','Migration','9 min'],
['A winter on the North Sea','Travel','7 min'],
['The return of the beaver','Conservation','5 min'],
['First light in the Cairngorms','Travel','8 min'],
['Charting the ocean floor','Cartography','11 min'],
['The science of sea foam','Marine biology','3 min'],
['Orchards in the city','Nature','5 min'],
['Clouds over the Atlantic','Weather','9 min'],
['How whales find their way','Marine biology','6 min']];
function update(){
 const rows=items.filter(row=>row.join(" ").toLowerCase().includes(document.querySelector("input").value.toLowerCase()));
 document.querySelector("div").innerHTML=rows.map(([title,topic,duration])=>
 '<article><small>'+topic+'</small><h2>'+title+'</h2><p>'+duration+' read</p></article>').join("");
 document.title=rows.length===1?"1 article":rows.length+" articles";
}
document.querySelector("input").oninput=update; update();
history.pushState(null, "", "#reading");
document.querySelector("div").onclick=()=>confirm("Remove this article from your reading list?");
window.onscroll=()=>{document.title=scrollY>60?"More articles":"12 articles"};
</script></html>"""


async def run(args):
    with tempfile.TemporaryDirectory() as temp:
        profile = Path(temp)
        page = profile / "index.html"
        page.write_text(PAGE)
        chrome = await asyncio.create_subprocess_exec(
            args.chrome, "--headless", "--no-first-run", "--no-default-browser-check",
            f"--user-data-dir={profile}", "--remote-debugging-port=0",
            "--host-resolver-rules=MAP * ~NOTFOUND", page.as_uri(),
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        try:
            async with asyncio.timeout(15):
                while not (profile / "DevToolsActivePort").exists():
                    await asyncio.sleep(0.1)
            key = asyncssh.generate_private_key("ssh-ed25519")
            user = secrets.token_hex(16)

            class Server(asyncssh.SSHServer):
                def begin_auth(self, username):
                    return True

                def public_key_auth_supported(self):
                    return True

                def validate_public_key(self, username, public_key):
                    return username == user

            async def serve(process):
                if process.command != "riptide-hermes-screen":
                    process.exit(1)
                    return

                def emit(event, **fields):
                    process.stdout.write(json.dumps({"event": event, **fields}) + "\n")

                mobile = None
                try:
                    request = json.loads(await process.stdin.readline())
                    assert request["touch_version"] == 1 and "url" not in request
                    mobile = MobileChrome(emit, delta=request.get("frame_encoding") == "delta_webp")
                    state = await mobile.open(profile, chrome.pid, request["viewport"])
                    emit("opened", mode="touch_v1", held=True, page=state)
                    mobile.streaming = True
                    mobile.flush_frame()
                    observer = asyncio.create_task(mobile.observe())
                    try:
                        async for line in process.stdin:
                            command = json.loads(line)
                            if command["command"] == "close":
                                emit("released", in_use=False)
                                break
                            await mobile.handle(command)
                    finally:
                        observer.cancel()
                        await asyncio.gather(observer, return_exceptions=True)
                finally:
                    if mobile is not None:
                        await mobile.close()
                    process.exit(0)

            stop = asyncio.Event()
            for sig in (signal.SIGINT, signal.SIGTERM):
                asyncio.get_running_loop().add_signal_handler(sig, stop.set)
            async with await asyncssh.create_server(Server, "127.0.0.1", 0, server_host_keys=[key],
                                                   process_factory=serve) as server:
                fd = os.open(args.endpoint, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                try:
                    with os.fdopen(fd, "w") as endpoint:
                        endpoint.write(f"{user} {server.get_port()} {key.get_fingerprint()}")
                    await stop.wait()
                finally:
                    args.endpoint.unlink(missing_ok=True)
        finally:
            if chrome.returncode is None:
                chrome.terminate()
                await chrome.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--chrome", required=True)
    parser.add_argument("--endpoint", type=Path, required=True)
    asyncio.run(run(parser.parse_args()))
