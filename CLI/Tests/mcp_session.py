"""Run the same black-box scenarios through real MCP stdio in each host."""
import base64
import contextlib
import itertools
import json
import os
from pathlib import Path
import queue
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import zlib

FIXTURES = Path(__file__).resolve().parents[2] / "SpectrumUITests/E2EFixtures"
PHOTO = "photo_01.jpg"
VIDEO = "video_01.mp4"
PNG = b"\x89PNG\r\n\x1a\n"


SIGNATURES = {
    "desktop_action": "action!", "import_scan": "folder! limit",
    "library_search": "folder query! limit",
    "library_mkdir": "path!", "library_rename": "path! name!", "doc_copy": "doc path!",
    "ui_set": "theme diagnostics inspector imports bufferSeconds", "library_browse": "folder!",
    "library_navigate": "action! folder", "library_show": "path", "library_back": "",
    "ui_inspect": "", "media_metadata": "doc",
    "library_list": "folder query offset limit", "library_select": "folder paths! mode",
    "library_open": "",
    "jobs_list": "doc", "job_cancel": "id!", "doc_export": "doc path!",
    "agent_folders": "", "doc_open": "path!", "doc_save": "doc path",
    "doc_select": "doc!", "doc_close": "doc force", "list_documents": "",
    "command_list": "doc id compact", "command_run": "doc id! params",
    "command_batch": "doc commands!", "doc_inspect": "doc", "render_preview": "doc max_side",
}

TYPES = {
    "bufferSeconds": "integer", "offset": "integer", "limit": "integer", "paths": "array",
    "diagnostics": "boolean", "inspector": "boolean", "imports": "boolean",
    "force": "boolean", "compact": "boolean", "commands": "array",
    "params": "object", "max_side": "integer",
}

@contextlib.contextmanager
def process(args, directory):
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                          env=dict(os.environ, SPECTRUM_TEST_DIR=str(directory))) as child:
        lines = queue.Queue()

        def read():
            for line in child.stdout:
                lines.put(line)
            lines.put(None)

        threading.Thread(target=read, daemon=True).start()

        def receive():
            try:
                line = lines.get(timeout=20)
            except queue.Empty:
                raise TimeoutError(f"Timeout waiting for {args[0]}") from None
            if line is None:
                raise RuntimeError(f"Unexpected EOF from {args[0]}")
            return line

        try:
            yield child.stdin, receive
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        if child.returncode:
            raise RuntimeError(f"{args[0]} exited with {child.returncode}")


class MCP:
    def __init__(self, stream, receive, version="2025-03-26"):
        self.stream, self.receive = stream, receive
        self.ids = itertools.count(1)
        self.tools, self.commands, self.rejections = set(), set(), set()
        info = self.rpc("initialize", protocolVersion=version, capabilities={},
                        clientInfo={"name": "spectrum-tests", "version": "1"})
        assert info["serverInfo"]["name"] == "Spectrum"
        assert info["protocolVersion"] == "2025-06-18"
        assert {"resources", "tools"} <= info["capabilities"].keys()
        self.write(method="notifications/initialized")
        tools = self.rpc("tools/list")["tools"]
        self.available = {item["name"] for item in tools}
        assert len(tools) == len(self.available) and self.available == SIGNATURES.keys()
        for tool in tools:
            fields = SIGNATURES[tool["name"]].split()
            props = {}
            for field in fields:
                key = field.rstrip("!")
                props[key] = {"type": TYPES.get(key, "string")}
                if key == "paths":
                    props[key]["items"] = {"type": "string"}
            schema = tool["inputSchema"]
            assert schema["type"] == "object" and schema["additionalProperties"] is False
            assert schema["properties"] == props, tool["name"]
            assert set(schema["required"]) == {f[:-1] for f in fields if f.endswith("!")}

    def write(self, **fields):
        print(json.dumps({"jsonrpc": "2.0", **fields}), file=self.stream, flush=True)

    def rpc(self, method, expected_code=None, **params):
        number = next(self.ids)
        self.write(id=number, method=method, params=params)
        while True:
            reply = json.loads(self.receive())
            if reply.get("method") == "notifications/progress":
                continue
            assert reply["id"] == number, reply.keys()
            if expected_code is not None:
                assert reply["error"]["code"] == expected_code, reply
                return reply["error"]["message"]
            assert "error" not in reply, (method, params, reply.get("error"))
            return reply["result"]

    def __call__(self, tool, *, rejected=False, **args):
        assert tool in self.available, tool
        result = self.rpc("tools/call", name=tool, arguments=args)
        item = result["content"][0]
        assert bool(result.get("isError")) == rejected, (tool, args, item.get("text"))
        if rejected:
            self.rejections.add(tool)
            return item["text"]
        self.tools.add(tool)
        if item["type"] == "image":
            assert item["mimeType"] == "image/png"
            image = base64.b64decode(item["data"], validate=True)
            assert image.startswith(PNG)
            return image
        return json.loads(item["text"])

    def command(self, name, **params):
        result = self("command_run", id=name, params=params)
        self.commands.add(name)
        return result.get("document")


