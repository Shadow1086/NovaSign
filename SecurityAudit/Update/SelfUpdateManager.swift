//
//  SelfUpdateManager.swift
//  Feather
//
//  Handles in-app self-update from GitHub Releases (default: Shadow1086/Feather-LC)
//  or a local IPA file: downloads -> imports -> re-signs with current Bundle ID & P12 cert -> installs in-place.
//

import Foundation
import CoreData
import SwiftUI

struct GitHubReleaseInfo: Equatable {
	let tagName: String
	let version: String
	let title: String
	let releaseNotes: String
	let ipaDownloadURL: URL
	let htmlURL: URL?
	let publishedAt: String?
}

@MainActor
final class SelfUpdateManager: ObservableObject {
	static let shared = SelfUpdateManager()

	enum StepStatus: Equatable {
		case waiting
		case inProgress
		case done
		case failed(String)
	}

	static let officialRepo = "Shadow1086/NovaSign"
	private let _proxyKey = "Feather.selfUpdate.proxyPrefix"
	private let _lastPromptedVersionKey = "Feather.selfUpdate.lastPromptedVersion"

	let githubRepo: String = SelfUpdateManager.officialRepo
	@Published var proxyPrefix: String {
		didSet { UserDefaults.standard.set(proxyPrefix, forKey: _proxyKey) }
	}

	@Published var latestRelease: GitHubReleaseInfo?
	@Published var startupUpdatePrompt: GitHubReleaseInfo?
	private var _didRunStartupCheck = false
	@Published var stepCheck: StepStatus = .waiting
	@Published var stepPrepare: StepStatus = .waiting
	@Published var stepInstall: StepStatus = .waiting
	@Published var progress: Double = 0.0
	@Published var statusHeadline: String = "点击下方按钮检查新版本"
	@Published var isBusy = false
	@Published var errorMessage: String?

	var currentAppVersion: String {
		Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
	}

	var currentBundleIdentifier: String {
		Bundle.main.bundleIdentifier ?? "thewonderofyou.Feather"
	}

	var hasNewerRelease: Bool {
		guard let latest = latestRelease else { return false }
		return VersionComparator.isNewer(latest.version, than: currentAppVersion)
	}

	private init() {
		self.proxyPrefix = UserDefaults.standard.string(forKey: _proxyKey) ?? ""
	}

	/// Silent one-time check on app launch: prompts at most once per released version.
	/// If the user dismisses without updating, that version is never prompted again until a newer version is released.
	func checkForStartupUpdateIfNeeded() async {
		guard !_didRunStartupCheck else { return }
		_didRunStartupCheck = true

		guard let apiURL = URL(string: "https://api.github.com/repos/\(githubRepo)/releases/latest") else {
			return
		}

		var req = URLRequest(url: apiURL)
		req.timeoutInterval = 10
		req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		req.setValue("NovaSign/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")

		guard let (data, response) = try? await URLSession.shared.data(for: req),
			  let http = response as? HTTPURLResponse,
			  (200...299).contains(http.statusCode),
			  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			return
		}

		let tagName = (json["tag_name"] as? String) ?? ""
		let version = VersionComparator.normalize(tagName)
		guard !version.isEmpty, VersionComparator.isNewer(version, than: currentAppVersion) else {
			return
		}

		let lastPrompted = UserDefaults.standard.string(forKey: _lastPromptedVersionKey) ?? ""
		if lastPrompted == version {
			return
		}

		let assets = (json["assets"] as? [[String: Any]]) ?? []
		let ipaAsset = assets.first { asset in
			let name = ((asset["name"] as? String) ?? "").lowercased()
			return name.hasSuffix(".ipa") || name.hasSuffix(".tipa")
		}
		guard let rawURLStr = ipaAsset?["browser_download_url"] as? String,
			  let ipaURL = URL(string: rawURLStr) else {
			return
		}

		let title = (json["name"] as? String) ?? tagName
		let body = (json["body"] as? String) ?? ""
		let htmlURL = (json["html_url"] as? String).flatMap(URL.init(string:))
		let publishedAt = json["published_at"] as? String

		let info = GitHubReleaseInfo(
			tagName: tagName,
			version: version,
			title: title.isEmpty ? tagName : title,
			releaseNotes: body,
			ipaDownloadURL: ipaURL,
			htmlURL: htmlURL,
			publishedAt: publishedAt
		)

