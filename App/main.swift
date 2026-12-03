import SwiftUI

// Keep credentials, file paths and changes out of process arguments.
if let mode = CommandLine.arguments.dropFirst().first, ["--read-ledger", "--write-ledger"].contains(mode) {
    Task {
        await LedgerProcess.serve(writing: mode == "--write-ledger")
        exit(0)
    }
    dispatchMain()
}
FinanceBoardApplication.main()