def library(call):
    listing = call("library_browse", folder=".")
    assert listing["total"] >= 7
    assert call("library_list", offset=1, limit=1)["items"] == listing["items"][1:2]
    assert call("library_search", query="VIDEO_01")["items"][0]["name"] == VIDEO
    assert not call("library_search", query="no-match")["items"]
    assert call("library_select", paths=[PHOTO])["selectedCount"] == 1
    assert call("library_select", mode="toggle", paths=[VIDEO])["selectedCount"] == 2
    assert call("library_select", mode="toggle", paths=[VIDEO])["selectedCount"] == 1
    assert Path(call("ui_inspect")["anchor"]).name == PHOTO
    assert call("library_navigate", action="all")["selectedCount"] == listing["total"]
    assert call("library_navigate", action="clear")["selectedCount"] == 0
    order = [item["path"] for item in listing["items"]]
    call("library_navigate", action="next")
    assert call("ui_inspect")["selection"] == order[:1]
    assert call("library_select", paths=[order[2]], mode="extend")["selectedCount"] == 3
    call("library_select", paths=[order[0]])
    for forward, reverse in (("next", "previous"), ("down", "up"), ("pageDown", "pageUp")):
        call("library_navigate", action=forward)
        assert call("ui_inspect")["selection"] == [order[1]], forward
        call("library_navigate", action=reverse)
        assert call("ui_inspect")["selection"] == [order[0]], reverse
    call("library_select", paths=[PHOTO])
    assert call("library_open")["document"]["title"] == PHOTO
    call("library_navigate", action="open")
    assert call("ui_inspect")["visible"] == call("doc_inspect")["document"]["id"]
    assert call("library_back")["visible"] is None
    first = call("library_show", path=order[0])["document"]["id"]
    assert "End of filmstrip" in call("library_navigate", action="previous", rejected=True)
    assert call("ui_inspect")["visible"] == first
    second = call("library_navigate", action="next")["document"]
    assert second["path"] == order[1] and call("ui_inspect")["visible"] == second["id"]
    assert call("library_navigate", action="previous")["document"]["id"] == first
    call("library_back")
    assert call("import_scan", folder=".", limit=2)["truncated"]
    assert call("ui_inspect")["imports"]
    settings = dict(theme="dark", diagnostics=False, imports=False, bufferSeconds=2, inspector=True)
    state = call("ui_set", **settings)
    for key, value in settings.items():
        assert state[key] == value, key


def photo(call):
    cmd = call.command
    call("library_show", path=PHOTO)
    original = call("render_preview", max_side=320)
    assert struct.unpack(">II", original[16:24]) == (320, 213)
    assert cmd("image.rotateRight")["rotation"] == 90
    rotated = call("render_preview", max_side=320)
    assert struct.unpack(">II", rotated[16:24]) == (213, 320)
    assert not cmd("edit.undo")["dirty"]
    assert call("render_preview", max_side=320) == original
    assert cmd("edit.redo")["rotation"] == 90
    assert cmd("image.rotateLeft")["rotation"] == 0
    assert cmd("image.flipH")["flipH"]
    cmd("edit.copy")
    assert not cmd("image.restore")["flipH"]
    assert cmd("edit.paste")["flipH"]
    cmd("image.restore")
    assert cmd("view.actualSize")["actualSize"]
    assert cmd("view.fit")["zoom"] == 1
    assert cmd("view.zoomIn")["zoom"] > 1
    assert cmd("view.zoomOut")["zoom"] == 1
    assert cmd("view.zoom", factor=2)["zoom"] == 2
    assert not cmd("view.edr", enabled=False)["edr"]
    assert not cmd("view.inspector", enabled=False)["inspector"]
    rect = dict(x=0.1, y=0.1, width=0.6, height=0.7)
    cmd("crop.begin")
    assert cmd("crop.update", **rect)["cropDraft"] == rect
    call("command_run", id="crop.update", params=dict(rect, width=2), rejected=True)
    assert call("doc_inspect")["document"]["cropDraft"] == rect
    assert "cropDraft" not in cmd("crop.cancel")
    assert cmd("image.crop", **rect)["crop"] == rect
    assert cmd("crop.begin")["cropDraft"] == rect
    rect["width"] = 0.5
    cmd("crop.update", **rect)
    assert cmd("crop.commit")["crop"] == rect
    cmd("image.restore")
    assert call("render_preview", max_side=320) == original
    call("library_back")


