//
//  BackupRestoreManager.swift
//  Feather
//

import Foundation
import CoreData
import SwiftUI
import UniformTypeIdentifiers

struct FeatherBackupPayload: Codable {
	static let currentSchemaVersion = 1

	let schemaVersion: Int
	let createdAt: Date
	let certificates: [CertificateBackupItem]
	let sources: [SourceBackupItem]
	let filterKeywords: [String]
	let isFilterEnabled: Bool
	let deviceUDID: String?
	let sourceUnlockCodes: [String: String]?

	struct CertificateBackupItem: Codable {
		let uuid: String
		let nickname: String?
		let password: String?
		let ppQCheck: Bool
		let expiration: Date?
		let isDefault: Bool
		let p12Filename: String?
		let p12Base64: String?
		let provisionFilename: String?
		let provisionBase64: String?
	}

	struct SourceBackupItem: Codable {
		let identifier: String
		let name: String?
		let sourceURL: String
		let iconURL: String?
	}
}

struct FeatherBackupDocument: FileDocument {
	static var readableContentTypes: [UTType] { [.json] }

	var data: Data

	init(data: Data) {
		self.data = data
	}

	init(configuration: ReadConfiguration) throws {
		self.data = configuration.file.regularFileContents ?? Data()
	}

	func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
		FileWrapper(regularFileWithContents: data)
	}
}

struct BackupRestoreSummary {
	let restoredCertificates: Int
	let skippedCertificates: Int
	let restoredSources: Int
	let skippedSources: Int
	let restoredKeywords: Int

	var descriptionText: String {
		var lines: [String] = []
		lines.append("证书：新增 \(restoredCertificates) 个，跳过已存在 \(skippedCertificates) 个")
		lines.append("软件源：新增 \(restoredSources) 个，跳过已存在 \(skippedSources) 个")
		lines.append("过滤词：新增 \(restoredKeywords) 条")
		return lines.joined(separator: "\n")
	}
}

@MainActor
enum BackupRestoreManager {
	static func defaultBackupFilename() -> String {
		let formatter = DateFormatter()
		formatter.dateFormat = "yyyyMMdd_HHmm"
		return "FeatherBackup_\(formatter.string(from: Date())).json"
	}

	static func createBackupData() throws -> Data {
		let storage = Storage.shared
		let certs = storage.getAllCertificates()
		let sources = storage.getSources()
		let filterManager = SourceFilterManager.shared

		let certItems: [FeatherBackupPayload.CertificateBackupItem] = certs.compactMap { cert in
			guard let uuid = cert.uuid, !uuid.isEmpty else { return nil }
			let p12URL = storage.getFile(.certificate, from: cert)
			let provisionURL = storage.getFile(.provision, from: cert)

			let p12Data = p12URL.flatMap { try? Data(contentsOf: $0) }
			let provisionData = provisionURL.flatMap { try? Data(contentsOf: $0) }

			return FeatherBackupPayload.CertificateBackupItem(
				uuid: uuid,
				nickname: cert.nickname,
				password: cert.password,
				ppQCheck: cert.ppQCheck,
				expiration: cert.expiration,
				isDefault: cert.isDefault,
				p12Filename: p12URL?.lastPathComponent,
				p12Base64: p12Data?.base64EncodedString(),
				provisionFilename: provisionURL?.lastPathComponent,
				provisionBase64: provisionData?.base64EncodedString()
			)
		}

		let sourceItems: [FeatherBackupPayload.SourceBackupItem] = sources.compactMap { source in
			guard
				let identifier = source.identifier, !identifier.isEmpty,
				let urlString = source.sourceURL?.absoluteString, !urlString.isEmpty
			else {
				return nil
			}
			return FeatherBackupPayload.SourceBackupItem(
				identifier: identifier,
				name: source.name,
				sourceURL: urlString,
				iconURL: source.iconURL?.absoluteString
			)
		}

		let unlockManager = SourceUnlockManager.shared
		let payload = FeatherBackupPayload(
			schemaVersion: FeatherBackupPayload.currentSchemaVersion,
			createdAt: Date(),
			certificates: certItems,
			sources: sourceItems,
			filterKeywords: filterManager.keywords,
			isFilterEnabled: filterManager.isFilterEnabled,
			deviceUDID: unlockManager.deviceUDID.isEmpty ? nil : unlockManager.deviceUDID,
			sourceUnlockCodes: unlockManager.unlockCodes.isEmpty ? nil : unlockManager.unlockCodes
		)

		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
		encoder.dateEncodingStrategy = .iso8601
		return try encoder.encode(payload)
	}

	static func restoreBackup(from fileURL: URL) throws -> BackupRestoreSummary {
		let accessed = fileURL.startAccessingSecurityScopedResource()
		defer {
			if accessed {
				fileURL.stopAccessingSecurityScopedResource()
			}
		}

		let data = try Data(contentsOf: fileURL)
		return try restoreBackup(from: data)
	}

