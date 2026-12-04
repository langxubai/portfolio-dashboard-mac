import SwiftUI

// Keep credentials, file paths and changes out of process arguments.
if let mode = CommandLine.arguments.dropFirst().first, ["--read-ledger", "--write-ledger", "--read-alerts", "--write-alerts"].contains(mode) {
    Task {
        if mode.hasSuffix("-alerts") {
            await LedgerProcess.serveAlerts(writing: mode == "--write-alerts")
        } else {
            await LedgerProcess.serve(writing: mode == "--write-ledger")
        }
        exit(0)
    }
    dispatchMain()
}
FinanceBoardApplication.main()
