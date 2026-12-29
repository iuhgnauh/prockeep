import Foundation
import Testing
@testable import ProcKeepCore

@Suite("CommandLineParserTests")
struct CommandLineParserTests {
    @Test func parsesQuotedArgumentsAndLeadingEnv() throws {
        let cmd = #"FOO=bar BAZ="hello world" nohup /bin/echo "first arg" -c /tmp/my.conf -d /tmp/work"#
        let parsed = try CommandLineParser.parse(cmd)
        #expect(parsed.executable == "/bin/echo")
        #expect(parsed.environment == ["FOO": "bar", "BAZ": "hello world"])
        #expect(parsed.arguments == ["first arg", "-c", "/tmp/my.conf", "-d", "/tmp/work"])
        #expect(parsed.configPath == "/tmp/my.conf")
        #expect(parsed.workingDirectory == "/tmp/work")
        #expect(parsed.id == "echo")
    }

    @Test func parsesEqualsStyleFlags() throws {
        let parsed = try CommandLineParser.parse("/usr/bin/true --config=~/test.yaml --workdir=~/var-tmp")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(parsed.configPath == "\(home)/test.yaml")
        #expect(parsed.workingDirectory == "\(home)/var-tmp")
    }

    @Test func rejectsEmptyAndUnterminatedQuotes() {
        #expect(throws: CommandLineParser.ParseError.emptyCommand) {
            try CommandLineParser.parse("   ")
        }
        #expect(throws: CommandLineParser.ParseError.unterminatedQuote) {
            try CommandLineParser.parse("/bin/echo \"unclosed")
        }
    }

    @Test func sanitizesServiceIDs() {
        #expect(CommandLineParser.sanitizeID("My_Cool.Daemon@v2") == "my-cool-daemon-v2")
    }

    @Test func extractsPortAndResolvesExtraSearchPathsPreservingSymlink() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-parser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let shim = base.appendingPathComponent("myshim")
        try FileManager.default.createSymbolicLink(atPath: shim.path, withDestinationPath: "/bin/echo")

        let parsed = try CommandLineParser.parse(
            "myshim web --no-open --port 3080",
            extraSearchPaths: [base.path]
        )
        #expect(parsed.executable == shim.path)
        #expect(parsed.id == "myshim")
        #expect(parsed.arguments == ["web", "--no-open", "--port", "3080"])
        #expect(parsed.healthCheckPort == 3080)

        let eqParsed = try CommandLineParser.parse("/bin/echo --port=8080")
        #expect(eqParsed.healthCheckPort == 8080)

        let shortParsed = try CommandLineParser.parse("/bin/echo -p 9090")
        #expect(shortParsed.healthCheckPort == 9090)
    }
}
