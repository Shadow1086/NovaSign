//
//  AIAssistantService.swift
//  Feather
//
//  User-configurable OpenAI-compatible AI assistant with Keychain-stored API key
//  and local Function Calling tools for workspace cleanup & source update lookup.
//

import Foundation
import Security
import CoreData
import AltSourceKit

struct AIChatMessage: Identifiable, Equatable {
	enum Role: String {
		case user
		case assistant
		case system
	}

	let id = UUID()
	let role: Role
	var content: String
	var toolTrace: String? = nil
	let timestamp = Date()
}

// MARK: - Keychain Helper for API Key
private enum AIKeychainStore {
	private static let service = "thewonderofyou.Feather.AIAssistant"
	private static let account = "userAPIKey"

	static func loadAPIKey() -> String {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne
		]
		var item: CFTypeRef?
		let status = SecItemCopyMatching(query as CFDictionary, &item)
		guard status == errSecSuccess,
			  let data = item as? Data,
			  let str = String(data: data, encoding: .utf8) else {
			return ""
		}
		return str
	}

	static func saveAPIKey(_ value: String) {
		let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
		let baseQuery: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account
		]
		SecItemDelete(baseQuery as CFDictionary)
		guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
		var addQuery = baseQuery
		addQuery[kSecValueData as String] = data
		SecItemAdd(addQuery as CFDictionary, nil)
	}
}

// MARK: - Service
@MainActor
final class AIAssistantService: ObservableObject {
	static let shared = AIAssistantService()

	private let _urlKey = "Feather.ai.baseURL"
	private let _modelKey = "Feather.ai.model"

	@Published var apiBaseURL: String {
		didSet { UserDefaults.standard.set(apiBaseURL, forKey: _urlKey) }
	}
	@Published var modelName: String {
		didSet { UserDefaults.standard.set(modelName, forKey: _modelKey) }
	}
	@Published var apiKey: String {
		didSet { AIKeychainStore.saveAPIKey(apiKey) }
	}

	@Published var messages: [AIChatMessage] = []
	@Published var isThinking = false

	private init() {
		self.apiBaseURL = UserDefaults.standard.string(forKey: _urlKey) ?? "https://api.openai.com/v1"
		self.modelName = UserDefaults.standard.string(forKey: _modelKey) ?? "gpt-4o-mini"
		self.apiKey = AIKeychainStore.loadAPIKey()
	}

