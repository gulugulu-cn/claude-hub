import Foundation

/// CLI 输出流里人需要看到的事件。两个引擎的 JSON 格式不同，在这里拉平。
public enum AgentEvent: Equatable, Sendable {
    /// AI 说的话。
    case message(String)
    /// AI 要跑的 shell 命令。
    case command(String)
    /// 其它工具调用（读文件、搜索）。
    case tool(String)
    /// 命令的输出。
    case output(String)
    case error(String)
    /// 这一轮结束。`text` 是最终回答。
    case finished(text: String, isError: Bool, costUSD: Double?)
}

/// 把 CLI 的 JSON 行流解成事件。数据是一块块到的，一行可能被切成两半。
public struct AgentStreamDecoder: Sendable {
    /// 单条命令输出最多留这么多：`npm install` 能打几万行，全留着界面会卡死。
    static let outputLimit = 4000

    let engine: AgentEngine
    private var buffer = Data()
    private var lastMessage = ""
    /// Claude 的 Bash 调用的 id。只有它们的结果才进日志。
    private var commandCallIDs: Set<String> = []

    public init(engine: AgentEngine) {
        self.engine = engine
    }

    public mutating func feed(_ data: Data) -> [AgentEvent] {
        buffer.append(data)
        var events: [AgentEvent] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            events += decode(line: Data(line))
        }
        return events
    }

    mutating func decode(line: Data) -> [AgentEvent] {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            // 不是 JSON 的行（CLI 自己的警告、崩溃信息）原样留着，排查时要看。
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [.output(text)]
        }
        let events = engine == .claude ? decodeClaude(object) : decodeCodex(object)
        for case .message(let text) in events { lastMessage = text }
        return events
    }

    // MARK: - Claude（`--output-format stream-json`）

    private mutating func decodeClaude(_ object: [String: Any]) -> [AgentEvent] {
        let content = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        switch object["type"] as? String {
        case "assistant":
            return content.compactMap { block in
                switch block["type"] as? String {
                case "text":
                    let text = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : .message(text)
                case "tool_use":
                    let input = block["input"] as? [String: Any] ?? [:]
                    let name = block["name"] as? String ?? "工具"
                    if name == "Bash", let command = input["command"] as? String {
                        if let id = block["id"] as? String { commandCallIDs.insert(id) }
                        return .command(command)
                    }
                    let target = ["file_path", "path", "pattern"].compactMap { input[$0] as? String }.first ?? ""
                    return .tool("\(name) \(target)".trimmingCharacters(in: .whitespaces))
                default:
                    return nil
                }
            }
        case "user":
            return content.compactMap { block in
                // 读文件、搜索的结果不进日志：那是整份文件的内容，计划阶段读几十个文件，
                // 日志就有几万行，界面卡死，而人要看的只是「它读了哪个文件」。
                guard block["type"] as? String == "tool_result",
                      let id = block["tool_use_id"] as? String, commandCallIDs.contains(id) else { return nil }
                let text = Self.flatten(block["content"])
                return text.isEmpty ? nil : .output(Self.clip(text))
            }
        case "result":
            let text = object["result"] as? String ?? lastMessage
            return [.finished(
                text: text,
                isError: object["is_error"] as? Bool ?? false,
                costUSD: object["total_cost_usd"] as? Double
            )]
        default:
            return []
        }
    }

    /// tool_result 的内容可能是字符串，也可能是 `[{type: text, text: …}]`。
    private static func flatten(_ content: Any?) -> String {
        if let text = content as? String { return text }
        let blocks = content as? [[String: Any]] ?? []
        return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    // MARK: - Codex（`exec --json`）

    private func decodeCodex(_ object: [String: Any]) -> [AgentEvent] {
        let item = object["item"] as? [String: Any] ?? [:]
        let itemType = item["type"] as? String
        switch object["type"] as? String {
        case "item.started":
            if itemType == "command_execution", let command = item["command"] as? String {
                return [.command(command)]
            }
            return []
        case "item.completed":
            switch itemType {
            case "agent_message":
                let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? [] : [.message(text)]
            case "command_execution":
                var text = item["aggregated_output"] as? String ?? ""
                if let code = item["exit_code"] as? Int, code != 0 { text += "\n（退出码 \(code)）" }
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? [] : [.output(Self.clip(text))]
            case "file_change":
                let changes = item["changes"] as? [[String: Any]] ?? []
                let paths = changes.compactMap { $0["path"] as? String }.joined(separator: "、")
                return [.tool("修改文件 \(paths)")]
            case "error":
                return [.error(item["message"] as? String ?? "未知错误")]
            default:
                return []
            }
        case "turn.completed":
            return [.finished(text: lastMessage, isError: false, costUSD: nil)]
        case "turn.failed":
            let message = (object["error"] as? [String: Any])?["message"] as? String
            return [.error(message ?? "这一轮失败了")]
        case "error":
            return [.error(object["message"] as? String ?? "未知错误")]
        default:
            return []
        }
    }

    /// 留头和尾：错误通常在最后，命令在做什么看开头。
    static func clip(_ text: String) -> String {
        guard text.count > outputLimit else { return text }
        let half = outputLimit / 2
        return text.prefix(half) + "\n…（中间省略 \(text.count - outputLimit) 个字符）…\n" + text.suffix(half)
    }
}