def video(call):
    cmd = call.command
    call("library_show", path="pair.jpg")
    assert cmd("livePhoto.play")["livePlaying"]
    frame = call("render_preview", max_side=160)
    assert struct.unpack(">II", frame[16:24]) == (160, 88)
    assert not cmd("livePhoto.stop")["livePlaying"]
    call("library_show", path=VIDEO)
    metadata = call("media_metadata")["metadata"]
    assert metadata["fps"] == 25 and metadata["codec"] == "avc1"
    assert (metadata["pixelWidth"], metadata["pixelHeight"]) == (320, 176)
    if call("doc_inspect")["document"]["playing"]:
        cmd("video.pause")
    assert cmd("video.seek", seconds=3)["seconds"] == 3
    assert cmd("video.play")["playing"]
    assert not cmd("video.pause")["playing"]
    assert cmd("video.mute", enabled=True)["muted"]
    volume = cmd("video.volume", level=0.5)
    assert not volume["muted"] and volume["volume"] == 0.5
    assert cmd("view.gyroPanel", enabled=True)["gyroPanel"]
    assert not cmd("gyro.enable", enabled=False)["stabilizationRequested"]
    assert cmd("gyro.draft", smooth=0.4)["gyroDraft"]["smooth"] == 0.4
    assert "gyroDraft" not in cmd("gyro.cancel")
    cmd("gyro.draft", smooth=0.3)
    assert cmd("gyro.apply")["gyro"]["smooth"] == 0.3
    assert cmd("gyro.set", smooth=0.5)["gyro"]["smooth"] == 0.5
    assert cmd("gyro.reset")["gyro"] is None
    call("render_preview", max_side=64)
    call("library_back")


def files(call, root):
    assert Path(call("agent_folders")["write"]).samefile(root)
    call("library_mkdir", path="roll")
    call("library_rename", path="roll", name="output")
    target = root / "output"
    assert target.is_dir()
    call("library_browse", folder="output")
    call("library_navigate", action="parent")
    assert Path(call("ui_inspect")["folder"]).samefile(root)
    document = call("doc_open", path="richexif.jpg")["document"]
    assert call("media_metadata")["metadata"]["cameraMake"]
    batch = call("command_batch", commands=[{"id":"image.flipH"}, {"id":"image.rotateRight"}])
    assert batch["completed"] == 2
    call("doc_save", path="output/photo.xmp")
    assert b"xmpmeta" in (target / "photo.xmp").read_bytes()
    call("doc_copy", path="output/copy.jpg")
    assert (target / "copy.jpg").read_bytes() == (root / "richexif.jpg").read_bytes()
    call("doc_export", path="output/photo.png")
    assert (target / "photo.png").read_bytes().startswith(PNG)
    call("doc_export", path="output/photo.png", rejected=True)
    assert not call("jobs_list")["jobs"]
    assert "No matching job" in call("job_cancel", id="missing", rejected=True)
    call("desktop_action", action="fullscreen", rejected=True)
    duplicate = call.command("image.duplicate")
    assert duplicate["duplicate"] and duplicate["id"] != document["id"]
    assert duplicate["id"] in {d["id"] for d in call("list_documents")["documents"]}
    before = documents(call)
    call("doc_close", doc=duplicate["id"], rejected=True)
    assert documents(call) == before
    call("doc_close", doc=duplicate["id"], force=True)
    assert documents(call) == before - {duplicate["id"]}
    call("doc_open", path="richexif.jpg")
    call.command("file.copyOriginal", path="output/second.jpg")
    call.command("file.export", path="output/second.png")
    assert (target / "second.jpg").read_bytes() == (target / "copy.jpg").read_bytes()
    assert (target / "second.png").read_bytes().startswith(PNG)
    call.command("file.save", path="output/second.xmp")
    assert b"xmpmeta" in (target / "second.xmp").read_bytes()
    copy = call.command("image.duplicate")
    before = documents(call)
    assert copy["id"] in before
    call.command("file.close", force=True)
    assert documents(call) == before - {copy["id"]}
    if not call("ui_inspect")["window"]:
        call("doc_select", doc=document["id"])
    else:
        call("doc_select", doc=document["id"], rejected=True)
        call("doc_close", doc=document["id"], rejected=True)
    call("doc_open", path="../outside.jpg", rejected=True)
    call("doc_export", path="../escape.png", rejected=True)
    assert not (root.parent / "escape.png").exists()


