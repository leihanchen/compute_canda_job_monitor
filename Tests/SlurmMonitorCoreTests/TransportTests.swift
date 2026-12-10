import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Testing
@testable import SlurmMonitorCore

@Test(arguments: [false, true])
func sharedSSHLoginRemovesStaleSocketAndOnlyDeadHolder(holderIsLive: Bool) async throws {
    let fixture = try ControlSocketFixture()
    defer { fixture.remove() }
    let socket = try fixture.bindSocket()
    close(socket)
    let pid = holderIsLive ? getpid() : pid_t.max
    try "\(pid)\n".write(to: fixture.holderURL, atomically: true, encoding: .utf8)
    let transport = SharedSSHTransport(alias: "smon-fir", configPath: fixture.configURL.path)

    await transport.removeStaleControlSocket()

    #expect(!FileManager.default.fileExists(atPath: fixture.socketURL.path))
    #expect(FileManager.default.fileExists(atPath: fixture.holderURL.path) == holderIsLive)
}

@Test(arguments: [false, true])
func sharedSSHLoginPreservesSocketWhenProbeIsUsableOrTimesOut(timedOut: Bool) async throws {
    let fixture = try ControlSocketFixture()
    defer { fixture.remove() }
    let socket = try fixture.bindSocket()
    defer { close(socket) }
    #expect(listen(socket, 1) == 0)
    try "\(pid_t.max)\n".write(to: fixture.holderURL, atomically: true, encoding: .utf8)
    let runner = FakeRunner(default: .init(
        exitCode: timedOut ? 255 : 0,
        stdout: "",
        stderr: timedOut ? "Control socket connect(\(fixture.socketURL.path)): Connection refused" : "",
        timedOut: timedOut
    ))
    runner.enqueue(
        where: { _, args, _ in args.contains("-G") },
        result: .init(exitCode: 0, stdout: "controlpath \(fixture.socketURL.path)\n", stderr: "", timedOut: false)
    )
    let transport = SharedSSHTransport(alias: "smon-fir", configPath: fixture.configURL.path, runner: runner)

    await transport.removeStaleControlSocket()

    #expect(FileManager.default.fileExists(atPath: fixture.socketURL.path))
    #expect(FileManager.default.fileExists(atPath: fixture.holderURL.path))
}

@Test(arguments: [false, true])
func sharedSSHLoginPreservesRegularPathAndSymlink(isSymlink: Bool) async throws {
    let fixture = try ControlSocketFixture()
    defer { fixture.remove() }
    let target = fixture.socketURL.appendingPathExtension("target")
    if isSymlink {
        close(try fixture.bindSocket())
        try FileManager.default.moveItem(at: fixture.socketURL, to: target)
        try FileManager.default.createSymbolicLink(at: fixture.socketURL, withDestinationURL: target)
    } else {
        try Data().write(to: fixture.socketURL)
    }
    let transport = SharedSSHTransport(alias: "smon-fir", configPath: fixture.configURL.path)

    await transport.removeStaleControlSocket()

    #expect(FileManager.default.fileExists(atPath: fixture.socketURL.path))
    if isSymlink {
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.socketURL.path) == target.path)
    }
}

private struct ControlSocketFixture {
    let directory: URL
    var socketURL: URL { directory.appendingPathComponent("control socket") }
    var holderURL: URL { socketURL.appendingPathExtension("holder") }
    var configURL: URL { directory.appendingPathComponent("ssh_config") }

    init() throws {
        directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("smon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try "Host smon-fir\n  HostName localhost\n  ControlPath \"\(socketURL.path)\"\n"
                .write(to: configURL, atomically: true, encoding: .utf8)
        } catch {
            remove()
            throw error
        }
    }

    func bindSocket() throws -> Int32 {
        #if os(Linux)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        let descriptor = try #require(fd >= 0 ? fd : nil)
        var address = sockaddr_un()
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        #if !os(Linux)
        address.sun_len = UInt8(size)
        #endif
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketURL.path.utf8CString
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            for (index, byte) in pathBytes.enumerated() {
                bytes[index] = UInt8(bitPattern: byte)
            }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, size) }
        }
        if result != 0 {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            close(descriptor)
            throw error
        }
        return descriptor
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

@Test func probeAndRunArgv() async throws {
    let runner = FakeRunner(default: .init(exitCode: 0, stdout: "OUT", stderr: "", timedOut: false))
    let t = SharedSSHTransport(alias: "smon-nibi", configPath: "/c", runner: runner)
    #expect(t.kind == .sharedSSH)
    #expect(await t.probe() == .usable)
    #expect(try await t.run("SCRIPT", timeout: 15) == "OUT")

    #expect(runner.calls.map(\.executable) == ["/usr/bin/ssh", "/usr/bin/ssh"])
    #expect(runner.calls.map(\.args) == [
        ["-F", "/c", "-O", "check", "smon-nibi"],
        ["-F", "/c", "-o", "BatchMode=yes", "-o", "ControlMaster=no", "smon-nibi", "bash", "-l", "-s"],
    ])
    #expect(runner.calls[0].stdin == nil)
    #expect(runner.calls[1].stdin == "SCRIPT")
    #expect(runner.timeouts == [5, 15])
    #expect(!runner.calls.flatMap(\.args).contains("exit"))
}

