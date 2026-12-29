# Nova Sign

**Nova Sign** 是一款基于开源项目 [Feather](https://github.com/khcrysalis/Feather)（GNU GPL v3.0）深度优化的 iOS 本地自签与插件管理工具。

本公开仓库专门用于：
1. **官方 Release 发布**：托管未签名官方 `NovaSign.ipa` 与 App 内一键更新源；
2. **安全审计源码公开**：公开全部涉及个人隐私与凭证安全的核心模块代码，方便任何人随时审查，验证绝不收集、上传证书、密码、UDID 或 API Key。

---

## 下载与更新
- 前往 [Releases](https://github.com/Shadow1086/NovaSign/releases/latest) 下载最新版 `NovaSign.ipa`；
- 安装后可在 App 内 **设置 → 应用内更新** 一键检查并覆盖升级（自动保留所有工作区、证书、软件源与插件库）。

---

## 安全审计源码目录（`SecurityAudit/`）

| 审计模块 | 文件路径 | 审计说明 |
| --- | --- | --- |
| 证书本地存储 | `SecurityAudit/Certificates/Storage+Certificate.swift` | 证书仅保存在本地 App 沙盒与 CoreData，无任何云端同步或上传 |
| 证书解析与导入 | `SecurityAudit/Certificates/CertificateReader.swift`<br>`SecurityAudit/Certificates/CertificateFileHandler.swift` | 纯本地解析 `.p12` / `.mobileprovision`，密码仅用于本地校验与签名 |
| AI API Key 与请求 | `SecurityAudit/AI/AIAssistantService.swift` | API Key 仅存本地，请求仅直连用户自己填写的 OpenAI 兼容 Base URL |
| 本地脱敏运行日志 | `SecurityAudit/Privacy/AppLogStore.swift` | 上限 48 KB 环形本地日志，自动正则脱敏 Key / Bearer / UDID / Token / 邮箱 / 沙盒路径 |
| 本地备份与恢复 | `SecurityAudit/Privacy/BackupRestoreManager.swift` | 纯离线本地打包/恢复证书与软件源，不经过任何服务器 |
| 应用内更新机制 | `SecurityAudit/Update/SelfUpdateManager.swift` | 锁定仅查询官方 `Shadow1086/NovaSign` Releases，无隐藏上报 |

更多安全细节请参阅 [SECURITY.md](./SECURITY.md)。

---

## 联系与官方群组
- **作者 Telegram**：[@shadowsNova](https://t.me/shadowsNova)
- **官方交流群**：[点击加入 Nova Sign 官方群组](https://t.me/+cPD_4q9e5jI3YjRl)

---

## 开源协议与完整源码获取（GNU GPL v3.0）
- **Nova Sign** 遵循 **GNU General Public License v3.0**（详见 [LICENSE](./LICENSE)），完全无广告。
- 为减少恶意倒卖与一键改名套壳并维持长期维护，完整工程主仓库暂不公开托管；**凡获取官方分发 IPA 的用户，如需对应版本的完整源码归档，请通过 Telegram（[@shadowsNova](https://t.me/shadowsNova)）或官方交流群向作者获取**。
