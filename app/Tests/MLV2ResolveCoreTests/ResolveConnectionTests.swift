// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import MLV2ResolveCore

final class ResolveConnectionTests: XCTestCase {
    func testLiveConnectionWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["MLV2RESOLVE_LIVE_CHECK"] == "1" else {
            throw XCTSkip("Opt-in read-only check against the running Resolve instance")
        }
        let output = try await ResolveDesqueeze.fuscriptRunner(timeout: 5)("""
        local r = Resolve()
        if r then
          print('LIVE_CONNECTED')
          local p = r:GetProjectManager():GetCurrentProject()
          print('LIVE_PROJECT=' .. (p and p:GetName() or 'NONE'))
        else print('LIVE_NO_RESOLVE') end
        """)
        print(output)
        XCTAssertTrue(output.contains("LIVE_CONNECTED"), output)
    }

    /// Simulate the observed Resolve failure inside the real Lua interpreter:
    /// default/loopback discovery fails, but this Mac's explicit address works.
    func testRunnerFallsBackWhenDefaultDiscoveryReturnsNil() throws {
        let output = try runFixture("""
        local hosts = {}
        function Resolve(ip)
          hosts[#hosts+1] = ip or 'default'
          if ip and ip ~= '127.0.0.1' and ip ~= 'localhost' then return { marker = 'local' } end
        end
        """, script: """
        local r = Resolve()
        assert(r and r.marker == 'local', 'default discovery needs a local interface fallback')
        assert(hosts[1] == 'default', 'normal discovery must be attempted first')
        print('LOCAL_FALLBACK_VERIFIED')
        """)
        XCTAssertTrue(output.contains("LOCAL_FALLBACK_VERIFIED"), output)
    }

    func testRunnerPreservesDefaultAndExplicitConnections() throws {
        let output = try runFixture("""
        local calls = 0
        function Resolve(ip)
          calls = calls + 1
          return { host = ip or 'default' }
        end
        """, script: """
        assert(Resolve().host == 'default')
        assert(calls == 1, 'successful default discovery must not try other addresses')
        assert(Resolve('explicit-host').host == 'explicit-host')
        assert(calls == 2, 'explicit connections must not be redirected')
        print('EXISTING_CONNECTIONS_VERIFIED')
        """)
        XCTAssertTrue(output.contains("EXISTING_CONNECTIONS_VERIFIED"), output)
    }

    private func runFixture(_ fixture: String, script: String) throws -> String {
        guard let interpreter = ResolveDesqueeze.fuscriptURL() else { throw XCTSkip("Resolve Lua interpreter not installed") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixtureURL = dir.appendingPathComponent("fixture.lua")
        try (fixture + "\n").write(to: fixtureURL, atomically: true, encoding: .utf8)
        let executable = dir.appendingPathComponent("fuscript")
        // The fixture is evaluated before the script supplied by the runner.
        let quote: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        try """
        #!/bin/sh
        cat \(quote(fixtureURL.path)) "$3" > \(quote(dir.appendingPathComponent("combined.lua").path))
        exec \(quote(interpreter.path)) -l lua \(quote(dir.appendingPathComponent("combined.lua").path))
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return try ResolveDesqueeze.runProcess(executable, script: script, timeout: 5, localAddresses: ["192.0.2.10"])
    }
}
