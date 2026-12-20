"""Probe the built app in its default background mode through the CLI."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from mcp_session import FIXTURES, MCP, PHOTO, process


def main(app, client):
    with tempfile.TemporaryDirectory(prefix="spectrum-mcp-") as tmp:
        sandbox = Path(tmp)
        directory = sandbox / "connection"
        args = [app, "--userdir", sandbox]
        subprocess.run([*args, "--disable-mcp"], check=True, timeout=10)
        assert not directory.exists(), "Disabled MCP must not create a listener"
        assert not (sandbox / "Agents").exists()
        media = sandbox / "Agents"
        media.mkdir()
        shutil.copyfile(FIXTURES / PHOTO, media / PHOTO)
        print("Launching Spectrum with default MCP + headless in an isolated directory", flush=True)
        with subprocess.Popen(args, stdin=subprocess.DEVNULL) as desktop:
            try:
                record = directory / "agent-connection.json"
                deadline = time.monotonic() + 25
                while not record.is_file():
                    if desktop.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError("Spectrum did not publish its Live MCP endpoint")
                    time.sleep(0.1)
                if json.loads(record.read_text())["pid"] != desktop.pid:
                    raise RuntimeError("Unexpected Live endpoint owner")
                cli = [client, "mcp", "--automation-read-root", media,
                       "--automation-write-root", media]
                with process(cli, directory) as streams:
                    call = MCP(*streams)
                    assert call("ui_inspect")["window"] is False
                    call("desktop_action", action="fullscreen", rejected=True)
                    assert Path(call("agent_folders")["write"]).samefile(media)
                    call("doc_open", path=PHOTO)
                    original = call("render_preview", max_side=96)
                    assert call.command("image.rotateRight")["rotation"] == 90
                    assert call("render_preview", max_side=96) != original
                    assert not call.command("edit.undo")["dirty"]
                    assert call("render_preview", max_side=96) == original
                    print("CLI → MCP → background Spectrum passed", flush=True)
            finally:
                if desktop.poll() is None:
                    desktop.terminate()
                    try:
                        desktop.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        desktop.kill()
                        raise
        assert desktop.returncode == 0
        assert not record.exists() and not (directory / "agent-control.token").exists()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions must be enabled")
    main(*sys.argv[1:])
