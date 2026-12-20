"""Start real MCP and window hosts with an isolated discovery directory."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

folder = str(Path("SpectrumUITests/E2EFixtures").resolve())
binaries = Path(sys.argv[1])


def start(*args):
    return subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def stop(proc):
    proc.stdin.close()
    assert proc.wait(timeout=10) == 0


def call(proc, tool, **kwargs):
    request = {"jsonrpc":"2.0", "id":42, "method":"tools/call",
               "params":{"name":tool, "arguments":kwargs}}
    proc.stdin.write(json.dumps(request) + "\n")
    proc.stdin.flush()
    reply = json.loads(proc.stdout.readline())
    assert reply["id"] == 42
    result = reply["result"]
    if result.get("isError"):
        return result
    if result["content"][0]["type"] == "image":
        return result["content"][0]
    return json.loads(result["content"][0]["text"])


def window():
    proc = start(binaries / "window", folder, output)
    assert proc.stdout.readline().strip() == "ready"
    return proc


with tempfile.TemporaryDirectory() as tmp:
    os.environ["SPECTRUM_TEST_DIR"] = str(Path(tmp) / "discovery")
    output = Path(tmp) / "output"
    output.mkdir()
    cli = [binaries / "client", "mcp", "--automation-read-root", folder,
           "--automation-write-root", output]
    live = start(*cli)
    fallback = start(*cli, "--when-closed", "headless")
    assert call(live, "doc_inspect")["isError"]
    assert call(fallback, "doc_inspect")["document"] is None
    server = start(binaries / "client","serve","--tcp","0", *cli[2:])
    try:
        ready = json.loads(server.stdout.readline())
        assert ready["address"] == "127.0.0.1" and ready["port"] > 0
        discovery = Path(ready["directory"])
        assert (discovery/"agent-control.token").stat().st_mode & 0o777 == 0o600
        tcp = start(*cli,"--server")
        assert call(tcp, "doc_open", path="richexif.jpg")["document"]["rotation"] == 0
        assert call(tcp, "command_run", id="image.rotateRight")["document"]["rotation"] == 90
        stop(tcp)
        second = start(*cli,"--server")
        assert call(second, "doc_inspect")["document"]["rotation"] == 90
        assert call(second, "render_preview",max_side=48)["type"] == "image"
        stop(second)
        assert call(live, "doc_inspect")["isError"]
    finally:
        server.terminate()
        assert server.wait(timeout=10) == 0
    assert not (discovery/"agent-control.token").exists()
    app = window()
    try:
        assert call(live, "doc_open", path="richexif.jpg")["document"]["rotation"] == 0
        assert call(live, "ui_inspect")["window"]
        call(live, "library_browse", folder=".")
        call(live, "library_select", paths=["richexif.jpg"])
        visible = call(live, "library_show")["document"]["id"]
        assert call(live, "ui_inspect")["visible"] == visible
        if "--mcp" in sys.argv[2:]:
            peer = start(*cli)
            try:
                assert call(peer, "ui_inspect")["visible"] == visible
                assert call(peer, "command_run", id="view.actualSize")["document"]["actualSize"]
            finally:
                stop(peer)
        else:
            direct = [binaries / "client", "run", "--live", *cli[2:]]
            current = json.loads(subprocess.check_output([*direct, "--tool", '{"tool":"ui_inspect"}']))
            assert current["visible"] == visible
            changed = json.loads(subprocess.check_output([*direct, "--command", '{"id":"view.actualSize"}']))
            assert changed["document"]["actualSize"]
        assert call(live, "doc_inspect")["document"]["actualSize"]
        call(live, "command_run", id="view.fit")
        assert call(live, "ui_set", diagnostics=False)["diagnostics"] is False
        assert call(live, "library_back")["visible"] is None
        assert "cropDraft" in call(live, "command_run", id="crop.begin")["document"]
        assert "cropDraft" not in call(live, "command_run", id="crop.cancel")["document"]
        assert call(live, "command_run", id="image.rotateLeft")["document"]["rotation"] == 270
        assert call(live, "render_preview", max_side=32)["mimeType"] == "image/png"
        export = {"jsonrpc":"2.0","id":"export","method":"tools/call","params":{
            "name":"doc_export","arguments":{"path":"cancel.png"},"_meta":{"progressToken":5}}}
        listing = {"jsonrpc":"2.0","id":"list","method":"tools/call",
                   "params":{"name":"jobs_list","arguments":{}}}
        cancel = {"jsonrpc":"2.0","method":"notifications/cancelled",
                  "params":{"requestId":"export"}}
        ping = {"jsonrpc":"2.0","id":33,"method":"ping"}
        live.stdin.write("".join(json.dumps(item)+"\n" for item in [export, listing, ping, cancel]))
        live.stdin.flush()
        replies = {}
        values = []
        while len(replies) < 3:
            reply = json.loads(live.stdout.readline())
            if reply.get("method") == "notifications/progress":
                assert reply["params"]["progressToken"] == 5
                values.append(reply["params"]["progress"])
            else:
                replies[reply["id"]] = reply["result"]
        assert values and values == sorted(set(values))
        assert replies[33] == {}
        assert json.loads(replies["list"]["content"][0]["text"])["jobs"][0]["operation"] == "doc_export"
        assert replies["export"]["isError"] and "cancelled" in replies["export"]["content"][0]["text"]
        assert call(live,"jobs_list")["jobs"] == []
        assert not list(output.iterdir())
        export["params"] = {"name":"command_batch","arguments":{"commands":[
            {"id":"image.flipH"},{"id":"file.export","params":{"path":"stopped.png"}},
            {"id":"image.restore"}]}}
        live.stdin.write(json.dumps(export)+"\n"+json.dumps(cancel)+"\n")
        live.stdin.flush()
        stopped = json.loads(live.stdout.readline())["result"]
        assert stopped["isError"]
        partial = json.loads(stopped["content"][0]["text"])
        assert partial["completed"] == partial["failed"] == 1
        assert not (output/"stopped.png").exists()
        assert call(live,"doc_inspect")["document"]["flipH"]
        call(live,"command_run",id="edit.undo")
        complete = call(live,"command_batch",commands=[
            {"id":"file.export","params":{"path":"success.png"}},
            {"id":"file.export","params":{"path":"second.png"}}])
        assert complete["completed"] == 2 and (output/"second.png").exists()
        assert (output/"success.png").read_bytes().startswith(b"\x89PNG")
        second = start(*cli)
        assert call(second, "doc_inspect")["document"]["rotation"] == 270
        movie = call(live, "doc_open", path="video_01.mp4")["document"]
        assert movie["kind"] == "video"
        call(live, "command_run", id="video.seek", params={"seconds":3})
        assert call(second, "doc_inspect")["document"]["seconds"] == 3
        assert call(second, "render_preview", max_side=48)["type"] == "image"
        stop(second)
        assert call(fallback, "doc_inspect")["document"] is None
        stale = start(*cli[:-1], tmp)
        assert call(stale, "doc_inspect")["isError"]
        stop(stale)
    finally:
        stop(app)
    assert call(live, "doc_inspect")["isError"]
    app = window()
    try:
        assert call(live, "doc_inspect")["document"] is None
    finally:
        stop(app)
        stop(live)
        stop(fallback)
print("Live MCP, shared window, fallback and reconnection passed")
