<div align="center">
  <img src="images/app-icon.png" alt="iOS Photo Backup 应用图标" width="112" />

  <h1>iOS Photo Backup</h1>
  <p><strong>把珍贵回忆，备份到你自己的服务器。</strong></p>
  <p>一款面向 iPhone 的相册备份应用，通过 SFTP 将照片与视频传到你掌控的远程存储。</p>
</div>

<p align="center">
  <img src="images/hero.svg" alt="iOS Photo Backup 宣传图：从 iPhone 相册将照片安全备份到远程服务器" width="100%" />
</p>

> 宣传图为产品示意插画，并非应用实际界面截图。应用仍在开发中；在备份真实照片前，请先阅读[当前限制](#当前限制)和[安全与隐私](#安全与隐私)。

## 让相册备份，回到自己手中

照片留在手机里固然方便，但重要回忆也值得有一份由自己掌控的副本。iOS Photo Backup 将 iPhone 照片图库通过加密的 SFTP 连接传到你配置的电脑或服务器；按日期整理文件，并提供远程文件校验，让备份过程清楚、可检查。

| 🗂️ 有序归档 | 📡 直接传输 | 🔍 备份可核对 |
| --- | --- | --- |
| 按年份和月份整理照片、视频资源 | 通过 SFTP 上传到自己的远程目录 | 使用 SHA-256 重新核对本地与远程文件 |

## 功能一览

- **浏览备份状态**：扫描照片图库，查看图库概况和所选服务器的待备份项目。
- **流式上传**：通过 PhotoKit 分块读取照片与视频资源，不必将整个资源一次性载入内存；备份过程中可暂停或继续。
- **按服务器分别追踪**：不同服务器各自记录备份状态，换一台电脑也能建立独立副本。
- **减少覆盖风险**：按拍摄日期生成目录与稳定文件名；上传先写入临时文件，完成后再重命名。
- **校验远程副本**：比较资源大小并重新计算 SHA-256，帮助发现缺失或不一致的文件。
- **可选清理入口**：查看已备份项目并按系统流程确认删除；删除前会提示 iCloud 照片的同步影响。
- **凭据妥善保存**：SFTP 密码保存在 iOS 钥匙串中，不存入 SwiftData 配置记录。

## 开始使用

### 运行环境

- macOS 与 Xcode
- 使用 Xcode 打开 `ios-photo-backup.xcodeproj`
- Xcode 需支持项目当前配置的 iOS 部署目标（iOS 27.2）
- 首次构建时，Xcode 会解析项目中的 Swift Package 依赖

### 配置并开始备份

1. 在 Xcode 中构建并运行应用，按提示授予照片图库访问权限。
2. 打开**设置**，添加 SFTP 服务器并填写主机、端口、用户名、密码和目标目录，然后测试连接。
3. 返回**备份**页面，选择目标服务器并开始备份。若原件可能仅存于 iCloud，可按需启用“备份 iCloud 文件”。
4. 备份后可在应用中发起远程校验；确认远程文件可用后，再考虑使用**清理**功能。

默认 SFTP 端口为 `22`。目标目录可使用绝对路径；相对路径相对于 SFTP 登录目录解析。

### 从 Xcode 构建和测试

```sh
xcodebuild -list -project ios-photo-backup.xcodeproj

xcodebuild \
  -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  build

xcodebuild \
  -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  test
```

## 文件如何归档

应用按资源拍摄日期组织远程目录：

```text
<目标目录>/<年份>/<年份-月份>/<文件名>
```

例如：

```text
iPhoneBackup/2026/2026-12/20261213_101107_<SHA-256>.heic
```

没有拍摄日期的资源会放在 `UnknownDate/` 下。文件名包含拍摄时间和完整资产本地标识符的 SHA-256 摘要；同一资产中扩展名重复的资源会增加资源类型及序号，避免相互覆盖。上传过程中使用 `.uploading.tmp` 临时文件，完成后再重命名为最终文件名。

## 当前限制

- **仅支持 SFTP**，不支持 SMB、FTP 或 FTPS。
- **仅支持用户名和密码认证**，暂不支持 SSH 私钥。
- **仅支持前台备份**：切换应用或系统挂起可能中断连接。重新打开后可再次启动备份，但不会从当前文件的字节偏移处续传。
- 目前需要完整的照片图库访问权限。
- 暂不提供 App Store 安装包；请使用 Xcode 自行构建。

## 安全与隐私

- 照片和视频会传输到你配置的 SFTP 服务器。请确保服务器及其存储介质由你信任和控制。
- SSH 会加密 SFTP 连接，但**当前实现没有验证或固定服务器主机密钥**，因此无法可靠确认服务器身份，存在中间人攻击风险。请仅连接可信网络和服务器；不要将当前实现视为适合不可信网络的安全部署。
- 密码保存在设备钥匙串中；应用配置记录只保存凭据标识符。
- 删除图库项目有不可逆风险。开启 iCloud 照片时，删除可能同步到 iCloud 和同一 Apple 账户的其他设备。请先在目标服务器确认备份可用，再执行清理。
- 不承诺后台运行、远程存储长期可用或备份自动恢复；建议定期在电脑端检查文件。

## 技术栈

Swift、SwiftUI、SwiftData、PhotoKit、Keychain Services、Citadel / SwiftNIO（SFTP / SSH）、Swift Testing 与 XCTest。

## 项目结构

| 文件 | 职责 |
| --- | --- |
| [`ContentView.swift`](ios-photo-backup/ContentView.swift) | 权限、图库扫描、备份 / 清理 / 设置页面及用户操作 |
| [`BackupCoordinator.swift`](ios-photo-backup/BackupCoordinator.swift) | 前台备份流程、队列和进度状态 |
| [`BackupPlanning.swift`](ios-photo-backup/BackupPlanning.swift) | 队列排序、目录与文件名、远程备份状态匹配 |
| [`RemoteStorageClient.swift`](ios-photo-backup/RemoteStorageClient.swift) | 远程存储接口与 PhotoKit 资源流式处理 |
| [`SFTPRemoteStorageClient.swift`](ios-photo-backup/SFTPRemoteStorageClient.swift) | Citadel SFTP 传输实现 |
| [`BackupReconciliationService.swift`](ios-photo-backup/BackupReconciliationService.swift) | 本地与远程资源的 SHA-256 校验 |
| [`BackupModels.swift`](ios-photo-backup/BackupModels.swift) | SwiftData 模型及图库索引 |
| [`KeychainCredentialStore.swift`](ios-photo-backup/KeychainCredentialStore.swift) | SFTP 密码的钥匙串存取 |

## 图片资源

- [`images/app-icon.png`](images/app-icon.png)：应用图标
- [`images/hero.svg`](images/hero.svg)：README 宣传主视觉（示意插画）

## 贡献与许可

欢迎提交 Issue 和 Pull Request。涉及照片删除、远程传输或凭据处理的改动，请一并说明风险与测试方式。

仓库目前没有附带 `LICENSE` 文件。公开发布前，请项目维护者选择并添加许可证；在添加前，不应假设本项目已授予复制、修改或分发的许可。
