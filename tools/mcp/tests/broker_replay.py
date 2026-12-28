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
            payload = entries[0]["payload"]
            assert "usage_status" in payload
            assert "sessions_status" in payload
            assert "config_revision" in payload
            expired = call(5, "service.call", service_id="harness", action="sync",
                           arguments={}, timeout_ms=100, deadline_unix_ms=1)
            assert expired["error"]["code"] == "TIMEOUT"
            if slow:
                late = call(7, "service.call", service_id="harness", action="sync",
                            arguments={}, timeout_ms=100)
                assert late["error"]["code"] == "TIMEOUT", late
            return payload["usage"]


def run_json(*args, request=None):
    return json.loads(subprocess.check_output(args, text=True, timeout=6, input=request))


def stop(process):
    process.terminate()
    process.wait(timeout=5)


def replay(root, core):
    repo_root = Path(__file__).resolve().parents[3]
    monitor = repo_root / "target/debug/owo-monitor"
    daemon = repo_root / "target/debug/owo-harness-mcp"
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
        sources = snapshot.get("sources") or {}
        return {
            "agent_usage": snapshot["agent_usage"],
            "source": snapshot["source"],
            "version": snapshot["version"],
            "keep_awake": snapshot["keep_awake"],
            "usage_status": (sources.get("usage") or {}).get("status"),
            "sessions_status": (sources.get("sessions") or {}).get("status"),
            "disk_status": (sources.get("disk_by_project") or {}).get("status"),
        }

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
                raw_snapshot = run_json(monitor, "--snapshot")
                assert raw_snapshot["sources"]["sessions"]["status"] in ("ok", "unconfigured")
                assert raw_snapshot["sources"]["disk_by_project"]["status"] in ("ok", "timed_out", "unavailable")
                assert raw_snapshot["sources"]["usage"]["status"] in ("ok", "stale", "missing", "unreadable")
                product = stable(raw_snapshot)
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
                # Epoch 1 leaves 3 baseline syncs; epoch 2 must not add effects after drain.
                expected_effects = 3 if epoch == 1 else 4
                assert marker.read_text() == "sync\n" * expected_effects
                if epoch == 1:
                    deadline = int(time.time() * 1000) + 30_000
                    def broker_call(request_id, method, **params):
                        with socket.socket(socket.AF_UNIX) as client:
                            client.settimeout(5)
                            client.connect(str(sock))
                            with client.makefile("rb") as stream:
                                hello = dict(id=1, type="req", method="hello", params=dict(
                                    protocol="owo-ctl", protocol_version="2.0.0",
                                    min_protocol_version="2.0.0", role="client",
                                    client=dict(version="0.4.0", pid=os.getpid(), instance_id="idem-client")))
                                data = json.dumps(hello).encode()
                                client.sendall(len(data).to_bytes(4, "big") + data)
                                size = int.from_bytes(stream.read(4), "big")
                                hello_reply = json.loads(stream.read(size))
                                assert hello_reply["ok"]
                                req = dict(id=request_id, type="req", method=method, params=params)
                                data = json.dumps(req).encode()
                                client.sendall(len(data).to_bytes(4, "big") + data)
                                size = int.from_bytes(stream.read(4), "big")
                                return json.loads(stream.read(size))

                    first = broker_call(11, "service.call", service_id="harness", action="sync",
                                        arguments={"dry_run": True}, timeout_ms=5000,
                                        deadline_unix_ms=deadline, idempotency_key="replay-1")
                    assert first["ok"], first
                    expected_effects += 1
                    time.sleep(0.6)
                    assert marker.read_text() == "sync\n" * expected_effects
                    replayed = broker_call(13, "service.call", service_id="harness", action="sync",
                                           arguments={"dry_run": True}, timeout_ms=5000,
                                           deadline_unix_ms=deadline, idempotency_key="replay-1")
                    assert replayed["ok"], replayed
                    time.sleep(0.6)
                    assert marker.read_text() == "sync\n" * expected_effects
                    conflict = broker_call(15, "service.call", service_id="harness", action="sync",
                                           arguments={"doctor": True}, timeout_ms=5000,
                                           deadline_unix_ms=deadline, idempotency_key="replay-1")
                    assert conflict["error"]["code"] == "CONFLICT", conflict
                    time.sleep(0.6)
                    assert marker.read_text() == "sync\n" * expected_effects
                    # Client owod.sock cannot invoke hub-to-product update.drain.
                    drain_from_client = broker_call(17, "update.drain", target_version="0.2.0",
                                                    deadline_ms=2000)
                    assert drain_from_client["error"]["code"] == "METHOD_NOT_FOUND", drain_from_client
                assert not private.exists() and owner.poll() is None
                print(json.dumps(dict(epoch=epoch, tools=len(names), monitor=product,
                                      published_pct=32, total_sync_effects=expected_effects,
                                      direct_socket=False)))
            finally:
                stop(broker)
    finally:
        stop(owner)


