"""Run after ./build-cli.sh from the project root."""
import base64
import json
import itertools
import pathlib
import struct
import subprocess
import tempfile

cli = "build/spectrum-cli"
fixtures = "SpectrumUITests/E2EFixtures"
read = ["--automation-read-root", fixtures]
image = "richexif.jpg"


def line(tool, **kwargs):
    return {"tool": tool, "arguments": kwargs}


def invoke(mode, args, requests):
    data = b"".join((req if isinstance(req, bytes) else json.dumps(req).encode()) + b"\n"
                    for req in requests)
    output = subprocess.check_output([cli, *mode, *args], input=data)
    return [json.loads(row) for row in output.splitlines()]


with tempfile.TemporaryDirectory() as folder:
    root = pathlib.Path(folder)
    write = ["--automation-write-root", folder]
    (root / "escape").symlink_to(pathlib.Path.cwd())
    result = subprocess.check_output([cli, "run", *read, *write, "--open", image,
                                      "--command", '{"id":"image.flipH"}', "--save", image + ".xmp"])
    assert json.loads(result)["document"]["flipH"]
    original = (root / (image + ".xmp")).read_bytes()
    assert b"xmpmeta" in original
    rows = invoke(["serve"], read + write, [
        line("doc_open", path=image),
        line("command_batch", commands=[{"id":"image.rotateLeft"}, {"id":"bad"}, {"id":"image.flipH"}]),
        line("doc_inspect"),
        line("doc_save", path=image + ".xmp"),
        line("doc_save", path="escape/no.xmp"),
        line("doc_save", path="../no.xmp"),
        line("doc_open", path="/etc/passwd"),
    ])
    assert rows[1]["completed"] == rows[1]["failed"] == 1
    assert rows[2]["document"]["rotation"] == 270
    assert all("error" in r for r in rows[3:])
    assert (root / (image + ".xmp")).read_bytes() == original
    assert "error" in invoke(["serve"], write, [line("doc_open", path=image)])[0]
    assert subprocess.run([cli, "serve", *write, *write], stderr=subprocess.PIPE).returncode == 2


ids = itertools.count(1)


def rpc(method, **params):
    return {"jsonrpc":"2.0", "id":next(ids), "method":method, "params":params}


def tool(name, **kwargs):
    return rpc("tools/call", name=name, arguments=kwargs)


rows = invoke(["mcp", "--headless"], read, [
    rpc("initialize"), rpc("tools/list"), tool("doc_inspect"), tool("doc_open", path=image),
    b"{", b"\xff", b"x"*1048577, tool("command_run", id="image.flipH", params=[]),
    tool("command_run", id="bad"), tool("command_run", id="image.flipH"),
    tool("render_preview", max_side=64), rpc("resources/read", uri="app://document")
])
assert rows[0]["result"]["serverInfo"]["name"] == "Spectrum"
assert "command_batch" in [t["name"] for t in rows[1]["result"]["tools"]]
assert json.loads(rows[2]["result"]["content"][0]["text"])["document"] is None
assert [r["error"]["code"] for r in rows[4:8]] == [-32700]*3 + [-32602]
assert rows[8]["result"]["isError"] and not rows[9]["result"]["isError"]
rows[10:] = sorted(rows[10:], key=lambda row: row["id"])
png = base64.b64decode(rows[10]["result"]["content"][0]["data"])
assert png.startswith(b"\x89PNG") and max(struct.unpack(">II", png[16:24])) <= 64
assert json.loads(rows[11]["result"]["contents"][0]["text"])["document"]["flipH"]


with tempfile.TemporaryDirectory() as folder:
    root = pathlib.Path(folder)
    write = ["--automation-write-root", folder]
    opening = tool("doc_open", path=image)
    export = tool("doc_export", path="cancel.png")
    listing = tool("jobs_list")
    inspect = tool("doc_inspect")
    ping = rpc("ping")
    cancel = {"jsonrpc":"2.0", "method":"notifications/cancelled",
              "params":{"requestId":export["id"]}}
    preview = tool("render_preview", max_side=128)
    close = tool("doc_close")
    rows = invoke(["mcp","--headless"], read + write,
                  [opening, export, listing, inspect, ping, cancel, preview, close])
    replies = {row["id"]: row["result"] for row in rows}
    assert replies[ping["id"]] == {}
    assert len(json.loads(replies[listing["id"]]["content"][0]["text"])["jobs"]) == 1
    assert not replies[inspect["id"]]["isError"]
    for req in (export, preview):
        response = replies[req["id"]]
        assert response["isError"] and "cancelled" in response["content"][0]["text"]
    assert not list(root.iterdir())

    export = tool("doc_export", path="result.png")
    export["params"]["_meta"] = {"progressToken":"render"}
    rows = invoke(["mcp","--headless"], read + write, [opening, export])
    progress = [row["params"] for row in rows if row.get("method") == "notifications/progress"]
    assert progress and all(p["progressToken"] == "render" for p in progress)
    values = [p["progress"] for p in progress]
    assert values == sorted(set(values))
    assert not rows[-1]["result"]["isError"]
    output = root / "result.png"
    content = output.read_bytes()
    assert content.startswith(b"\x89PNG")
    results = invoke(["serve"], read + write, [line("doc_open", path=image),
        {"id":"image", **line("doc_export", path="result.png")},
        {"id":"info", **line("doc_inspect")}])
    assert results[1]["id"] == "info" and results[2]["id"] == "image"
    assert "error" in results[2]
    assert output.read_bytes() == content and list(root.iterdir()) == [output]
    subprocess.check_call([cli, "run", *read, *write, "--open", image, "--export", "cli.png"],
                          stdout=subprocess.DEVNULL)
    assert (root / "cli.png").read_bytes() == content

