import Common
import Darwin
import Foundation
import Network

let usage =
    """
    USAGE: \(CommandLine.arguments.first ?? "aerospace") [-h|--help] [-v|--version] <subcommand> [<args>...]

    SUBCOMMANDS:
    \(subcommandDescriptions.sortedBy { $0[0] }.toPaddingTable(columnSeparator: "   ").joined(separator: "\n"))
    """

/// Every exchange with the server ends in an NWConnection receive, which never returns if the server accepts the
/// connection and then goes quiet: a wedged server, or one left running from a different build. With no deadline the
/// CLI waits forever, printing nothing, which silently stalls any script or CI job that shells out to `aerospace`.
/// Cancelling the Swift task would not help, because an NWConnection receive is not cancellation-aware. So the
/// watchdog warns once the wait stops looking normal and terminates the process at the hard deadline.
///
/// The hard deadline is generous because some commands are legitimately slow: `debug-windows` walks an app's whole
/// accessibility tree, and a busy app can take seconds to answer.
private let serverWarnAfter: Duration = .seconds(5)
private let serverGiveUpAfter: Duration = .seconds(30)

private func withServerWatchdog<T>(_ body: () async -> T) async -> T {
    let watchdog = Task.startUnstructured {
        try await Task.sleep(for: serverWarnAfter)
        eprint("Still waiting for the AeroSpace server to respond...")
        try await Task.sleep(for: serverGiveUpAfter - serverWarnAfter)
        exit(
            EXIT_CODE_TWO,
            err: """
                The AeroSpace server accepted the connection but didn't respond within \(serverGiveUpAfter).
                Possible fixes:
                  - Restart AeroSpace.app
                  - Make sure only one AeroSpace instance is running (a server left over from another build
                    accepts connections but can't answer this client)
                """,
        )
    }
    defer { watchdog.cancel() }
    return await body()
}

