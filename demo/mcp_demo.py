#!/usr/bin/env python3
"""Zero-dependency MCP 2024-11-05 client for testing and demonstrating Glider."""

import argparse
import base64
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


REQUIRED_TOOLS = {
    "glider_observe": {"include_image", "som", "window_id", "zoom_cursor", "zoom_rect"},
    "glider_act": {"actions", "snapshot_id", "remove", "stop", "return_frame"},
    "glider_annotate": {"clear", "append", "annotations", "guide_steps", "toast"},
    "glider_status": set(),
    "glider_undo": set(),
    "glider_close": set(),
}


class MCPClient:
    def __init__(self, binary_path: str) -> None:
        env = dict(os.environ)
        env.pop("GLIDER_ALLOW_HEADLESS", None)
        self.proc = subprocess.Popen(
            [binary_path, "--mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
        )
        self._next_id = 1
        self._pending: Dict[int, "queue.Queue[Dict[str, Any]]"] = {}
        self._lock = threading.Lock()
        self._stderr_lines: List[str] = []
        self._reader = threading.Thread(target=self._read_stdout, daemon=True)
        self._err_reader = threading.Thread(target=self._read_stderr, daemon=True)
        self._reader.start()
        self._err_reader.start()

    def _read_stdout(self) -> None:
        assert self.proc.stdout is not None
        for raw in self.proc.stdout:
            line = raw.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            msg_id = msg.get("id")
            if isinstance(msg_id, int):
                with self._lock:
                    q = self._pending.get(msg_id)
                if q is not None:
                    q.put(msg)

    def _read_stderr(self) -> None:
        assert self.proc.stderr is not None
        for raw in self.proc.stderr:
            line = raw.strip()
            if line:
                self._stderr_lines.append(line)

    def send_notification(self, method: str, params: Optional[Dict[str, Any]] = None) -> None:
        payload: Dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            payload["params"] = params
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        self.proc.stdin.flush()

    def request(self, method: str, params: Dict[str, Any], timeout: float = 20.0) -> Dict[str, Any]:
        with self._lock:
            req_id = self._next_id
            self._next_id += 1
            q: "queue.Queue[Dict[str, Any]]" = queue.Queue(maxsize=1)
            self._pending[req_id] = q

        payload = {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        self.proc.stdin.flush()

        try:
            resp = q.get(timeout=timeout)
        except queue.Empty as exc:
            raise TimeoutError(f"Timed out after {timeout:.0f}s waiting for {method} (id={req_id})") from exc
        finally:
            with self._lock:
                self._pending.pop(req_id, None)

        if "error" in resp:
            err = resp["error"]
            raise RuntimeError(f"JSON-RPC error {err.get('code')}: {err.get('message')}")
        return resp["result"]

    def call_tool(self, name: str, arguments: Dict[str, Any], timeout: float = 30.0) -> Dict[str, Any]:
        return self.request("tools/call", {"name": name, "arguments": arguments}, timeout=timeout)

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            self.proc.wait(timeout=3)


def extract_text(tool_result: Dict[str, Any]) -> str:
    parts = []
    for block in tool_result.get("content", []):
        if block.get("type") == "text":
            parts.append(block.get("text", ""))
    return "\n".join(parts)


def extract_image(tool_result: Dict[str, Any]) -> Optional[Tuple[str, bytes]]:
    for block in tool_result.get("content", []):
        if block.get("type") == "image" and block.get("data"):
            mime = block.get("mimeType", "image/jpeg")
            return mime, base64.b64decode(block["data"])
    return None


def parse_status(status_text: str) -> Dict[str, str]:
    parsed: Dict[str, str] = {}
    for line in status_text.splitlines():
        if line.startswith("GUI Live IPC:"):
            parsed["ipc"] = line.split(":", 1)[1].strip()
        elif line.startswith("Batch Status:"):
            parsed["batch"] = line.split(":", 1)[1].strip()
        elif line.startswith("Permissions:"):
            for pair in line.split(":", 1)[1].strip().split():
                if "=" in pair:
                    k, v = pair.split("=", 1)
                    parsed[k] = v
        elif line.startswith("Undo Available:"):
            parsed["undo"] = line.split(":", 1)[1].strip()
    return parsed


def find_element_id(catalog_text: str, label_substring: str) -> Optional[int]:
    target = label_substring.lower()
    in_elements = False
    for line in catalog_text.splitlines():
        if line.startswith("Elements"):
            in_elements = True
            continue
        if not in_elements:
            continue
        match = re.match(r"^\s*#(\d+)\s+(.*)$", line)
        if match and target in match.group(2).lower():
            return int(match.group(1))
    return None


def run_protocol_check(client: MCPClient) -> Dict[str, str]:
    init = client.request(
        "initialize",
        {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "glider-demo", "version": "1.0.0"},
        },
    )
    if init.get("protocolVersion") != "2024-11-05":
        raise AssertionError(f"Unexpected protocolVersion: {init.get('protocolVersion')}")
    server_info = init.get("serverInfo", {})
    if server_info.get("name") != "glider":
        raise AssertionError(f"Unexpected server name: {server_info}")
    print(f"PASS  MCP initialize (server={server_info.get('name')} v{server_info.get('version')})")
    print("PASS  Protocol 2024-11-05")

    client.send_notification("notifications/initialized")

    ping_res = client.request("ping", {})
    if not isinstance(ping_res, dict):
        raise AssertionError(f"Unexpected ping result: {ping_res}")
    print("PASS  Ping")

    tools_res = client.request("tools/list", {})
    tools = {t["name"]: t for t in tools_res.get("tools", [])}
    missing = set(REQUIRED_TOOLS.keys()) - set(tools.keys())
    if missing:
        raise AssertionError(f"Missing MCP tools: {sorted(missing)}")
    print("PASS  Six required tools")

    for name, expected_props in REQUIRED_TOOLS.items():
        props = set(tools[name].get("inputSchema", {}).get("properties", {}).keys())
        missing_props = expected_props - props
        if missing_props:
            raise AssertionError(f"Tool {name} missing schema properties: {sorted(missing_props)}")
    print("PASS  Tool schemas")

    status_res = client.call_tool("glider_status", {})
    if status_res.get("isError"):
        raise AssertionError(f"glider_status returned error: {extract_text(status_res)}")
    status_text = extract_text(status_res)
    if "Recent Logs:" in status_text:
        raise AssertionError("glider_status unexpectedly exposed Recent Logs")
    parsed = parse_status(status_text)
    print(
        "PASS  Status response "
        f"(gui_ipc={parsed.get('ipc', 'unknown')}, "
        f"accessibility={parsed.get('accessibility', '?')}, "
        f"screenRecording={parsed.get('screenRecording', '?')}, "
        f"eventTap={parsed.get('eventTap', '?')})"
    )
    return parsed


def run_live_demo(client: MCPClient, sandbox_path: Path, save_screenshot: bool, out_dir: Path) -> None:
    status = run_protocol_check(client)
    print()

    if status.get("ipc") != "connected":
        print("Live demo requires Glider.app running in the menu bar.")
        print("Start it with: open /Applications/Glider.app")
        sys.exit(1)

    for perm in ("accessibility", "screenRecording", "eventTap"):
        if status.get(perm) != "true":
            print(f"Live demo requires {perm}=true in Glider Settings (System Settings > Privacy & Security).")
            sys.exit(1)

    if not status.get("batch", "").startswith("idle"):
        print(f"Refusing to run demo while another batch is active or held ({status.get('batch')}).")
        sys.exit(1)

    print("Live Desktop Demo")
    print("- Controls your real mouse and keyboard inside the local sandbox page.")
    print("- Close sensitive windows before continuing. Press Option+Esc at any time to stop.")
    input("Press Enter to open the local sandbox page and start...")

    # Open sandbox.html in Safari when available, falling back to default browser.
    opened = subprocess.run(["open", "-a", "Safari", str(sandbox_path)], check=False)
    if opened.returncode != 0:
        subprocess.run(["open", str(sandbox_path)], check=True)
    time.sleep(1.5)

    print("\n[1/6] Observing sandbox via glider_observe (approve the Glider prompt if asked)...")
    obs1 = client.call_tool(
        "glider_observe",
        {"include_image": True, "som": True, "max_elements": 120, "max_width": 1600},
        timeout=45.0,
    )
    if obs1.get("isError"):
        raise RuntimeError(extract_text(obs1))

    obs1_text = extract_text(obs1)
    structured1 = obs1.get("structuredContent", {})
    print(
        f"      snapshot_id={structured1.get('snapshot_id')} "
        f"elements={structured1.get('element_count')}"
    )

    print("\n[2/6] Drawing live on-screen annotations (no clicks)...")
    ann = client.call_tool(
        "glider_annotate",
        {
            "clear": True,
            "annotations": [
                {
                    "kind": "spotlight",
                    "target": "Demo Task Name",
                    "label": "1. Enter a task",
                    "color": "#38BDF8",
                    "ttl_seconds": 6,
                },
                {
                    "kind": "box",
                    "target": "Add Demo Task",
                    "label": "2. Add the task",
                    "color": "#10B981",
                    "ttl_seconds": 6,
                },
            ],
        },
    )
    print(f"      {extract_text(ann)}")
    time.sleep(2.0)

    print("\n[3/6] Starting a 3-step interactive on-screen guide...")
    guide = client.call_tool(
        "glider_annotate",
        {
            "clear": True,
            "guide_steps": [
                {
                    "title": "Enter a task",
                    "detail": "Glider locates this text field by its accessible label.",
                    "target": "Demo Task Name",
                },
                {
                    "title": "Add the task",
                    "detail": "Glider executes multiple steps in one batch.",
                    "target": "Add Demo Task",
                },
                {
                    "title": "Review a sensitive action",
                    "detail": "SafetyGate pauses for confirmation on destructive controls.",
                    "target": "Delete Production Database",
                },
            ],
        },
    )
    print(f"      {extract_text(guide)}")
    input("      Try Next / Exit on the bottom pill, then press Enter to continue...")

    client.call_tool("glider_annotate", {"clear": True})

    print("\n[4/6] Running a real multi-step batch via glider_act...")
    obs2 = client.call_tool(
        "glider_observe",
        {"include_image": False, "som": False, "max_elements": 120},
    )
    if obs2.get("isError"):
        raise RuntimeError(extract_text(obs2))
    obs2_text = extract_text(obs2)
    snapshot_id = obs2.get("structuredContent", {}).get("snapshot_id", "")
    task_field_id = find_element_id(obs2_text, "Demo Task Name")

    focus_step: Dict[str, Any] = {"id": "focus_task", "op": "click"}
    if task_field_id is not None:
        focus_step["element_id"] = task_field_id
    else:
        focus_step["target"] = "Demo Task Name"

    batch_args: Dict[str, Any] = {
        "actions": [
            focus_step,
            {"id": "enter_task", "op": "type", "text": "Explore Glider", "clear_first": True},
            {
                "id": "add_task",
                "op": "click",
                "target": "Add Demo Task",
                "role": "Button",
                "expect_change": True,
                "timeout_ms": 3000,
            },
            {"id": "settle", "op": "wait_settle", "timeout_ms": 3000},
        ],
        "return_frame": True,
        "som": True,
    }
    if snapshot_id:
        batch_args["snapshot_id"] = snapshot_id

    act_res = client.call_tool("glider_act", batch_args, timeout=30.0)
    act_state = act_res.get("structuredContent", {})
    print(
        f"      status={act_state.get('status')} "
        f"user_took_control={act_state.get('user_took_control')} "
        f"queued={act_state.get('queued_ids')}"
    )
    if act_state.get("status") != "completed":
        print(f"      Batch did not complete: {extract_text(act_res)}")
        client.call_tool("glider_close", {})
        sys.exit(1)

    print("\n[5/6] Verifying result and Privacy Shield redaction...")
    obs3 = client.call_tool(
        "glider_observe",
        {"include_image": True, "som": False, "max_elements": 120, "max_width": 1600},
    )
    obs3_text = extract_text(obs3)
    synthetic_token = "gh" + "p_" + ("A" * 36)
    task_found = "Explore Glider" in obs3_text
    token_leaked = synthetic_token in obs3_text
    print(f"      Task 'Explore Glider' visible: {task_found}")
    print(f"      Synthetic token leaked in catalog text: {token_leaked}")
    img = extract_image(obs3)
    if img and save_screenshot:
        mime, raw_bytes = img
        ext = "png" if "png" in mime else "jpg"
        out_dir.mkdir(parents=True, exist_ok=True)
        out_file = out_dir / f"sandbox-redacted.{ext}"
        out_file.write_bytes(raw_bytes)
        print(f"      Saved redacted screenshot to {out_file}")

    print("\n[6/6] Testing SafetyGate confirmation on 'Delete Production Database'...")
    print("      Click Deny on the bottom Glider confirmation card when it appears.")
    safety_res = client.call_tool(
        "glider_act",
        {
            "actions": [
                {
                    "id": "safety_demo",
                    "op": "click",
                    "target": "Delete Production Database",
                    "role": "Button",
                }
            ],
            "return_frame": False,
        },
        timeout=35.0,
    )
    safety_state = safety_res.get("structuredContent", {})
    print(
        f"      SafetyGate outcome: status={safety_state.get('status')} "
        f"held_id={safety_state.get('held_id')} "
        f"user_took_control={safety_state.get('user_took_control')}"
    )

    client.call_tool("glider_close", {})
    print("\nLive demo complete. Overlays and session approvals cleared.")


def main() -> None:
    parser = argparse.ArgumentParser(description="Run the Glider MCP protocol check or live sandbox demo.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--protocol-check", action="store_true", help="Verify MCP handshake, schemas, and status only.")
    mode.add_argument("--live", action="store_true", help="Run the full interactive desktop demo on demo/sandbox.html.")
    parser.add_argument("--binary", required=True, help="Path to Glider executable.")
    parser.add_argument("--sandbox", required=True, help="Path to demo/sandbox.html.")
    parser.add_argument("--save-screenshot", action="store_true", help="Save the redacted observation image to demo/out/.")
    args = parser.parse_args()

    client = MCPClient(args.binary)
    try:
        if args.live:
            out_dir = Path(args.sandbox).resolve().parent / "out"
            run_live_demo(client, Path(args.sandbox).resolve(), args.save_screenshot, out_dir)
        else:
            run_protocol_check(client)
            print("\nProtocol check complete. No desktop actions requested.")
    finally:
        client.close()


if __name__ == "__main__":
    main()