class FrameSock:
    def __init__(self, conn):
        self.conn = conn
        self.buf = b""

    def write(self, payload):
        data = json.dumps(payload).encode()
        self.conn.sendall(len(data).to_bytes(4, "big") + data)

    def read(self):
        while len(self.buf) < 4:
            chunk = self.conn.recv(4096)
            assert chunk, "hub connection closed"
            self.buf += chunk
        size = int.from_bytes(self.buf[:4], "big")
        assert 0 < size <= 262144
        while len(self.buf) < 4 + size:
            chunk = self.conn.recv(4096)
            assert chunk, "hub connection closed"
            self.buf += chunk
        payload = json.loads(self.buf[4:4 + size])
        self.buf = self.buf[4 + size:]
        return payload


def replay_drain(root):
    """Prove update.drain refusal on the product connection owod uses."""
    repo_root = Path(__file__).resolve().parents[3]
    monitor = repo_root / "target/debug/owo-monitor"
    daemon = repo_root / "target/debug/owo-harness-mcp"
    sock = root / "owod.sock"
    marker = root / "effects"
    usage = root / "cache/usage.txt"
    usage.parent.mkdir()
    usage.write_text("1700000000\t32\t3h\t5\t6d\t-1\n")
    sync = root / "owo-sync"
    sync.write_text('#!/bin/sh\nset -eu\necho sync >> "$OWO_HOME/effects"\n')
    sync.chmod(0o700)
    os.environ.update(HOME=str(root), OWO_HOME=str(root), OWO_CTL_SOCK=str(sock),
                      OWO_MONITOR_BIN=str(monitor), OWO_SYNC_BIN=str(sync))
    os.environ.pop("OWO_DISABLE_HUB", None)

    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(sock))
    os.chmod(sock, 0o600)
    listener.listen(8)
    listener.settimeout(8)
    owner = subprocess.Popen([daemon])
    conn = None
    stream = None
    hello_result = dict(
        protocol="owo-ctl", negotiated_protocol_version="2.0.0",
        server_protocol_version="2.0.0", server_min_protocol_version="2.0.0",
        protocol_compat="current", daemon_version="2.0.0",
        session_id="ses_9f2a4c8e1b0d7f3a", max_frame_bytes=262144,
        ping_interval_ms=15000, idle_timeout_ms=45000,
        capabilities=["command.invoke"],
        snapshot=dict(config_rev=1))
    try:
        accept_deadline = time.monotonic() + 8
        while time.monotonic() < accept_deadline:
            candidate, _ = listener.accept()
            candidate.settimeout(5)
            candidate_stream = FrameSock(candidate)
            hello = candidate_stream.read()
            assert hello["method"] == "hello", hello
            candidate_stream.write(dict(type="res", id=hello["id"], ok=True, result=hello_result))
            params = hello.get("params") or {}
            client = params.get("client") or {}
            if params.get("role") == "product" and client.get("service_id") == "harness":
                conn = candidate
                stream = candidate_stream
                break
            candidate.close()
        assert stream is not None, "harness product did not register on mock hub"
        registered = False
        published = False
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline and not (registered and published):
            frame = stream.read()
            if frame.get("type") == "req" and frame.get("method") == "service.register":
                stream.write(dict(type="res", id=frame["id"], ok=True, result=dict(
                    registered=True, service_id="harness", registry_rev=1)))
                registered = True
            elif frame.get("type") == "notify" and frame.get("method") == "state.publish":
                published = True
        assert registered and published

        stream.write(dict(type="req", id=2, method="update.drain",
                          params=dict(target_version="0.2.0", deadline_ms=2000)))
        drained = None
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            frame = stream.read()
            if frame.get("type") == "res" and frame.get("id") == 2:
                drained = frame
                break
        assert drained and drained.get("ok"), drained

        call_deadline = int(time.time() * 1000) + 30_000
        stream.write(dict(type="req", id=4, method="service.call", params=dict(
            service_id="harness", action="sync", arguments={"dry_run": True},
            timeout_ms=5000, call_stack=["harness"], deadline_unix_ms=call_deadline,
            idempotency_key="drain-1")))
        refused = None
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            frame = stream.read()
            if frame.get("type") == "res" and frame.get("id") == 4:
                refused = frame
                break
        assert refused and refused["error"]["code"] == "UNAVAILABLE", refused
        assert not marker.exists()

        stream.write(dict(type="req", id=6, method="service.call", params=dict(
            service_id="harness", action="info", arguments={},
            timeout_ms=5000, call_stack=["harness"], deadline_unix_ms=call_deadline)))
        info = None
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            frame = stream.read()
            if frame.get("type") == "res" and frame.get("id") == 6:
                info = frame
                break
        assert info and info.get("ok"), info
        print(json.dumps(dict(drain="unavailable", read_only="ok", effects=0,
                              substitution="mock-owod-product-connection")))
        conn.close()
    finally:
        stop(owner)
        listener.close()


if __name__ == "__main__":
    core = Path(sys.argv[1]).resolve()
    tmp_root = "/private/tmp" if sys.platform == "darwin" else "/tmp"
    with tempfile.TemporaryDirectory(dir=tmp_root) as tmp:
        replay(Path(tmp), core)
    with tempfile.TemporaryDirectory(dir=tmp_root) as tmp:
        replay_drain(Path(tmp))