video = "video_01.mp4"
rows = invoke(["serve"], read, [
    line("doc_open", path=image), line("media_metadata"),
    line("doc_open", path=video), line("media_metadata")
])
assert rows[1]["metadata"]["cameraMake"]
movie = rows[3]["metadata"]
controls = invoke(["serve"], read, [line("doc_open", path=video),
    line("command_run", id="video.mute", params={"enabled": True}),
    line("command_run", id="gyro.draft", params={"smooth": 0.4}),
    line("command_run", id="gyro.cancel"), line("ui_inspect")])
assert controls[1]["document"]["muted"] and controls[2]["document"]["gyroDraft"]["smooth"] == 0.4
assert "gyroDraft" not in controls[3]["document"] and controls[4]["window"] is False
assert movie["fps"] == 25 and movie["codec"] == "avc1"
assert (movie["pixelWidth"], movie["pixelHeight"]) == (320, 176)
summary = json.loads(subprocess.check_output(
    [cli, "run", *read, "--open", video, "--command",
     '{"id":"video.seek","params":{"seconds":2}}']))["document"]
assert summary["kind"] == "video" and summary["seconds"] == 2
rows = invoke(["mcp","--headless"], read, [
    tool("library_list", query="mp4"),
    tool("library_select", paths=[video]),
    tool("library_open"),
    tool("command_run", id="gyro.set", params={"smooth":0.4}),
    tool("render_preview", max_side=48)
])
assert json.loads(rows[0]["result"]["content"][0]["text"])["total"] >= 1
assert json.loads(rows[3]["result"]["content"][0]["text"])["document"]["gyro"]["smooth"] == 0.4
assert rows[4]["result"]["content"][0]["type"] == "image"
with tempfile.TemporaryDirectory() as folder:
    batch = tool("command_batch", commands=[
        {"id":"image.rotateLeft"}, {"id":"file.export","params":{"path":"cancel.png"}},
        {"id":"image.restore"}])
    stop = {"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":batch["id"]}}
    replies = invoke(["mcp","--headless"], read + ["--automation-write-root",folder],
                     [tool("doc_open",path=image),batch,stop,tool("doc_inspect")])
    response = next(r["result"] for r in replies if r["id"] == batch["id"])
    assert response["isError"]
    summary = json.loads(response["content"][0]["text"])
    assert summary["completed"] == 1 and summary["failed"] == 1
    assert not list(pathlib.Path(folder).iterdir())

visible = json.loads(subprocess.check_output([cli,"run",*read,
    "--tool",json.dumps(line("library_show",path=image)), "--tool",json.dumps(line("ui_inspect"))]))
assert visible["visible"] and visible["selection"][0].endswith(image)
with tempfile.TemporaryDirectory() as dest:
    requests = [
        tool("library_search",query="richexif"),tool("library_mkdir",path="roll"),
        tool("library_show",path=image),tool("doc_copy",path="roll/original.jpg"),tool("import_scan",folder=".",limit=1)]
    responses = invoke(["mcp","--headless"], read + ["--automation-write-root",dest], requests)
    by_id = {response["id"]: response for response in responses}
    replies = [by_id[request["id"]] for request in requests]
    assert len(json.loads(replies[-1]["result"]["content"][0]["text"])["items"]) == 1
    assert all(not r["result"].get("isError") for r in replies)
    assert json.loads(replies[0]["result"]["content"][0]["text"])["items"][0]["name"] == image
    assert (pathlib.Path(dest)/"roll/original.jpg").read_bytes() == (pathlib.Path(fixtures)/image).read_bytes()
print("CLI, serve and MCP smoke tests passed")