@Test func probeFailureReturnsUnavailableNeedsLogin() async {
    let runner = FakeRunner()
    runner.enqueue(
        where: { _, args, _ in args.contains("check") },
        result: CommandResult(
            exitCode: 255,
            stdout: "",
            stderr: "Control socket connect(/tmp/s): Connection refused",
            timedOut: false
        )
    )
    let t = SharedSSHTransport(alias: "smon-fir", configPath: "/tmp/cfg", runner: runner)
    #expect(await t.probe() == .unavailable(.needsLogin))

    runner.enqueue(
        where: { _, args, _ in args.contains("check") },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: true)
    )
    #expect(await t.probe() == .unavailable(.needsLogin))
}

@Test func runFailureThrowsClassifiedClusterError() async {
    let runner = FakeRunner()
    let t = SharedSSHTransport(alias: "smon-trillium", configPath: "/tmp/cfg", runner: runner)

    runner.enqueue(
        where: { _, args, _ in args.contains("BatchMode=yes") },
        result: CommandResult(
            exitCode: 255,
            stdout: "",
            stderr: "leihan@trillium: Permission denied (publickey).",
            timedOut: false
        )
    )
    await #expect(throws: ClusterError.needsSSHKey) {
        _ = try await t.run("echo hi", timeout: 15)
    }

    runner.enqueue(
        where: { _, args, _ in args.contains("BatchMode=yes") },
        result: CommandResult(
            exitCode: 255,
            stdout: "",
            stderr: "Access denied for user leihan",
            timedOut: false
        )
    )
    await #expect(throws: ClusterError.noAccess) {
        _ = try await t.run("echo hi", timeout: 15)
    }

    runner.enqueue(
        where: { _, args, _ in args.contains("BatchMode=yes") },
        result: CommandResult(exitCode: 0, stdout: "partial", stderr: "", timedOut: true)
    )
    await #expect(throws: ClusterError.unreachable) {
        _ = try await t.run("echo hi", timeout: 15)
    }
}

@Test func chainSkipsUnusable() async {
    let unavailable = FakeTransport(probeResult: .unavailable(.unreachable))
    let shared = FakeTransport(probeResult: .usable)
    let result = await ConnectionChain([unavailable, shared]).firstUsable()
    #expect(((try? result.get()) as? FakeTransport) === shared)
    #expect(unavailable.probeCount == 1)
    #expect(shared.probeCount == 1)

    let none = await ConnectionChain([unavailable]).firstUsable()
    #expect(none.failureValue == .unreachable)
}

@Test func chainShortCircuitsAndHandlesMultiFailureAndEmptyChain() async throws {
    let first = FakeTransport(runResult: .success("FIRST_OUT"))
    let second = FakeTransport(kind: .sharedSSH, probeResult: .usable)
    let chain = ConnectionChain([first, second])
    let selected = try await chain.firstUsable().get()
    #expect((selected as? FakeTransport) === first)
    #expect(first.probeCount == 1)
    #expect(second.probeCount == 0)

    let out = try await selected.run("SCRIPT_1", timeout: 10)
    #expect(out == "FIRST_OUT")
    #expect(first.runCount == 1)
    #expect(first.scripts == ["SCRIPT_1"])

    let t1 = FakeTransport(probeResult: .unavailable(.unreachable))
    let t2 = FakeTransport(kind: .sharedSSH, probeResult: .unavailable(.noAccess))
    let allFailed = await ConnectionChain([t1, t2]).firstUsable()
    #expect(allFailed.failureValue == .noAccess)
    #expect(t1.probeCount == 1)
    #expect(t2.probeCount == 1)

    let emptyResult = await ConnectionChain([]).firstUsable()
    #expect(emptyResult.failureValue == .needsLogin)
}

@Test func fakeTransportTracksCountsThroughExistentialAndSupportsRunHandler() async throws {
    let fake = FakeTransport(
        kind: .sharedSSH,
        probeResult: .usable,
        runHandler: { script, timeout in
            if script == "FAIL" {
                throw ClusterError.slurmFailed("bad")
            }
            return "\(script):\(Int(timeout))"
        }
    )
    let transports: [ClusterTransport] = [fake]
    let usable = try await ConnectionChain(transports).firstUsable().get()
    #expect(try await usable.run("OK", timeout: 12) == "OK:12")
    await #expect(throws: ClusterError.slurmFailed("bad")) {
        _ = try await usable.run("FAIL", timeout: 15)
    }
    #expect(fake.probeCount == 1)
    #expect(fake.runCount == 2)
    #expect(fake.scripts == ["OK", "FAIL"])
    #expect(fake.timeouts == [12, 15])
}