def protocol(call):
    for raw, code in (("{", -32700), ("[]", -32600), ("{}", -32600)):
        print(raw, file=call.stream, flush=True)
        reply = json.loads(call.receive())
        assert reply["id"] is None and reply["error"]["code"] == code
    call.rpc("unknown", -32601)
    call.rpc("resources/read", -32602, uri="app://unknown")
    for name, args in (("unknown", {}), ("doc_open", {}), ("doc_close", {"force": 1}),
                       ("library_list", {"limit": True}), ("doc_inspect", {"extra": 1}),
                       ("library_select", {"paths": [1]}), ("render_preview", {"max_side": 0})):
        call.rpc("tools/call", -32602, name=name, arguments=args)
    assert call.rpc("ping") == {}
    resources = call.rpc("resources/list")["resources"]
    assert {r["uri"] for r in resources} == {"app://document", "app://commands"}
    for uri, tool in (("app://document", "doc_inspect"), ("app://commands", "command_list")):
        item, = call.rpc("resources/read", uri=uri)["contents"]
        assert item["uri"] == uri and item["mimeType"] == "application/json"
        assert json.loads(item["text"]) == call(tool)


def documents(call):
    return {d["id"] for d in call("list_documents")["documents"]}


def active(call, expected):
    assert call("doc_inspect")["document"]["id"] == expected
    assert [d["id"] for d in call("list_documents")["documents"] if d["active"]] == [expected]


@contextlib.contextmanager
def isolated(binaries, tmp, reads, write=None, live=False):
    args = [binaries / "client", "mcp"]
    for root in reads:
        args.extend(["--automation-read-root", root])
    if write:
        args.extend(["--automation-write-root", write])
    with contextlib.ExitStack() as stack:
        directory = tmp / "isolated"
        if live:
            window = [binaries / "window", reads[0] if reads else "", write or ""]
            _, ready = stack.enter_context(process(window, directory))
            assert ready().strip() == "ready"
        else:
            args.append("--headless")
        streams = stack.enter_context(process(args, directory))
        call = MCP(*streams, version="2025-06-18")
        assert call("ui_inspect")["window"] == live
        yield call


def persistence(call, root, binaries):
    names = ["first.jpg", "second.jpg"]
    for i, name in enumerate(names):
        shutil.copyfile(FIXTURES / f"photo_0{i+2}.jpg", root / name)
    a, b = [call("doc_open", path=name)["document"]["id"] for name in names]
    assert a != b
    active(call, b)
    if not call("ui_inspect")["window"]:
        call("doc_select", doc=a)
        active(call, a)
        call("doc_select", doc=b)
    active(call, b)
    call("command_run", doc=a, id="image.rotateRight")
    call("command_run", doc=b, id="image.flipH")
    call("command_run", doc=a, id="edit.undo")
    assert not call("doc_inspect", doc=a)["document"]["dirty"]
    assert call("doc_inspect", doc=b)["document"]["flipH"]
    call("command_run", doc=a, id="edit.redo")
    active(call, b)
    call("doc_save", doc=a)
    assert call("doc_inspect", doc=b)["document"]["dirty"]
    call.command("file.save")
    previews = []
    for key in (a, b):
        assert not call("doc_inspect", doc=key)["document"]["dirty"]
        previews.append(call("render_preview", doc=key, max_side=128))
    with isolated(binaries, root.parent, [root], root) as fresh:
        for i, name in enumerate(names):
            d = fresh("doc_open", path=name)["document"]
            assert (d["rotation"], d["flipH"], d["dirty"]) == ((90, False, False), (0, True, False))[i]
            assert fresh("render_preview", max_side=128) == previews[i]
            assert (root / name).read_bytes() == (FIXTURES / f"photo_0{i+2}.jpg").read_bytes()
        fresh("doc_open", path=names[0])
        fresh.command("image.rotateRight")
        assert not fresh("doc_save")["document"]["dirty"]
    sidecar = root / "second.jpg.xmp"
    foreign = b'<x:xmpmeta xmlns:x="adobe:ns:meta/"/>'
    sidecar.write_bytes(foreign)
    call.command("image.flipH")
    call("doc_save", rejected=True)
    assert sidecar.read_bytes() == foreign and call("doc_inspect")["document"]["dirty"]
    with isolated(binaries, root.parent, [root], root) as reopened:
        assert reopened("doc_open", path=names[0])["document"]["rotation"] == 180
        reopened("doc_open", path=names[1])
        reopened.command("image.flipH")
        reopened("doc_save", path=sidecar.name, rejected=True)
        assert sidecar.read_bytes() == foreign
        reopened("doc_save", path="alternative.xmp")
        assert (root / "alternative.xmp").is_file()


