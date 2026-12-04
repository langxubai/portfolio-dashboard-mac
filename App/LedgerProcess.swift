import Foundation

enum LedgerProcess {
    struct Result: Codable {
        var snapshot: PortfolioSnapshot?
        var project: URL?
        var committed: Bool?
        var failure: String?
        var rules: [MonitorRule]?
    }

    private struct WriteRequest: Codable {
        let path: String
        let project: URL
        let change: LedgerChange
    }

    static func serve(writing: Bool) async {
        let result: Result
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let request = writing ? try JSONDecoder().decode(WriteRequest.self, from: input) : nil
            guard let path = request?.path ?? String(data: input, encoding: .utf8), path.hasPrefix("/") else {
                throw LedgerIssue.invalidConfig
            }
            let fields = try LocalSettings.values(at: URL(fileURLWithPath: path),
                                                  selecting: ["SUPABASE_URL", "SUPABASE_KEY", "SUPABASE_SERVICE_KEY"])
            guard let root = fields["SUPABASE_URL"], let url = URL(string: root),
                  let key = fields["SUPABASE_SERVICE_KEY"] ?? fields["SUPABASE_KEY"] else {
                throw LedgerIssue.invalidConfig
            }
            let config = DatabaseConfig(baseURL: url, key: key)
            if let request {
                guard request.project == url else { throw BoardError("配置中的账本已变更，请刷新并确认后再保存。") }
                try await LedgerWriter.apply(request.change, config: config)
                result = Result(committed: true)
            } else {
                let snapshot = try await PortfolioLoader.load(config)
                result = Result(snapshot: snapshot, project: url)
            }
        } catch let issue as LedgerWriteIssue {
            result = Result(failure: issue.localizedDescription)
        } catch let issue as InvalidChange {
            result = Result(failure: issue.localizedDescription)
        } catch let issue as BoardError {
            result = Result(failure: issue.message)
        } catch let issue as LedgerIssue {
            result = Result(failure: issue.localizedDescription)
        } catch {
            result = Result(failure: writing ? "未能确认保存结果。请先刷新核对账本，避免重复录入。" : "无法读取配置或解析账本。请核对选中的 .env 文件和数据格式。")
        }
        if let data = try? JSONEncoder().encode(result) {
            FileHandle.standardOutput.write(data)
        }
    }

    static func read(file: URL) async throws -> (snapshot: PortfolioSnapshot, project: URL) {
        let result = try await run(writing: false, payload: Data(file.path.utf8))
        guard let snapshot = result.snapshot, let project = result.project else {
            throw BoardError(result.failure ?? "无法读取数据。")
        }
        return (snapshot, project)
    }

    static func write(file: URL, project: URL, change: LedgerChange) async throws {
        let payload = try JSONEncoder().encode(WriteRequest(path: file.path, project: project, change: change))
        let result = try await run(writing: true, payload: payload)
        guard result.committed == true else {
            throw BoardError(result.failure ?? "请先刷新核对保存结果，避免重复录入。")
        }
    }

    static func run(writing: Bool, payload: Data, alerts: Bool = false) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            let child = Process()
            let input = Pipe()
            let output = Pipe()
            child.executableURL = Bundle.main.executableURL
            child.arguments = [alerts ? (writing ? "--write-alerts" : "--read-alerts")
                                      : (writing ? "--write-ledger" : "--read-ledger")]
            child.standardInput = input
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            do {
                try child.run()
                try input.fileHandleForWriting.write(contentsOf: payload)
                try input.fileHandleForWriting.close()
            } catch {
                try? input.fileHandleForWriting.close()
                throw BoardError("账本进程未完成，请刷新核对后再试。")
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            guard child.terminationStatus == 0,
                  let result = try? JSONDecoder().decode(Result.self, from: data) else {
                throw BoardError(writing ? "保存结果未知，请刷新核对后再操作。" : "账本读取进程未完成。请重试。")
            }
            return result
        }.value
    }
}

struct BoardError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}