@main
struct Main {
    static func main() async {
        let args = CommandLine.arguments.slice(1...) ?? []

        if args.isEmpty {
            exit(EXIT_CODE_TWO, err: usage)
        }
        if args.first == "--help" || args.first == "-h" {
            exit(EXIT_CODE_ZERO, out: usage)
        }

        if args.first == "--version" || args.first == "-v" {
            let connection = NWConnection(to: NWEndpoint.unix(path: socketPath), using: .tcp)
            let serverVersionAndHash: String?
            switch await withServerWatchdog({ await connection.initConnection() }).error {
                case nil:
                    let ans = await run(connection, [], stdin: "", windowId: nil, workspace: nil, failExitCode: EXIT_CODE_TWO)
                    serverVersionAndHash = ans.serverVersionAndHash
                case .nwError(let e):
                    eprint(e.localizedDescription)
                    serverVersionAndHash = nil
                case .customError(let msg):
                    exit(EXIT_CODE_TWO, err: msg)
            }
            print(
                """
                aerospace CLI client version: \(cliClientVersionAndHash)
                AeroSpace.app server version: \(serverVersionAndHash ?? "Unknown. The server is not responding")
                """,
            )
            if serverVersionAndHash != nil && cliClientVersionAndHash != serverVersionAndHash {
                eprint(
                    """
                    Warning: AeroSpace client/server versions don't match. Possible fixes:
                      - Restart AeroSpace.app (server restart is required after each update)
                      - Reinstall and restart AeroSpace (corrupted installation)
                    """,
                )
            }
            exit(EXIT_CODE_ZERO)
        }

        let parsedArgs: any CmdArgs
        switch parseCmdArgs(args) {
            // Optimizations
            case .cmd(_ as TrueCmdArgs): exit(ConditionalExitCode._true.rawValue)
            case .cmd(_ as FalseCmdArgs): exit(ConditionalExitCode._false.rawValue)

            case .cmd(let _parsedArgs): parsedArgs = _parsedArgs
            case .help(let help): exit(EXIT_CODE_ZERO, out: help)
            case .failure(let e): exit(e.exitCode, err: e.msg)
        }

        let failExitCode = parsedArgs.failExitCode

        let connection = NWConnection(to: NWEndpoint.unix(path: socketPath), using: .tcp)

        switch await withServerWatchdog({ await connection.initConnection() }).error {
            case nil: break
            case .customError(let msg):
                exit(failExitCode, err: msg)
            case .nwError(let e):
                exit(failExitCode, err: "Can't connect to AeroSpace server. Is AeroSpace.app running?\n\(e.localizedDescription)")
        }

        var stdin = ""
        if parsedArgs.commonState.explicitStdinFlag == true ||
            // todo: drop after a couple of versions
            (parsedArgs.commonState.explicitStdinFlag != false && (parsedArgs is WorkspaceCmdArgs && (parsedArgs as! WorkspaceCmdArgs).target.val.isRelatve || parsedArgs is MoveNodeToWorkspaceCmdArgs && (parsedArgs as! MoveNodeToWorkspaceCmdArgs).target.val.isRelatve) && hasStdin())
        {
            if parsedArgs is WorkspaceCmdArgs && parsedArgs.commonState.explicitStdinFlag == nil ||
                parsedArgs is MoveNodeToWorkspaceCmdArgs && parsedArgs.commonState.explicitStdinFlag == nil
            {
                exit(
                    failExitCode,
                    err: """
                        ERROR: Implicit stdin is detected (stdin is not TTY). Implicit stdin was forbidden in AeroSpace v0.20.0.
                        1. Please supply '--stdin' flag to make stdin explicit and preserve old AeroSpace behavior
                        2. You can also use '--no-stdin' flag to behave as if no stdin was supplied
                        Breaking change issue: https://github.com/nikitabobko/AeroSpace/issues/1683
                        """,
                )
            }
            var index = 0
            while let line = readLine(strippingNewline: false) {
                stdin += line
                index += 1
                if index > 1000 {
                    exit(failExitCode, err: "stdin number of lines limit is exceeded")
                }
            }
        }

        let windowId = ProcessInfo.processInfo.environment[AEROSPACE_WINDOW_ID].flatMap(UInt32.init)
        let workspace = ProcessInfo.processInfo.environment[AEROSPACE_WORKSPACE]

        // Handle subscribe command specially
        if parsedArgs is SubscribeCmdArgs {
            await runSubscribe(connection, args, windowId: windowId, workspace: workspace, failExitCode: parsedArgs.failExitCode)
            exit(EXIT_CODE_ZERO) // Should not reach here
        }

        let ans = await run(connection, args, stdin: stdin, windowId: windowId, workspace: workspace, failExitCode: failExitCode)

        if !ans.stdout.isEmpty { print(ans.stdout) }
        if !ans.stderr.isEmpty { eprint(ans.stderr) }
        if ans.exitCode != EXIT_CODE_ZERO && ans.serverVersionAndHash != cliClientVersionAndHash {
            eprint(
                """
                Warning: AeroSpace client/server versions don't match
                  - aerospace CLI client version: \(cliClientVersionAndHash)
                  - AeroSpace.app server version: \(ans.serverVersionAndHash)
                  Possible fixes:
                  - Restart AeroSpace.app (server restart is required after each update)
                  - Reinstall and restart AeroSpace (corrupted installation)
                """,
            )
        }
        exit(ans.exitCode)
    }
}

func runSubscribe(_ connection: NWConnection, _ args: StrArrSlice, windowId: UInt32?, workspace: String?, failExitCode: Int32) async {
    if let e = await connection.writeAtomic(ClientRequest(args: args.toArray(), stdin: "", windowId: windowId, workspace: workspace)).error {
        exit(failExitCode, err: "Failed to write to server socket: \(e)")
    }

    while true {
        switch await connection.readNonAtomic() {
            case .success(let data):
                if let str = String(data: data, encoding: .utf8) {
                    print(str)
                    unsafe fflush(stdout)
                } else {
                    exit(failExitCode, err: "Can't convert bytes to utf8 String")
                }
            case .failure(let e):
                exit(failExitCode, err: "runSubscribe error: \(e)")
        }
    }
}

func run(_ connection: NWConnection, _ args: StrArrSlice, stdin: String, windowId: UInt32?, workspace: String?, failExitCode: Int32) async -> ServerAnswer {
    await withServerWatchdog {
        if let e = await connection.writeAtomic(ClientRequest(args: args.toArray(), stdin: stdin, windowId: windowId, workspace: workspace)).error {
            exit(failExitCode, err: "Failed to write to server socket: \(e)")
        }

        switch await connection.readNonAtomic() {
            case .success(let answer):
                return (try? JSONDecoder().decode(ServerAnswer.self, from: answer)) ?? exitT(EXIT_CODE_TWO, err: "Failed to parse server response: \(String(data: answer, encoding: .utf8).prettyDescription)")
            case .failure(let error):
                exit(failExitCode, err: "Failed to read from server socket: \(error)")
        }
    }
}