def stripes(path, width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    row = b"\0" + b"\xff\0\0" * (width // 2) + b"\0\0\xff" * (width // 2)
    path.write_bytes(PNG + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(row * height)) + chunk(b"IEND", b""))


def pixels_and_cancel(call, root):
    stripes(root / "small.png", 80, 40)
    call("doc_open", path="small.png")
    call.command("image.flipH")
    call("doc_export", path="edited.png")
    call.command("file.export", path="command.png")
    for name in ("edited.png", "command.png"):
        bmp = root / "pixels.bmp"
        subprocess.run(["sips", "-s", "format", "bmp", root / name, "--out", bmp],
                       check=True, stdout=subprocess.DEVNULL)
        data = bmp.read_bytes()
        width, height = struct.unpack_from("<ii", data, 18)
        assert (width, abs(height)) == (80, 40), (width, height)
        offset = struct.unpack_from("<I", data, 10)[0]
        stride = struct.unpack_from("<H", data, 28)[0] // 8
        for x, channel in ((20, 0), (60, 2)):  # BMP stores blue first.
            start = offset + (20 * 80 + x) * stride
            pixel = data[start:start+3]
            assert pixel[channel] > 200 and pixel[2-channel] < 50, pixel
    stripes(root / "large.png", 3200, 2400)
    doc = call("doc_open", path="large.png")["document"]["id"]
    before = set(root.iterdir())
    request = next(call.ids)
    call.write(id=request, method="tools/call",
               params={"name": "doc_export", "arguments": {"path": "cancel.png"}})
    job, = call("jobs_list", doc=doc)["jobs"]
    assert job["operation"] == "doc_export" and job["doc"] == doc
    cancel = next(call.ids)
    call.write(id=cancel, method="tools/call",
               params={"name": "job_cancel", "arguments": {"id": job["id"]}})
    replies = {r["id"]: r["result"] for r in (json.loads(call.receive()) for _ in range(2))}
    assert json.loads(replies[cancel]["content"][0]["text"]) == {"cancelled": job["id"]}
    assert replies[request]["isError"] and "cancelled" in replies[request]["content"][0]["text"]
    assert not call("jobs_list")["jobs"] and set(root.iterdir()) == before
    call.tools.add("job_cancel")
    active(call, doc)


def permissions(binaries):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp).resolve()
        a, b, out = (base / name for name in ("a", "b", "out"))
        out.mkdir()
        for folder in (a, b):
            folder.mkdir()
            shutil.copyfile(FIXTURES / PHOTO, folder / PHOTO)
        for live in (False, True):
            folder_name = "live" if live else "headless"
            with isolated(binaries, base, [a], live=live) as read:
                read("doc_open", path=PHOTO)
                for tool, path in (("doc_save", "test.xmp"), ("doc_export", "test.png"),
                                   ("library_mkdir", "test")):
                    read.rpc("tools/call", -32602, name=tool, arguments={"path": path})
                assert list(a.iterdir()) == [a / PHOTO]
            with isolated(binaries, base, [], out, live=live) as write:
                write("library_mkdir", path=folder_name)
                assert (out / folder_name).is_dir()
                write("doc_open", path=str(a / PHOTO), rejected=True)
                write("library_list", folder=".", rejected=True)
        with isolated(binaries, base, [a, b], out) as both:
            rows = both("library_search", query=PHOTO)["items"]
            assert {Path(row["path"]).resolve() for row in rows} == {a / PHOTO, b / PHOTO}, rows
            ids = {both("doc_open", path=row["path"])["document"]["id"] for row in rows}
            assert len(ids) == 2
            both("doc_copy", path=PHOTO)
            assert (out / PHOTO).read_bytes() == (b / PHOTO).read_bytes()
            both("doc_open", path=str(out / PHOTO), rejected=True)
            (out / "escape").symlink_to(a)
            both("doc_export", path="escape/leak.png", rejected=True)
            assert not (a / "leak.png").exists()
    print("MCP permissions passed")


