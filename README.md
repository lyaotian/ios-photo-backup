# iOS Photo Backup

一款使用 SwiftUI 构建的 iOS 相册备份应用，可将照片和视频通过 **SFTP** 备份到你自己的电脑或服务器，并在确认备份后清理设备图库。

> 项目仍在开发中。请先阅读下文的“当前限制”和“安全说明”，再用于真实照片备份。

## 功能

- 扫描系统照片图库，显示照片、视频和待备份数量。
- 将照片及视频资源流式上传到配置的 SFTP 目录；支持暂停和继续。
- 可选择是否允许 PhotoKit 从 iCloud 下载尚未存储在本机的原件。
- 按服务器分别记录备份状态，避免某一服务器上的备份状态影响其他服务器。
- 对远程文件进行 SHA-256 校验和重新核对。
- 以年月整理文件，资源文件名保持稳定；上传先写入临时文件，完成后再重命名。
- 提供已备份项目清理入口，并在删除前提醒 iCloud 照片的同步删除风险。
- SFTP 密码存储在 iOS 钥匙串中。

## 当前限制

- **仅支持 SFTP**，不支持 SMB、FTP 或 FTPS。
- 仅支持用户名和密码认证；暂不支持 SSH 私钥。
- 备份是前台操作，不支持后台自动备份。切换应用或系统挂起可能中断连接；重新打开后可再次启动备份，但不会从当前文件的字节偏移处续传。
- 目前需要完整的照片图库访问权限。
- 暂不提供 App Store 安装包；请使用 Xcode 自行构建。

## 开始使用

1. 在 iPhone 上安装并打开应用，允许访问所有照片和视频。
2. 在“设置”中填写 SFTP 主机、端口、用户名、密码和目标目录，然后测试连接。
3. 返回“备份”页选择目标服务器并开始备份。若原件可能仅存于 iCloud，可在设置中启用“备份 iCloud 文件”。
4. 备份完成后，可在“清理”页选择已备份项目并按提示确认删除。

默认 SFTP 端口为 `22`。目标目录可使用绝对路径；相对路径会相对于 SFTP 登录目录解析。

## 备份目录与文件

应用按拍摄日期组织资源：

```text
<目标目录>/<年份>/<年份-月份>/<文件名>
```

例如：

```text
iPhoneBackup/2026/2026-12/20261213_101107_A1B2C3D4.heic
```

没有拍摄日期的资源会放在 `UnknownDate/` 下。文件名包含拍摄时间和资产标识短码；同一资产中扩展名重复的资源会增加资源类型及序号，避免相互覆盖。上传过程中使用 `.uploading.tmp` 临时文件，完成后再重命名为最终文件名。

## 安全与隐私

- 照片和视频会发送到你配置的 SFTP 服务器；请确认服务器及其存储介质由你信任和控制。
- 登录密码保存在设备钥匙串中，不写入应用的 SwiftData 配置记录。
- SFTP 连接使用 SSH 加密，但**当前实现没有验证或固定服务器主机密钥**。因此无法可靠确认连接到的服务器身份，存在中间人攻击风险。请仅连接可信网络和服务器；不要将其视为适合不可信网络的安全部署。
- 删除图库项目是不可逆风险操作：若开启 iCloud 照片，删除可能同步到 iCloud 及同一 Apple 账户的其他设备。请先在目标服务器确认备份可用，再执行清理。
- 应用不会承诺后台运行、远程存储长期可用或备份自动恢复；建议定期在电脑端检查文件。

## 开发与构建

### 环境要求

- macOS 和 Xcode
- Xcode 版本需支持项目当前配置的 iOS 部署目标（目前为 iOS 27.2）
- 首次构建时，Xcode 会解析项目中的 Swift Package 依赖

### 构建

```sh
xcodebuild -list -project ios-photo-backup.xcodeproj

xcodebuild \
  -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  build
```

### 运行测试

```sh
xcodebuild \
  -project ios-photo-backup.xcodeproj \
  -scheme ios-photo-backup \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  test
```

## 技术栈

- Swift、SwiftUI、SwiftData
- PhotoKit、Keychain Services
- Citadel 与 SwiftNIO（SFTP/SSH）
- Swift Testing 单元测试、XCTest UI 测试目标

## 项目结构

| 文件 | 职责 |
| --- | --- |
| [`ContentView.swift`](ios-photo-backup/ContentView.swift) | 权限、图库扫描、备份/清理/设置页面及用户操作 |
| [`BackupCoordinator.swift`](ios-photo-backup/BackupCoordinator.swift) | 前台备份流程、队列和进度状态 |
| [`BackupPlanning.swift`](ios-photo-backup/BackupPlanning.swift) | 队列排序、目录与文件名、远程备份状态匹配 |
| [`RemoteStorageClient.swift`](ios-photo-backup/RemoteStorageClient.swift) | 远程存储接口与 PhotoKit 资源流式处理 |
| [`SFTPRemoteStorageClient.swift`](ios-photo-backup/SFTPRemoteStorageClient.swift) | Citadel SFTP 传输实现 |
| [`BackupReconciliationService.swift`](ios-photo-backup/BackupReconciliationService.swift) | 本地与远程资源的 SHA-256 校验 |
| [`BackupModels.swift`](ios-photo-backup/BackupModels.swift) | SwiftData 模型及图库索引 |
| [`KeychainCredentialStore.swift`](ios-photo-backup/KeychainCredentialStore.swift) | SFTP 密码的钥匙串存取 |

## 贡献

欢迎提交 Issue 和 Pull Request。涉及照片删除、远程传输或凭据处理的改动，请一并说明风险与测试方式。

## 许可证

仓库目前没有附带 `LICENSE` 文件。公开发布前，请项目维护者选择并添加许可证；在添加前，不应假设本项目已授予复制、修改或分发的许可。
