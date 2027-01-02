//
//  AppLogStore.swift
//  Feather
//
//  Lightweight sanitized local runtime log store capped at ~48 KB.
//

import Foundation
import UIKit

enum AppLogLevel: String {
	case info = "I"
	case warn = "W"
	case error = "E"
}

struct AppLogEntry: Identifiable, Hashable {
	let id = UUID()
	let line: String
	let level: AppLogLevel
}

final class AppLogStore: ObservableObject {
	static let shared = AppLogStore()

	/// Hard cap on local log file size (48 KB), trimmed to ~36 KB when exceeded.
	static let maxFileBytes: Int = 48 * 1024
	private static let trimTargetBytes: Int = 36 * 1024

	@Published private(set) var entries: [AppLogEntry] = []
	@Published private(set) var fileSizeBytes: Int = 0

	private let queue = DispatchQueue(label: "com.feather.applogstore", qos: .utility)
	private let fileURL: URL
	private var rawLines: [String] = []
	private var isFlushScheduled = false

	private static let timestampFormatter: DateFormatter = {
		let f = DateFormatter()
		f.dateFormat = "MM-dd HH:mm:ss.SSS"
		return f
	}()

	// Precompiled regexes for automatic PII / secret sanitization
	private static let sanitizationRules: [(NSRegularExpression, String)] = {
		let specs: [(String, String)] = [
			// Bearer tokens & OpenAI-style API keys
			("(?i)Bearer\\s+[A-Za-z0-9\\-._~+/]+=*", "Bearer [REDACTED_TOKEN]"),
			("\\bsk-[A-Za-z0-9_\\-]{12,}\\b", "[REDACTED_KEY]"),
			// Sensitive URL query parameters (udid, token, key, code, password, pwd, secret, auth)
			("(?i)([?&](?:udid|token|api_?key|key|code|unlock|password|pwd|pass|secret|auth|sign)=)[^&\\s]+", "$1[REDACTED]"),
			// Sensitive key:value or key=value pairs in plain text
			("(?i)((?:api[_-]?key|password|passwd|pwd|secret|token|unlock[_-]?code)\\s*[:=]\\s*)[^\\s,;\"'\\]}]+", "$1[REDACTED]"),
			// Modern Apple UDID (8 hex - 16 hex) & legacy 40-char hex UDID
			("\\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\\b", "[REDACTED_UDID]"),
			("\\b[0-9A-Fa-f]{40}\\b", "[REDACTED_UDID]"),
			// Email addresses
			("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", "[REDACTED_EMAIL]"),
			// iOS / macOS container UUID paths & user home paths
			("/var/mobile/Containers/Data/Application/[0-9A-Fa-f\\-]{36}", "<APP_CONTAINER>"),
			("/private/var/mobile/Containers/Data/Application/[0-9A-Fa-f\\-]{36}", "<APP_CONTAINER>"),
			("/Users/[^/\\s]+", "/Users/<USER>"),
			// IPv4 addresses except 127.0.0.1
			("\\b(?!127\\.0\\.0\\.1\\b)(?:\\d{1,3}\\.){3}\\d{1,3}\\b", "[REDACTED_IP]")
		]
		return specs.compactMap { pattern, replacement in
			guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
			return (regex, replacement)
		}
	}()

	private init() {
		let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
			?? FileManager.default.temporaryDirectory
		let logDir = baseDir.appendingPathComponent("FeatherLogs", isDirectory: true)
		try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
		self.fileURL = logDir.appendingPathComponent("feather-runtime.log")

		_loadFromDiskSync()
		log(
			category: "System",
			level: .info,
			message: "Feather-LC v\(Bundle.main.version) 启动 · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
		)
	}

	var formattedFileSize: String {
		if fileSizeBytes < 1024 {
			return "\(fileSizeBytes) B"
		}
		let kb = Double(fileSizeBytes) / 1024.0
		return String(format: "%.1f KB", kb)
	}

	var fullSanitizedText: String {
		entries.map(\.line).joined(separator: "\n")
	}

	/// Sanitize arbitrary text before persisting or displaying.
	static func sanitize(_ text: String) -> String {
		var result = text
		for (regex, replacement) in sanitizationRules {
			let range = NSRange(result.startIndex..., in: result)
			result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: replacement)
		}
		return result
	}

	func log(category: String, level: AppLogLevel = .info, message: String) {
		let cleanMessage = Self.sanitize(message)
			.replacingOccurrences(of: "\r\n", with: " ")
			.replacingOccurrences(of: "\n", with: " ")
			.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !cleanMessage.isEmpty else { return }
		let now = Date()

		queue.async { [weak self] in
			guard let self else { return }
			let ts = Self.timestampFormatter.string(from: now)
			let formattedLine = "\(ts) \(level.rawValue) [\(category)] \(cleanMessage)"
			self.rawLines.append(formattedLine)
			self._trimInMemoryToCap()
			self._scheduleFlushLocked()
			self._publishSnapshotLocked()
		}
	}

	func clear() {
		queue.async { [weak self] in
			guard let self else { return }
			self.rawLines.removeAll()
			try? FileManager.default.removeItem(at: self.fileURL)
			self._publishSnapshotLocked(explicitSize: 0)
		}
	}

	func exportLogFileURL() -> URL {
		queue.sync {
			self._flushLocked()
		}
		return fileURL
	}

	// MARK: - Private

	private func _loadFromDiskSync() {
		guard let data = try? Data(contentsOf: fileURL),
			  let content = String(data: data, encoding: .utf8) else {
			return
		}
		let loaded = content
			.components(separatedBy: .newlines)
			.map { Self.sanitize($0) }
			.filter { !$0.isEmpty }
		self.rawLines = loaded
		self._trimInMemoryToCap()
		let bytes = self.rawLines.joined(separator: "\n").utf8.count
		self.entries = self.rawLines.map { AppLogEntry(line: $0, level: Self._parseLevel($0)) }
		self.fileSizeBytes = bytes
	}

	private func _trimInMemoryToCap() {
		var totalBytes = rawLines.reduce(0) { $0 + $1.utf8.count + 1 }
		guard totalBytes > Self.maxFileBytes else { return }
		var dropCount = 0
		while totalBytes > Self.trimTargetBytes && dropCount < rawLines.count {
			totalBytes -= (rawLines[dropCount].utf8.count + 1)
			dropCount += 1
		}
		if dropCount > 0 {
			rawLines.removeFirst(dropCount)
		}
	}

	private func _scheduleFlushLocked() {
		guard !isFlushScheduled else { return }
		isFlushScheduled = true
		queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
			guard let self else { return }
			self.isFlushScheduled = false
			self._flushLocked()
		}
	}

	private func _flushLocked() {
		let text = rawLines.joined(separator: "\n") + (rawLines.isEmpty ? "" : "\n")
		guard let data = text.data(using: .utf8) else { return }
		try? data.write(to: fileURL, options: .atomic)
	}

	private func _publishSnapshotLocked(explicitSize: Int? = nil) {
		let snapshot = rawLines.map { AppLogEntry(line: $0, level: Self._parseLevel($0)) }
		let bytes = explicitSize ?? rawLines.reduce(0) { $0 + $1.utf8.count + 1 }
		DispatchQueue.main.async { [weak self] in
			self?.entries = snapshot
			self?.fileSizeBytes = bytes
		}
	}

	private static func _parseLevel(_ line: String) -> AppLogLevel {
		if line.contains(" E [") { return .error }
		if line.contains(" W [") { return .warn }
		return .info
	}
}