def invalid(call, tool, **arguments):
    return call.rpc("tools/call", -32602, name=tool, arguments=arguments)


def boundaries(call, root):
    call("library_browse", folder=".")
    call("library_navigate", action="clear")
    call("library_navigate", action="open", rejected=True)
    call("library_open", rejected=True)
    invalid(call, "library_show")
    call("library_show", path="missing.jpg", rejected=True)
    call("library_select", paths=["missing.jpg"], rejected=True)
    call("library_search", query="photo", folder="absent", rejected=True)
    call("import_scan", folder=str(root.parent), rejected=True)
    state = call("ui_inspect")
    for tool, args in (
        ("library_search", dict(query="x")), ("library_list", dict(offset=-1)),
        ("library_select", dict(paths=[PHOTO], mode="invalid")),
        ("library_select", dict(paths=[PHOTO] * 501)),
        ("library_navigate", dict(action="unknown")),
        ("ui_set", dict(bufferSeconds=3)), ("ui_set", dict(theme="bad")),
        ("command_batch", dict(commands=[{"id": "edit.undo"}] * 257)),
    ):
        invalid(call, tool, **args)
    assert call("ui_inspect") == state
    call("library_mkdir", path="occupied")
    call("library_mkdir", path="occupied", rejected=True)
    call("library_mkdir", path="other")
    invalid(call, "library_rename", path="occupied", name="../bad")
    call("library_rename", path="occupied", name="other", rejected=True)
    if state["window"]:
        call("library_navigate", folder="occupied", action="all", rejected=True)
        call("library_select", folder="occupied", paths=[], rejected=True)
    call("library_browse", folder="occupied")
    call("library_rename", path="occupied", name="new", rejected=True)
    assert (root / "occupied").is_dir() and not (root / "new").exists()
    call("library_browse", folder=".")
    for name in ("bad.jpg", "empty.mp4"):
        (root / name).touch()
        call("doc_open", path=name, rejected=True)
    call("doc_open", path="occupied", rejected=True)
    call("doc_inspect", doc="missing", rejected=True)
    doc = call("doc_open", path=VIDEO)["document"]
    for command, params in (("video.seek", {"seconds": -1}), ("video.volume", {"level": 2}),
                            ("view.zoom", {"factor": 0}), ("unknown", {})):
        call("command_run", id=command, params=params, rejected=True)
    for command, params in (("video.seek", {"seconds": True}), ("video.volume", {"level": False}),
                            ("view.zoom", {"factor": "1"}), ("video.mute", {"enabled": 1}),
                            ("image.crop", {}), ("image.flipH", {"extra": True})):
        invalid(call, "command_run", id=command, params=params)
    assert call("doc_inspect")["document"] == doc
    call("doc_open", path=PHOTO)
    call("command_run", id="video.play", rejected=True)
    call("command_run", id="livePhoto.play", rejected=True)
    invalid(call, "doc_copy", path="wrong.mov")
    call.rpc("tools/call", -32602, name="render_preview", arguments=[])
    call.rpc("tools/call", -32602, name="render_preview", _meta={"progressToken": True})
    assert not call("jobs_list")["jobs"]