	var isConfigured: Bool {
		!apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
		!modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
		!apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	func clearConversation() {
		messages.removeAll()
	}

	/// Diagnoses a failed or stalled download using redacted metadata & recent redacted download logs only.
	/// Never transmits certificates, passwords, API keys, or unredacted tokens/UDIDs.
	func diagnoseDownload(
		appName: String,
		urlString: String,
		errorMessage: String?,
		progress: Double,
		bytesDownloaded: Int64,
		totalBytes: Int64,
		isPaused: Bool
	) async throws -> String {
		guard isConfigured else {
			throw NSError(
				domain: "AIAssistant",
				code: -10,
				userInfo: [NSLocalizedDescriptionKey: "尚未配置 AI 接口，请先前往「设置 → AI 助手」填写 API URL、API Key 和模型名称。"]
			)
		}

		let redactedURL = AppLogStore.sanitize(urlString)
		let redactedError = AppLogStore.sanitize(errorMessage ?? "无明确系统报错（可能卡住或连接缓慢）")
		let host = URL(string: urlString)?.host ?? "未知域名"
		let ext = URL(string: urlString)?.pathExtension ?? ""

		// Collect up to 15 most recent already-redacted Download/Browser log lines
		let rawLogText = AppLogStore.shared.fullSanitizedText
		let relatedLogs = rawLogText
			.components(separatedBy: .newlines)
			.filter { $0.contains("[Download]") || $0.contains("[Browser]") }
			.suffix(15)
			.joined(separator: "\n")
		let safeLogs = AppLogStore.sanitize(relatedLogs.isEmpty ? "（暂无近期下载日志）" : relatedLogs)

		let userPrompt = """
		请帮我诊断下面这个 iOS 安装包下载任务为什么失败或卡住，给出：
		1. 最可能的根因（结论先行，1~2 句）；
		2. 具体的排查与解决建议（2~4 条，按优先级排列，面向普通 iPhone 用户）。

		任务信息（已脱敏）：
		- 应用/文件名：\(appName)
		- 目标域名：\(host)
		- 链接后缀：\(ext.isEmpty ? "无" : ext)
		- 脱敏链接：\(redactedURL)
		- 报错信息：\(redactedError)
		- 当前状态：\(isPaused ? "已暂停" : "进行中/已结束")，进度 \(Int(progress * 100))%，已下载 \(bytesDownloaded) 字节 / 总计 \(totalBytes) 字节

		近期脱敏下载日志：
		\(safeLogs)
		"""

		let wireMessages: [[String: Any]] = [
			[
				"role": "system",
				"content": "你是 Nova Sign（iOS 本地自签工具）的下载故障诊断助手。请基于脱敏后的下载信息与日志，用简洁、直接的简体中文分析下载出错原因（如源站链接失效 404/410、防盗链或需要解锁码/UDID 403、网盘页返回 HTML、TLS/代理/DNS 超时、服务器不支持断点续传、IPA 包损坏等），并给出可操作的解决步骤。"
			],
			[
				"role": "user",
				"content": userPrompt
			]
		]

		let responseJSON = try await _callChatAPI(messages: wireMessages, includeTools: false)
		guard
			let choices = responseJSON["choices"] as? [[String: Any]],
			let first = choices.first,
			let messageObj = first["message"] as? [String: Any],
			let content = (messageObj["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
			!content.isEmpty
		else {
			throw NSError(domain: "AIAssistant", code: -11, userInfo: [NSLocalizedDescriptionKey: "AI 未返回有效诊断内容"])
		}
		return content
	}

	func send(userText: String) async {
		let trimmed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return }

		messages.append(AIChatMessage(role: .user, content: trimmed))

		guard isConfigured else {
			messages.append(AIChatMessage(
				role: .assistant,
				content: "请先点击右上角「配置」填写你的 API URL、API Key 与模型名称后再开始对话。"
			))
			return
		}

		isThinking = true
		defer { isThinking = false }

		do {
			let reply = try await _runToolLoop()
			messages.append(reply)
		} catch {
			messages.append(AIChatMessage(
				role: .assistant,
				content: "请求失败：\(error.localizedDescription)"
			))
		}
	}

	// MARK: - OpenAI Chat Completions + Tool Calling Loop

	private func _runToolLoop() async throws -> AIChatMessage {
		var wireMessages: [[String: Any]] = [
			[
				"role": "system",
				"content": """
				你是 Nova Sign iOS 自签工具的内置智能助手。你可以调用本地工具帮用户：
				1) 查看工作区项目、已签名应用、历史已追踪版本号与插件库归属；
				2) 从已加载的软件源中查找工作区/历史应用的最新可用更新；
				3) 按关键词检索软件源里的软件（自动跳过已屏蔽关键词）。
				回答请使用简洁的简体中文，结论先行；涉及删除文件时只给清晰建议，不擅自删除。
				"""
			]
		]

		for msg in messages.suffix(12) {
			wireMessages.append([
				"role": msg.role.rawValue,
				"content": msg.content
			])
		}

		var usedTools: [String] = []

		for _ in 0..<4 {
			let responseJSON = try await _callChatAPI(messages: wireMessages, includeTools: true)
			guard
				let choices = responseJSON["choices"] as? [[String: Any]],
				let first = choices.first,
				let messageObj = first["message"] as? [String: Any]
			else {
				throw NSError(domain: "AIAssistant", code: -1, userInfo: [NSLocalizedDescriptionKey: "接口返回格式异常"])
			}

			if let toolCalls = messageObj["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
				wireMessages.append(messageObj)

				for call in toolCalls {
					let callID = call["id"] as? String ?? UUID().uuidString
					let fn = call["function"] as? [String: Any]
					let fnName = fn?["name"] as? String ?? ""
					let argsStr = fn?["arguments"] as? String ?? "{}"
					let args = (try? JSONSerialization.jsonObject(with: Data(argsStr.utf8)) as? [String: Any]) ?? [:]

					usedTools.append(fnName)
					let toolOutput = _executeLocalTool(name: fnName, args: args)

					wireMessages.append([
						"role": "tool",
						"tool_call_id": callID,
						"content": toolOutput
					])
				}
				continue
			}

			let content = (messageObj["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "（空回复）"
			let trace = usedTools.isEmpty ? nil : "已调用本地工具：\(Array(Set(usedTools)).joined(separator: "、"))"
			return AIChatMessage(role: .assistant, content: content, toolTrace: trace)
		}

		return AIChatMessage(role: .assistant, content: "工具调用轮次达到上限，请换个更具体的问题重试。")
	}

	private func _callChatAPI(messages: [[String: Any]], includeTools: Bool) async throws -> [String: Any] {
		let base = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
		let endpointStr = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
		guard let url = URL(string: endpointStr) else {
			throw NSError(domain: "AIAssistant", code: -2, userInfo: [NSLocalizedDescriptionKey: "API URL 格式无效"])
		}

		var body: [String: Any] = [
			"model": modelName.trimmingCharacters(in: .whitespacesAndNewlines),
			"messages": messages,
			"temperature": 0.3
		]

		if includeTools {
			body["tools"] = _toolDefinitions()
			body["tool_choice"] = "auto"
		}

		var req = URLRequest(url: url)
		req.httpMethod = "POST"
		req.timeoutInterval = 45
		req.setValue("application/json", forHTTPHeaderField: "Content-Type")
		req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
		req.httpBody = try JSONSerialization.data(withJSONObject: body)

		let (data, response) = try await URLSession.shared.data(for: req)
		let httpCode = (response as? HTTPURLResponse)?.statusCode ?? 0

		if !(200...299).contains(httpCode) {
			let errBody = String(data: data, encoding: .utf8) ?? "HTTP \(httpCode)"
			throw NSError(domain: "AIAssistant", code: httpCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpCode): \(String(errBody.prefix(220)))"])
		}

		guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			throw NSError(domain: "AIAssistant", code: -3, userInfo: [NSLocalizedDescriptionKey: "无法解析 JSON 响应"])
		}
		return json
	}

	// MARK: - Local Tool Definitions & Execution

	private func _toolDefinitions() -> [[String: Any]] {
		[
			[
				"type": "function",
				"function": [
					"name": "get_workspace_summary",
					"description": "获取当前工作区项目、已签名应用、历史已追踪版本号以及插件库概况（含归属应用）。",
					"parameters": ["type": "object", "properties": [:]]
				]
			],
			[
				"type": "function",
				"function": [
					"name": "check_source_updates",
					"description": "从当前已加载的全部软件源中，查找工作区及历史追踪应用中哪些有新版本可更新。",
					"parameters": ["type": "object", "properties": [:]]
				]
			],
			[
				"type": "function",
				"function": [
					"name": "search_source_apps",
					"description": "在已加载的软件源中按关键词检索应用（自动跳过已屏蔽过滤词），最多返回前 20 条结果。",
					"parameters": [
						"type": "object",
						"properties": [
							"keyword": ["type": "string", "description": "要搜索的应用名称、包名或简介关键词"]
						],
						"required": ["keyword"]
					]
				]
			]
		]
	}

	private func _executeLocalTool(name: String, args: [String: Any]) -> String {
		switch name {
		case "get_workspace_summary":
			return _toolWorkspaceSummary()
		case "check_source_updates":
			return _toolCheckSourceUpdates()
		case "search_source_apps":
			let kw = (args["keyword"] as? String) ?? ""
			return _toolSearchSourceApps(keyword: kw)
		default:
			return #"{"error":"unknown tool"}"#
		}
	}

	private func _toolWorkspaceSummary() -> String {
		let ctx = Storage.shared.context
		let imported = (try? ctx.fetch(Imported.fetchRequest())) ?? []
		let signed = (try? ctx.fetch(Signed.fetchRequest())) ?? []
		let history = TrackedAppHistoryManager.shared.records

		let importedList = imported.map { [
			"name": $0.name ?? "未知",
			"bundleID": $0.identifier ?? "",
			"version": $0.version ?? ""
		] }

		let signedList = signed.map { [
			"name": $0.name ?? "未知",
			"bundleID": $0.identifier ?? "",
			"version": $0.version ?? ""
		] }

		let historyList = history.map { [
			"name": $0.appName,
			"bundleID": $0.bundleIdentifier ?? "",
			"version": $0.version
		] }

		let fm = FileManager.default
		let tweakURLs = (try? fm.contentsOfDirectory(at: fm.tweaks, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
		let tweakList = tweakURLs
			.filter { ["dylib", "deb"].contains($0.pathExtension.lowercased()) }
			.map { url -> [String: String] in
				let id = TweakVersionResolver.inspectSync(url: url)
				let origin = TweakLibraryMetadataStore.shared.origin(forCanonicalName: id.canonicalName)?.appName ?? "未分类"
				return [
					"file": url.lastPathComponent,
					"version": id.version ?? "",
					"app": origin
				]
			}

		let payload: [String: Any] = [
			"workspace_projects": importedList,
			"signed_apps": signedList,
			"tracked_history": historyList,
			"tweak_library": tweakList
		]
		return _toJSONString(payload)
	}

	private func _toolCheckSourceUpdates() -> String {
		UpdateManager.shared.refreshLocalAppIndex()
		let repos = Array(SourcesViewModel.shared.sources.values)
		var results: [[String: String]] = []

		for repo in repos {
			for app in repo.apps {
				if SourceFilterManager.shared.shouldHide(app: app) { continue }
				if case .updateAvailable(let localVer, let remoteVer) = UpdateManager.shared.status(for: app) {
					results.append([
						"name": app.currentName,
						"bundleID": app.id ?? "",
						"localVersion": localVer,
						"remoteVersion": remoteVer,
						"source": repo.name ?? "未知源",
						"needsUnlock": app.requiresUnlockAction ? "true" : "false"
					])
				}
			}
		}

		return _toJSONString([
			"loaded_sources_count": repos.count,
			"updates_count": results.count,
			"updates": results
		])
	}

	private func _toolSearchSourceApps(keyword: String) -> String {
		let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
		let repos = Array(SourcesViewModel.shared.sources.values)
		var matches: [[String: String]] = []

		for repo in repos {
			for app in repo.apps {
				if SourceFilterManager.shared.shouldHide(app: app) { continue }
				let hit = query.isEmpty ||
					app.currentName.localizedCaseInsensitiveContains(query) ||
					(app.id?.localizedCaseInsensitiveContains(query) ?? false) ||
					(app.currentDescription?.localizedCaseInsensitiveContains(query) ?? false)
				if hit {
					matches.append([
						"name": app.currentName,
						"bundleID": app.id ?? "",
						"version": app.currentVersion ?? "",
						"source": repo.name ?? "",
						"desc": String((app.currentDescription ?? "").prefix(80))
					])
					if matches.count >= 20 { break }
				}
			}
			if matches.count >= 20 { break }
		}

		return _toJSONString([
			"query": query,
			"matched_count": matches.count,
			"apps": matches
		])
	}

	private func _toJSONString(_ obj: Any) -> String {
		guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
			  let str = String(data: data, encoding: .utf8) else {
			return "{}"
		}
		return str
	}
}
