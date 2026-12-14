"""Tier 5 Harness replay using a local Core build and a temporary product home."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


def read_state_and_check_deadlines(path, slow):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(str(path))
        with client.makefile("rb") as stream:
            def call(request_id, method, **params):
                data = json.dumps(dict(id=request_id, type="req", method=method, params=params)).encode()
                client.sendall(len(data).to_bytes(4, "big") + data)
                size = int.from_bytes(stream.read(4), "big")
                assert 0 < size <= 262144
                reply = json.loads(stream.read(size))
                assert reply["id"] == request_id
                return reply

            hello = call(1, "hello", protocol="owo-ctl", protocol_version="2.0.0",
                         min_protocol_version="2.0.0", role="client",
                         client=dict(version="0.4.0", pid=os.getpid(), instance_id="test-client"))
            assert hello["ok"]
            state = call(3, "state.get", service_id="harness", key="summary")
            entries = state["result"]["entries"]
            assert len(entries) == 1
            expired = call(5, "service.call", service_id="harness", action="sync",
                           arguments={}, timeout_ms=100, deadline_unix_ms=1)
            assert expired["error"]["code"] == "TIMEOUT"
            if slow:
                late = call(7, "service.call", service_id="harness", action="sync",
                            arguments={}, timeout_ms=100)
                assert late["error"]["code"] == "TIMEOUT", late
            return entries[0]["payload"]["usage"]


def run_json(*args, request=None):
    return json.loads(subprocess.check_output(args, text=True, timeout=6, input=request))


def stop(process):
    process.terminate()
    process.wait(timeout=5)


def replay(root, core):
    tools = Path(__file__).resolve().parents[2]
    monitor = tools / "monitor/target/debug/owo-monitor"
    daemon = tools / "mcp/target/debug/owo-harness-mcp"
    cli = core / "owo"
    sock = root / "owod.sock"
    private = root / "control.sock"
    usage = root / "cache/usage.txt"
    usage.parent.mkdir()
    initial = "1700000000\t32\t3h\t5\t6d\t-1\n"
    usage.write_text(initial)
    sync = root / "owo-sync"
    marker = root / "effects"
    sync.write_text('#!/bin/sh\nset -eu\nsleep 0.4\necho sync >> "$OWO_HOME/effects"\n')
    sync.chmod(0o700)
    os.environ.update(HOME=str(root), OWO_HOME=str(root), OWO_CTL_SOCK=str(sock),
                      OWO_MONITOR_BIN=str(monitor), OWO_SYNC_BIN=str(sync),
                      OWO_HARNESS_SOCKET=str(private))
    os.environ.pop("OWO_DISABLE_HUB", None)
    expected = {tool["name"] for tool in run_json(daemon, "--print-tools")}

    def mcp(action):
        request = dict(jsonrpc="2.0", id=1, method="tools/call",
                       params=dict(name="owo_harness_" + action, arguments={}))
        reply = run_json(cli, "mcp", request=json.dumps(request) + "\n")
        return json.loads(reply["result"]["content"][0]["text"])

    def stable(snapshot):
        # Clocks, live process and hardware samples necessarily vary between reads.
        return {key: snapshot[key] for key in ("agent_usage", "source", "version", "keep_awake")}

    owner = subprocess.Popen([daemon])
    try:
        for epoch in (1, 2):
            broker = subprocess.Popen([core / "owod", "serve", "--socket", sock, "--data-dir", root])
            try:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    if sock.exists():
                        tools_list = run_json(cli, "mcp", "--list-tools")["tools"]
                        names = {t["name"] for t in tools_list if t["name"].startswith("owo_harness_")}
                        if names == expected:
                            break
                    time.sleep(0.05)
                else:
                    raise TimeoutError("broker-only Harness discovery failed")
                product = stable(run_json(monitor, "--snapshot"))
                human = stable(run_json(cli, "harness", "monitor_snapshot"))
                agent = stable(mcp("monitor_snapshot"))
                assert product == human == agent
                assert product != dict(agent, source="divergent")
                assert usage.read_text() == initial
                if epoch == 1:
                    assert not marker.exists()
                    assert run_json(cli, "harness", "sync")["ok"]
                    assert marker.read_text() == "sync\n"
                    assert mcp("sync")["ok"]
                    assert marker.read_text() == "sync\n" * 2
                state = read_state_and_check_deadlines(sock, epoch == 1)
                assert state["five_hour_pct"] == product["agent_usage"]["five_hour_pct"] == 32
                # Already-running work may complete after the deadline. Never replay it.
                time.sleep(0.6)
                assert marker.read_text() == "sync\n" * 3
                assert not private.exists() and owner.poll() is None
                print(json.dumps(dict(epoch=epoch, tools=len(names), monitor=product,
                                      published_pct=32, total_sync_effects=3, direct_socket=False)))
            finally:
                stop(broker)
    finally:
        stop(owner)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp" if sys.platform == "darwin" else "/tmp") as tmp:
        replay(Path(tmp), Path(sys.argv[1]).resolve())
