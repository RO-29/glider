import Darwin
import Foundation
import XCTest
@testable import GliderCore

final class BridgeAndIPCTests: XCTestCase {
    func testUnixSocketIPCRoundTripAndPermissions() throws {
        let sockPath = "/tmp/glider-test-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }

        let server = IPCServer(socketPath: sockPath) { req in
            return Data(req.reversed())
        }
        try server.start()
        defer { server.stop() }

        XCTAssertTrue(IPCClient.isServerAlive(socketPath: sockPath))

        let attrs = try FileManager.default.attributesOfItem(atPath: sockPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        let client = IPCClient(socketPath: sockPath)
        let small = Data("glider-ipc-hello".utf8)
        let smallReply = try client.send(small)
        XCTAssertEqual(smallReply, Data(small.reversed()))

        let large = Data(repeating: 0x5A, count: 140_000)
        let largeReply = try client.send(large)
        XCTAssertEqual(largeReply?.count, large.count)
    }

    func testSecondIPCServerStopDoesNotUnlinkActiveOwnerSocket() throws {
        let sockPath = "/tmp/glider-own-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }

        let owner = IPCServer(socketPath: sockPath) { req in req }
        try owner.start()
        defer { owner.stop() }

        let bystander = IPCServer(socketPath: sockPath) { req in req }
        try bystander.start()
        bystander.stop()

        XCTAssertTrue(IPCClient.isServerAlive(socketPath: sockPath))
    }

    func testMutatingRequestIsNotReplayedAfterMidFlightDisconnect() throws {
        let sockPath = "/tmp/glider-drop-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }

        // Bind a raw Unix socket that accepts one request and immediately closes without replying.
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = b }
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 4), 0)

        DispatchQueue.global().async {
            let cfd = Darwin.accept(listenFD, nil, nil)
            if cfd >= 0 {
                _ = try? IPCFraming.readFrame(fd: cfd)
                Darwin.close(cfd)
            }
        }

        let mutatingReq = Data(#"{"jsonrpc":"2.0","id":77,"method":"tools/call","params":{"name":"glider_act","arguments":{"actions":[{"id":"m1","op":"wait","ms":50}]}}}"#.utf8)
        let replyOpt = MCPServer.dispatchOverTransport(reqData: mutatingReq, socketPath: sockPath)
        let replyData = try XCTUnwrap(replyOpt)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: replyData) as? [String: Any])
        let err = try XCTUnwrap(obj["error"] as? [String: Any])
        XCTAssertEqual(err["code"] as? Int, -32001)

        // glider_close on a dropped GUI socket must ALSO return -32001 instead of falsely succeeding headless.
        DispatchQueue.global().async {
            let cfd = Darwin.accept(listenFD, nil, nil)
            if cfd >= 0 {
                _ = try? IPCFraming.readFrame(fd: cfd)
                Darwin.close(cfd)
            }
        }
        let closeReq = Data(#"{"jsonrpc":"2.0","id":78,"method":"tools/call","params":{"name":"glider_close","arguments":{}}}"#.utf8)
        let closeReply = try XCTUnwrap(MCPServer.dispatchOverTransport(reqData: closeReq, socketPath: sockPath))
        let closeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: closeReply) as? [String: Any])
        let closeErr = try XCTUnwrap(closeObj["error"] as? [String: Any])
        XCTAssertEqual(closeErr["code"] as? Int, -32001)

        // Omitted step IDs must be unique across requests so unrelated calls never collide on step_1.
        let a1 = try XCTUnwrap(MCPServer.decodeAction(["op": "wait", "ms": 10], fallbackIndex: 1))
        let a2 = try XCTUnwrap(MCPServer.decodeAction(["op": "wait", "ms": 10], fallbackIndex: 1))
        XCTAssertNotEqual(a1.id, a2.id)
    }

    func testMCPServerInitializeToolsListStatusStructuredActAndAnnotateDecode() async throws {
        let initReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let initOpt = await MCPServer.handleRequest(initReq)
        let initData = try XCTUnwrap(initOpt)
        let initObj = try XCTUnwrap(JSONSerialization.jsonObject(with: initData) as? [String: Any])
        let initResult = try XCTUnwrap(initObj["result"] as? [String: Any])
        XCTAssertEqual(initResult["protocolVersion"] as? String, "2024-11-05")

        let listReq = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#.utf8)
        let listOpt = await MCPServer.handleRequest(listReq)
        let listData = try XCTUnwrap(listOpt)
        let listObj = try XCTUnwrap(JSONSerialization.jsonObject(with: listData) as? [String: Any])
        let listResult = try XCTUnwrap(listObj["result"] as? [String: Any])
        let tools = try XCTUnwrap(listResult["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, [
            "glider_observe", "glider_act", "glider_annotate",
            "glider_status", "glider_undo", "glider_close",
            "glider_run_task", "glider_task_status", "glider_tasks",
            "glider_decide", "glider_point", "glider_stop", "glider_set_mode"
        ])

        let statusReq = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"glider_status","arguments":{}}}"#.utf8)
        let statusOpt = await MCPServer.handleRequest(statusReq)
        let statusData = try XCTUnwrap(statusOpt)
        let statusObj = try XCTUnwrap(JSONSerialization.jsonObject(with: statusData) as? [String: Any])
        let statusResult = try XCTUnwrap(statusObj["result"] as? [String: Any])
        XCTAssertNil(statusResult["isError"])

        let actReq = Data(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"glider_act","arguments":{"actions":[{"id":"w1","op":"wait","ms":15}],"return_frame":false}}}"#.utf8)
        let actOpt = await MCPServer.handleRequest(actReq)
        let actData = try XCTUnwrap(actOpt)
        let actObj = try XCTUnwrap(JSONSerialization.jsonObject(with: actData) as? [String: Any])
        let actResult = try XCTUnwrap(actObj["result"] as? [String: Any])
        let structured = try XCTUnwrap(actResult["structuredContent"] as? [String: Any])
        XCTAssertEqual(structured["user_took_control"] as? Bool, false)
        XCTAssertEqual(structured["status"] as? String, "completed")

        let decodedAnn = MCPServer.decodeAction([
            "id": "ann1",
            "op": "annotate",
            "annotation": [
                "kind": "box",
                "rect": ["x": 10, "y": 20, "w": 100, "h": 40],
                "label": "Click here"
            ]
        ], fallbackIndex: 0)
        XCTAssertEqual(decodedAnn?.op, .annotate)
        XCTAssertEqual(decodedAnn?.annotation?.kind, .box)
        XCTAssertEqual(decodedAnn?.annotation?.label, "Click here")
    }

    func testClaudeCodeNDJSONParserHandlesEOFWithoutNewlineAndErrors() throws {
        let payload = Data(#"{"type":"result","is_error":true,"result":"Permission denied","permission_denials":[{"tool_name":"mcp__glider__glider_act"}]}"#.utf8)
        let parsed = ClaudeCodeRunner.parseNDJSONPayload(payload)
        XCTAssertTrue(parsed.isError)
        XCTAssertEqual(parsed.result, "Permission denied")
        XCTAssertEqual(parsed.denials, ["mcp__glider__glider_act"])

        let cfgURL = try XCTUnwrap(ClaudeCodeRunner.writeTempMCPConfig(gliderExecutable: "/Applications/Glider.app/Contents/MacOS/Glider"))
        defer { try? FileManager.default.removeItem(at: cfgURL) }
        let attrs = try FileManager.default.attributesOfItem(atPath: cfgURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        let cliArgs = ClaudeCodeRunner.buildCLIArguments(
            prompt: "switch to first tab",
            mcpConfigPath: cfgURL.path,
            model: "sonnet"
        )
        XCTAssertTrue(cliArgs.contains("--strict-mcp-config"))
        XCTAssertTrue(cliArgs.contains("--no-session-persistence"))
        XCTAssertTrue(cliArgs.contains("--disable-slash-commands"))
        XCTAssertTrue(cliArgs.contains("--no-chrome"))
        XCTAssertTrue(cliArgs.contains("mcp__glider__*"))
    }

    func testIPCServerEmergencyCloseSucceedsUnderClientSaturationAndSchemaExposesSnapshotId() throws {
        let sockPath = "/tmp/glider-sat-\(UUID().uuidString.prefix(8)).sock"
        defer {
            try? FileManager.default.removeItem(atPath: sockPath)
            try? FileManager.default.removeItem(atPath: sockPath + ".lock")
        }

        let server = IPCServer(socketPath: sockPath, maxClients: 2) { req in
            if IPCServer.isEmergencyControlFrame(req) {
                return Data(#"{"jsonrpc":"2.0","id":99,"result":{"content":[{"type":"text","text":"closed"}]}}"#.utf8)
            }
            // Hold regular clients open to saturate all regular slots.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
        }
        try server.start()
        defer {
            server.stop()
        }

        let statusReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"glider_status","arguments":{}}}"#.utf8)
        let c1 = IPCClient(socketPath: sockPath, readTimeoutSeconds: 5)
        let c2 = IPCClient(socketPath: sockPath, readTimeoutSeconds: 5)
        defer { c1.close(); c2.close() }

        DispatchQueue.global().async { _ = try? c1.send(statusReq) }
        DispatchQueue.global().async { _ = try? c2.send(statusReq) }
        Thread.sleep(forTimeInterval: 0.12)

        // Regular request overflows priority-only slot and is closed immediately.
        let cRegular = IPCClient(socketPath: sockPath, readTimeoutSeconds: 3)
        defer { cRegular.close() }
        XCTAssertThrowsError(try cRegular.send(statusReq))

        // Emergency glider_close succeeds through reserved overflow slot.
        let closeReq = Data(#"{"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"glider_close","arguments":{}}}"#.utf8)
        let cEmergency = IPCClient(socketPath: sockPath, readTimeoutSeconds: 3)
        defer { cEmergency.close() }
        let reply = try XCTUnwrap(try cEmergency.send(closeReq))
        let text = String(decoding: reply, as: UTF8.self)
        XCTAssertTrue(text.contains("closed"))

        // Verify toolSchemas advertises snapshot_id on both batch level and per-action level.
        let actTool = try XCTUnwrap(MCPServer.toolSchemas.first { ($0["name"] as? String) == "glider_act" })
        let schema = try XCTUnwrap(actTool["inputSchema"] as? [String: Any])
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertNotNil(props["snapshot_id"])
        let actionsProp = try XCTUnwrap(props["actions"] as? [String: Any])
        let items = try XCTUnwrap(actionsProp["items"] as? [String: Any])
        let itemProps = try XCTUnwrap(items["properties"] as? [String: Any])
        XCTAssertNotNil(itemProps["snapshot_id"])
    }

    @MainActor
    func testAppAliasTypoAndPossessiveLocalCommandRouting() {
        XCTAssertTrue(SystemActions.isWithinOneEdit("vscoide", "vscode"))
        XCTAssertTrue(SystemActions.isWithinOneEdit("slakc", "slack"))
        XCTAssertFalse(SystemActions.isWithinOneEdit("vscode", "safari"))

        // Finder, Terminal, and Safari exist on every macOS system including CoreServices.
        XCTAssertTrue(SystemActions.canResolveApplication(named: "finder"))
        XCTAssertTrue(SystemActions.canResolveApplication(named: "terminal"))
        XCTAssertTrue(SystemActions.canResolveApplication(named: "system settings"))

        XCTAssertEqual(LocalCommandRouter.parse("open my finder"), .openApp("finder"))
        XCTAssertEqual(LocalCommandRouter.parse("launch my terminal"), .openApp("terminal"))
        XCTAssertEqual(LocalCommandRouter.parse("oen my safri"), .openApp("safri"))
        XCTAssertTrue(CommandBarController.isFocusIndependentCommand("open my finder"))

        // Multi-step and in-app UI phrases still pass through to Claude Code.
        XCTAssertNil(LocalCommandRouter.parse("open my settings"))
        XCTAssertNil(LocalCommandRouter.parse("open the first tab"))
        XCTAssertNil(LocalCommandRouter.parse("open terminal and run ls"))
    }
}
