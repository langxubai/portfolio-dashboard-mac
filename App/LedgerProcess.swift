import Foundation

enum LedgerProcess {
    struct Result: Codable {
        var snapshot: PortfolioSnapshot?
        var failure: String?
    }

    static func serve() async {
        let result: Result
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard let path = String(data: input, encoding: .utf8), path.hasPrefix("/") else {
                throw LedgerIssue.invalidConfig
            }
            let fields = try LocalSettings.values(at: URL(fileURLWithPath: path),
                                                  selecting: ["SUPABASE_URL", "SUPABASE_KEY", "SUPABASE_SERVICE_KEY"])
            guard let root = fields["SUPABASE_URL"], let url = URL(string: root),
                  let key = fields["SUPABASE_SERVICE_KEY"] ?? fields["SUPABASE_KEY"] else {
                throw LedgerIssue.invalidConfig
            }
            let snapshot = try await PortfolioLoader.load(DatabaseConfig(baseURL: url, key: key))
            result = Result(snapshot: snapshot)
        } catch let issue as LedgerIssue {
            result = Result(failure: issue.localizedDescription)
        } catch {
            result = Result(failure: "无法读取配置或解析账本。请核对选中的 .env 文件和数据格式。")
        }
        if let data = try? JSONEncoder().encode(result) {
            FileHandle.standardOutput.write(data)
        }
    }

    static func read(file: URL) async throws -> PortfolioSnapshot {
        try await Task.detached(priority: .userInitiated) {
            let child = Process()
            let input = Pipe()
            let output = Pipe()
            child.executableURL = Bundle.main.executableURL
            child.arguments = ["--read-ledger"]
            child.standardInput = input
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            try child.run()
            try input.fileHandleForWriting.write(contentsOf: Data(file.path.utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            guard child.terminationStatus == 0,
                  let result = try? JSONDecoder().decode(Result.self, from: data) else {
                throw BoardError("账本读取进程未完成。请重试。")
            }
            guard let snapshot = result.snapshot else {
                throw BoardError(result.failure ?? "无法读取数据。")
            }
            return snapshot
        }.value
    }
}

struct BoardError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}