	static func restoreBackup(from data: Data) throws -> BackupRestoreSummary {
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .iso8601
		let payload = try decoder.decode(FeatherBackupPayload.self, from: data)

		let storage = Storage.shared
		let fm = FileManager.default
		let existingCertUUIDs = Set(storage.getAllCertificates().compactMap(\.uuid))

		var restoredCerts = 0
		var skippedCerts = 0
		var restoredSources = 0
		var skippedSources = 0
		var createdCertDirs: [URL] = []

		do {
		for item in payload.certificates {
			if existingCertUUIDs.contains(item.uuid) {
				skippedCerts += 1
				continue
			}

			let safeUUID = URL(fileURLWithPath: item.uuid).lastPathComponent
			guard !safeUUID.isEmpty, safeUUID == item.uuid, !safeUUID.contains("..") else {
				skippedCerts += 1
				continue
			}

			let certDir = fm.certificates(safeUUID)
			let certDirExisted = fm.fileExists(atPath: certDir.path)
			let certDirPrefix = certDir.standardizedFileURL.path.hasSuffix("/")
				? certDir.standardizedFileURL.path
				: certDir.standardizedFileURL.path + "/"
			var restoredProvisionURL: URL?
			try fm.createDirectory(at: certDir, withIntermediateDirectories: true)
			if !certDirExisted {
				createdCertDirs.append(certDir)
			}

			if let p12Base64 = item.p12Base64 {
				guard let p12Data = Data(base64Encoded: p12Base64) else {
					throw NSError(domain: "BackupRestore", code: -12, userInfo: [NSLocalizedDescriptionKey: "备份中的 P12 数据无效"])
				}
				let rawName = (item.p12Filename?.isEmpty == false ? item.p12Filename! : "certificate.p12")
				let safeName = URL(fileURLWithPath: rawName).lastPathComponent
				let target = certDir.appendingPathComponent(safeName.isEmpty ? "certificate.p12" : safeName)
				guard target.standardizedFileURL.path.hasPrefix(certDirPrefix) else {
					throw NSError(domain: "BackupRestore", code: -10, userInfo: [NSLocalizedDescriptionKey: "备份文件中包含非法证书文件名"])
				}
				try p12Data.write(to: target)
			}

			if let provBase64 = item.provisionBase64 {
				guard let provData = Data(base64Encoded: provBase64) else {
					throw NSError(domain: "BackupRestore", code: -13, userInfo: [NSLocalizedDescriptionKey: "备份中的描述文件数据无效"])
				}
				let rawName = (item.provisionFilename?.isEmpty == false ? item.provisionFilename! : "profile.mobileprovision")
				let safeName = URL(fileURLWithPath: rawName).lastPathComponent
				let target = certDir.appendingPathComponent(safeName.isEmpty ? "profile.mobileprovision" : safeName)
				guard target.standardizedFileURL.path.hasPrefix(certDirPrefix) else {
					throw NSError(domain: "BackupRestore", code: -11, userInfo: [NSLocalizedDescriptionKey: "备份文件中包含非法描述文件名"])
				}
				try provData.write(to: target)
				restoredProvisionURL = target
			}
			if let restoredProvisionURL, CertificateReader(restoredProvisionURL).decoded == nil {
				throw NSError(domain: "BackupRestore", code: -14, userInfo: [NSLocalizedDescriptionKey: "备份中的描述文件校验失败"])
			}

			let newCert = CertificatePair(context: storage.context)
			newCert.uuid = item.uuid
			newCert.date = Date()
			newCert.nickname = item.nickname
			newCert.password = item.password
			newCert.ppQCheck = item.ppQCheck
			newCert.expiration = item.expiration ?? Date()
			newCert.isDefault = item.isDefault
			restoredCerts += 1
		}

		for item in payload.sources {
			guard let url = URL(string: item.sourceURL) else { continue }
			if storage.sourceExists(item.identifier) {
				skippedSources += 1
				continue
			}

			let newSource = AltSource(context: storage.context)
			newSource.identifier = item.identifier
			newSource.name = item.name ?? "Unknown"
			newSource.sourceURL = url
			newSource.iconURL = item.iconURL.flatMap(URL.init(string:))
			newSource.date = Date()
			restoredSources += 1
		}

		try storage.saveContextSync()
		} catch {
			storage.context.rollback()
			for directory in createdCertDirs {
				try? fm.removeItem(at: directory)
			}
			throw error
		}

		let filterManager = SourceFilterManager.shared
		let beforeCount = filterManager.keywords.count
		for keyword in payload.filterKeywords {
			filterManager.addKeyword(keyword)
		}
		filterManager.isFilterEnabled = payload.isFilterEnabled
		let addedKeywords = max(0, filterManager.keywords.count - beforeCount)

		let unlockManager = SourceUnlockManager.shared
		if let savedUDID = payload.deviceUDID, !savedUDID.isEmpty {
			unlockManager.deviceUDID = savedUDID
		}
		if let savedCodes = payload.sourceUnlockCodes {
			for (k, v) in savedCodes {
				unlockManager.unlockCodes[k] = v
			}
		}

		if restoredSources > 0 || payload.deviceUDID != nil {
			NotificationCenter.default.post(name: .featherSourcesDidUpdate, object: nil)
		}

		return BackupRestoreSummary(
			restoredCertificates: restoredCerts,
			skippedCertificates: skippedCerts,
			restoredSources: restoredSources,
			skippedSources: skippedSources,
			restoredKeywords: addedKeywords
		)
	}
}