def render_batch(call, root):
    stripes(root / "batch.png", 160, 80)
    doc = call("doc_open", path="batch.png")["document"]["id"]
    steps = [{"id": "image.crop", "params": dict(x=0, y=0, width=0.5, height=1)},
             {"id": "file.export", "params": {"path": "crop.jpg"}},
             {"id": "file.copyOriginal", "params": {"path": "original.png"}}]
    request = next(call.ids)
    call.write(id=request, method="tools/call", params={
        "name": "command_batch", "arguments": {"doc": doc, "commands": steps},
        "_meta": {"progressToken": "batch"},
    })
    progress = []
    while True:
        reply = json.loads(call.receive())
        if reply.get("method") != "notifications/progress":
            assert reply["id"] == request and not reply["result"].get("isError"), reply
            result = json.loads(reply["result"]["content"][0]["text"])
            break
        params = reply["params"]
        assert params["progressToken"] == "batch" and params["total"] == 100
        progress.append(params["progress"])
    assert progress and progress == sorted(set(progress)) and 0 <= progress[0] <= progress[-1] <= 100
    assert result["completed"] == 3 and not result["failed"], result.get("error")
    assert (root / "original.png").read_bytes() == (root / "batch.png").read_bytes()
    exported = (root / "crop.jpg").read_bytes()
    assert exported.startswith(b"\xff\xd8")
    call("doc_open", path="crop.jpg")
    assert struct.unpack(">II", call("render_preview", max_side=80)[16:24]) == (80, 80)
    for failure in (steps[1], {"id": "unknown"}):
        result = json.loads(call("command_batch", rejected=True, doc=doc, commands=[
            {"id": "image.rotateRight"}, failure, {"id": "image.flipH"}]))
        assert result["completed"] == result["failed"] == len(result["results"]) == 1
        assert result["error"]
        edited = call("doc_inspect", doc=doc)["document"]
        assert edited["rotation"] == 90 and not edited["flipH"]
        call("command_run", doc=doc, id="edit.undo")
    assert (root / "crop.jpg").read_bytes() == exported and not call("jobs_list")["jobs"]


def launch_errors(binaries):
    with tempfile.TemporaryDirectory() as tmp:
        cli = [binaries / "client", "mcp"]
        root = ["--automation-read-root", tmp]
        for args, message in (
            ([], "Supply --automation"), (["--automation-read-root"], "Missing value"),
            (["--when-closed", "bad"], "Expected launch"),
            (root + ["--server", "--headless"], "cannot be combined"),
            (root + ["--unknown", "x"], "Unexpected"),
            (["--automation-read-root", tmp + "/missing"], "Cannot open root"),
        ):
            result = subprocess.run(cli + args, input="", capture_output=True, text=True, timeout=10)
            assert result.returncode == 2 and message in result.stderr, result.stderr
        # Make the launch fallback fail before invoking macOS open, even with local app builds.
        cli[0] = shutil.copy2(cli[0], Path(tmp) / "client")
        with process(cli + root + ["--when-closed", "launch"], Path(tmp) / "endpoint") as streams:
            call = MCP(*streams)
            assert "No Spectrum.app" in call("doc_inspect", rejected=True)


def run(mode, binaries):
    with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
        discovery = Path(tmp) / "endpoint"
        root = Path(tmp).resolve() / "Media"
        root.mkdir()
        for name in (PHOTO, "photo_02.jpg", "photo_03.jpg", "photo_04.jpg", "photo_05.jpg", "richexif.jpg", VIDEO):
            shutil.copyfile(FIXTURES / name, root / name)
        shutil.copyfile(root / PHOTO, root / "pair.jpg")
        shutil.copyfile(root / VIDEO, root / "pair.MOV")
        args = [binaries / "client", "mcp", "--automation-read-root", root, "--automation-write-root", root]
        if mode == "live":
            _, ready = stack.enter_context(process([binaries / "window", root, root], discovery))
            assert ready().strip() == "ready"
        else:
            args.append("--headless")
        call = MCP(*stack.enter_context(process(args, discovery)))
        assert call("ui_inspect")["window"] == (mode == "live")
        commands = {c["id"] for c in call("command_list")["commands"]}
        for scenario in (library, photo, video):
            scenario(call)
            print(mode, scenario.__name__, "passed", flush=True)
        protocol(call)
        files(call, root)
        persistence(call, root, binaries)
        pixels_and_cancel(call, root)
        boundaries(call, root)
        render_batch(call, root)
        assert commands == call.commands, commands ^ call.commands
        missing = call.available - call.tools - call.rejections
        assert not missing, missing
        assert call.available - call.tools == ({"desktop_action", "doc_select"} if mode == "live"
                                                else {"desktop_action"})
        print(mode, "files passed;", len(call.commands), "commands;", len(call.tools),
              "tools succeeded; rejection only:", sorted(call.rejections - call.tools))


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions must be enabled")
    for mode in ("headless", "live"):
        run(mode, Path(sys.argv[1]))
    permissions(Path(sys.argv[1]))
    launch_errors(Path(sys.argv[1]))