		// Mark this version as prompted immediately so declining or dismissing never prompts again for the same version
		UserDefaults.standard.set(version, forKey: _lastPromptedVersionKey)
		latestRelease = info
		stepCheck = .done
		progress = 0.35
		statusHeadline = "发现新版本 v\(version)（当前 v\(currentAppVersion)）"
		startupUpdatePrompt = info
	}

	func dismissStartupPrompt() {
		startupUpdatePrompt = nil
	}

	func checkForUpdates() async {
		let repo = githubRepo.trimmingCharacters(in: .whitespacesAndNewlines)
		guard repo.contains("/") else {
			errorMessage = "仓库格式应为 owner/repo（例如 Shadow1086/NovaSign）"
			stepCheck = .failed(errorMessage!)
			return
		}

		isBusy = true
		errorMessage = nil
		stepCheck = .inProgress
		stepPrepare = .waiting
		stepInstall = .waiting
		progress = 0.15
		statusHeadline = "正在连接 GitHub 检查新版本..."

		defer { isBusy = false }

		guard let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
			errorMessage = "仓库地址无效"
			stepCheck = .failed(errorMessage!)
			return
		}

		var req = URLRequest(url: apiURL)
		req.timeoutInterval = 20
		req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		req.setValue("Feather-LC/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")

		do {
			let (data, response) = try await URLSession.shared.data(for: req)
			let code = (response as? HTTPURLResponse)?.statusCode ?? 0
			if code == 404 {
				latestRelease = nil
				stepCheck = .done
				progress = 1.0
				statusHeadline = "仓库暂无已发布的 Release（当前 v\(currentAppVersion)）"
				return
			}
			guard (200...299).contains(code) else {
				throw NSError(domain: "SelfUpdate", code: code, userInfo: [NSLocalizedDescriptionKey: "GitHub API 返回 HTTP \(code)"])
			}

			guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
				throw NSError(domain: "SelfUpdate", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法解析 Release 数据"])
			}

			let tagName = (json["tag_name"] as? String) ?? ""
			let version = VersionComparator.normalize(tagName)
			let title = (json["name"] as? String) ?? tagName
			let body = (json["body"] as? String) ?? ""
			let htmlURL = (json["html_url"] as? String).flatMap(URL.init(string:))
			let publishedAt = json["published_at"] as? String

			let assets = (json["assets"] as? [[String: Any]]) ?? []
			let ipaAsset = assets.first { asset in
				let name = ((asset["name"] as? String) ?? "").lowercased()
				return name.hasSuffix(".ipa") || name.hasSuffix(".tipa")
			}

			guard let rawURLStr = ipaAsset?["browser_download_url"] as? String,
				  let ipaURL = URL(string: rawURLStr) else {
				throw NSError(domain: "SelfUpdate", code: -2, userInfo: [NSLocalizedDescriptionKey: "最新 Release (\(tagName)) 未附带 .ipa 安装包"])
			}

			latestRelease = GitHubReleaseInfo(
				tagName: tagName,
				version: version,
				title: title.isEmpty ? tagName : title,
				releaseNotes: body,
				ipaDownloadURL: ipaURL,
				htmlURL: htmlURL,
				publishedAt: publishedAt
			)

			stepCheck = .done
			if VersionComparator.isNewer(version, than: currentAppVersion) {
				progress = 0.35
				statusHeadline = "发现新版本 v\(version)（当前 v\(currentAppVersion)）"
			} else {
				progress = 1.0
				statusHeadline = "当前已是最新版本 v\(currentAppVersion)"
			}
		} catch {
			errorMessage = error.localizedDescription
			stepCheck = .failed(error.localizedDescription)
			statusHeadline = "检查更新失败"
		}
	}

	/// Downloads the latest GitHub Release IPA, re-signs with active cert + current Bundle ID, and triggers in-place install.
	func performUpdateFromRelease(certificate: CertificatePair) async {
		guard let release = latestRelease else { return }

		isBusy = true
		errorMessage = nil
		stepCheck = .done
		stepPrepare = .inProgress
		stepInstall = .waiting
		progress = 0.40
		statusHeadline = "正在下载新版 v\(release.version)..."

		let finalURL: URL = {
			let p = proxyPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
			if !p.isEmpty, let proxied = URL(string: (p.hasSuffix("/") ? p : p + "/") + release.ipaDownloadURL.absoluteString) {
				return proxied
			}
			return release.ipaDownloadURL
		}()

		do {
			let (tempURL, response) = try await URLSession.shared.download(from: finalURL)
			let code = (response as? HTTPURLResponse)?.statusCode ?? 200
			guard (200...299).contains(code) else {
				throw NSError(domain: "SelfUpdate", code: code, userInfo: [NSLocalizedDescriptionKey: "下载安装包失败 (HTTP \(code))"])
			}

			let fm = FileManager.default
			let stagingDir = fm.temporaryDirectory.appendingPathComponent("FeatherSelfUpdate_\(UUID().uuidString)", isDirectory: true)
			try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
			let stagedIPA = stagingDir.appendingPathComponent("Feather_\(release.version).ipa")
			try? fm.removeItem(at: stagedIPA)
			try fm.moveItem(at: tempURL, to: stagedIPA)

			progress = 0.65
			await _resignAndInstallLocalIPA(ipaURL: stagedIPA, certificate: certificate)
			try? fm.removeItem(at: stagingDir)
		} catch {
			isBusy = false
			errorMessage = error.localizedDescription
			stepPrepare = .failed(error.localizedDescription)
			statusHeadline = "准备更新失败"
		}
	}

	/// Takes a local unsigned/signed IPA file, re-signs it with the current Bundle ID & active cert, and updates in-place.
	func performUpdateFromLocalIPA(url: URL, certificate: CertificatePair) async {
		isBusy = true
		errorMessage = nil
		stepCheck = .done
		stepPrepare = .inProgress
		stepInstall = .waiting
		progress = 0.45
		statusHeadline = "正在读取本地新版安装包..."

		let scoped = url.startAccessingSecurityScopedResource()

		let fm = FileManager.default
		let stagingDir = fm.temporaryDirectory.appendingPathComponent("FeatherLocalSelfUpdate_\(UUID().uuidString)", isDirectory: true)
		let stagedIPA = stagingDir.appendingPathComponent(url.lastPathComponent)

		do {
			try await Task.detached(priority: .userInitiated) {
				defer { if scoped { url.stopAccessingSecurityScopedResource() } }
				try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
				try? fm.removeItem(at: stagedIPA)
				try fm.copyItem(at: url, to: stagedIPA)
			}.value

			progress = 0.60
			await _resignAndInstallLocalIPA(ipaURL: stagedIPA, certificate: certificate)
			try? fm.removeItem(at: stagingDir)
		} catch {
			try? fm.removeItem(at: stagingDir)
			isBusy = false
			errorMessage = error.localizedDescription
			stepPrepare = .failed(error.localizedDescription)
			statusHeadline = "读取本地安装包失败"
		}
	}

	private func _resignAndInstallLocalIPA(ipaURL: URL, certificate: CertificatePair) async {
		statusHeadline = "正在解包并使用当前证书重签..."
		progress = 0.72

		do {
			let importedUUID: String = try await withCheckedThrowingContinuation { continuation in
				var resultUUID: String?
				FR.handlePackageFile(
					ipaURL,
					onImported: { res in
						resultUUID = res.importedUUID
					}
				) { err in
					if let err {
						continuation.resume(throwing: err)
					} else if let uuid = resultUUID {
						continuation.resume(returning: uuid)
					} else {
						continuation.resume(throwing: NSError(domain: "SelfUpdate", code: -3, userInfo: [NSLocalizedDescriptionKey: "解包安装包失败"]))
					}
				}
			}

			let fetchReq = Imported.fetchRequest()
			fetchReq.predicate = NSPredicate(format: "uuid == %@", importedUUID)
			fetchReq.fetchLimit = 1
			guard let importedApp = (try? Storage.shared.context.fetch(fetchReq))?.first else {
				throw NSError(domain: "SelfUpdate", code: -4, userInfo: [NSLocalizedDescriptionKey: "未找到解包后的更新对象"])
			}

			// Keep exact current Bundle ID so iOS updates in-place without losing any Documents/workspace data!
			var options = OptionsManager.shared.options
			options.appIdentifier = currentBundleIdentifier
			options.signingOption = .default

			progress = 0.85
			statusHeadline = "正在签名为当前包名 (\(currentBundleIdentifier))..."

			let signedUUID: String = try await withCheckedThrowingContinuation { continuation in
				var outUUID: String?
				FR.signPackageFile(
					importedApp,
					using: options,
					icon: nil,
					certificate: certificate,
					onSignedUUID: { uuid in
						outUUID = uuid
					}
				) { err in
					if let err {
						continuation.resume(throwing: err)
					} else if let uuid = outUUID {
						continuation.resume(returning: uuid)
					} else {
						continuation.resume(throwing: NSError(domain: "SelfUpdate", code: -5, userInfo: [NSLocalizedDescriptionKey: "签名未返回有效 UUID"]))
					}
				}
			}

			// Clean up temporary imported project to keep workspace tidy
			Storage.shared.deleteApp(for: importedApp)

			stepPrepare = .done
			stepInstall = .inProgress
			progress = 1.0
			statusHeadline = "准备就绪，正在拉起原地安装..."
			isBusy = false

			DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
				NotificationCenter.default.post(name: .featherInstallApp, object: signedUUID)
			}
		} catch {
			isBusy = false
			errorMessage = error.localizedDescription
			stepPrepare = .failed(error.localizedDescription)
			statusHeadline = "重签准备失败"
		}
	}
}
