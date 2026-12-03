import SwiftUI

// A short-lived child reads the local database configuration and returns only
// the ledger projection through a private pipe. It never starts a UI or timers.
if CommandLine.arguments.dropFirst().first == "--read-ledger" {
    Task {
        await LedgerProcess.serve()
        exit(0)
    }
    dispatchMain()
}
FinanceBoardApplication.main()
