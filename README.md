# **iOS 相册远程备份 App 产品与技术设计文档**

# **1\. 文档概述与产品定位**

## **1.1 产品目标**

构建一款轻量、可靠的 iOS 纯前台相册备份应用，核心解决用户将手机全量照片与视频快速备份至远程 PC（局域网或通过虚拟局域网/内网穿透连接）的需求，并在备份完成后通过本地数据库状态记录与一键清理功能辅助用户安全释放手机存储空间。

## **1.2 核心范围与明确边界（Non-Goals）**

* **纯前台备份模式**：明确**不支持** iOS 后台静默自动备份（不依赖 `BGProcessingTask` 或后台 `URLSession` 沙盒导出），备份期间 App 保持前台运行并启用屏幕防休眠机制。  
* **忽略自定义专辑**：不按用户自定义相簿分类读取或备份，直接面向系统全量图库，避免同一资产因归属多个相簿而重复备份。  
* **本地数据库状态追踪与一键清理**：已备份资产完全由 App 内 SQLite 数据库记录状态，不在系统相册中新建或修改任何相簿（对系统相册零侵入）；App 内提供“已备份管理”与“一键删除已备份文件”功能，由用户主动触发并经系统级弹窗确认后释放手机空间。

---

# **2\. 核心功能需求与交互流程**

## **2.1 相册权限引导与校验**

* 首次启动或进入首页时，请求 `PHAccessLevel.readWrite`（读写权限）。  
* **强制全量权限校验**：若用户选择"限制访问部分照片（Limited）"或拒绝授权，弹窗明确说明"需要所有照片读写权限才能执行全量备份与一键清理已备份文件"，提供一键跳转系统设置的按钮。

## **2.2 远程 PC 连接配置**

* 支持配置远程 PC 连接参数，涵盖三种主流协议：**SMB 2/3（默认端口 445）**、**SFTP（默认端口 22）** 和 **FTP / FTPS（默认端口 21）**。各协议动态配置字段如下：  
  * **SMB 2/3**：主机地址（IP 或域名）、端口号（默认 445）、共享名称（Share Name）、目标子目录、用户名、密码。  
  * **SFTP**：主机地址、端口号（默认 22）、目标路径、用户名、认证方式（支持密码或 SSH 私钥导入）。  
  * **FTP / FTPS**：主机地址、端口号（默认 21）、目标路径、用户名、密码、传输模式（默认开启被动模式 PASV）、加密选项（明文 FTP 或 Explicit FTPS）。  
* 提供"测试连接"按钮，校验目录读写权限与剩余磁盘空间。  
* 所有密码与 SSH 私钥均强制使用 iOS Keychain 加密存储，禁止明文落盘。

## **2.3 全量扫描与前台备份流程**

1. **差异扫描**：扫描系统全量 `PHAsset`（默认仅包含相机胶卷/本地及 iCloud 图库照片与视频，过滤共享相簿与 iTunes 同步内容），并与本地 SQLite 记录做差集，得出待备份队列。  
2. **前台防休眠与省电模式**：点击"开始备份"后，开启 `UIApplication.shared.isIdleTimerDisabled = true` 防止锁屏中断；提供可选的"暗屏省电遮罩"（降低屏幕亮度显示极简进度，防止误触）。  
3. **实时状态展示**：区分显示当前阶段——"正在从 iCloud 拉取原图"、"正在上传至 PC（显示实时速率与剩余体积）"、"正在校验并标记"。  
4. **暂停与中断恢复**：支持用户手动暂停；若用户切出 App（约 30 秒后系统挂起进程并断开 Socket），切回前台时自动检测连接并从队列中下一个未完成任务或断点继续。

## **2.4 已备份状态追踪与一键清理**

* **纯本地数据库记录（零相簿侵入）**：单个资产上传并校验成功后，仅在本地 SQLite 更新为 `completed` 状态，不在系统相册新建任何专辑。  
* **一键删除已备份文件**：App 内提供“已备份文件管理”页面，汇总展示所有 `completed` 且仍存在于手机本地的资产（显示可释放总空间、支持按时间/大小筛选）。提供显著的“一键删除全部已备份文件”按钮（也支持局部勾选删除），点击后调用 `PHPhotoLibrary.shared().performChanges` 执行 `PHAssetChangeRequest.deleteAssets`，唤起 iOS 系统级确认弹窗，用户确认后移入系统“最近删除”。删除成功后，数据库将对应记录状态更新为 `deleted_locally`。  
* **iCloud 同步删除风险提示（防呆文案）**：在“已备份文件管理”页面顶部常驻提醒，并在用户点击“一键删除”触发系统弹窗前展示明确提示文案：*“请注意：若您的设备开启了‘iCloud 照片’同步，删除本地文件将会同步移除 iCloud 云端及其他同一 Apple ID 设备上的对应照片（进入‘最近删除’保留 30 天）。请确认远程 PC 备份完整无误后再执行清理。”*

---

# **3\. 系统架构与技术选型**

## **3.1 技术栈推荐**

| 模块 | 推荐选型 | 说明 |
| :---- | :---- | :---- |
| **开发语言与 UI** | Swift 5.9+ / SwiftUI | 最低支持 iOS 16.0+ |
| **相册框架** | `PhotoKit` | `PHPhotoLibrary`, `PHAsset`, `PHAssetResourceManager`, `PHAssetCollectionChangeRequest` |
| **网络传输层（抽象接口 \`RemoteStorageClient\`）** | `AMSMB2` / `Citadel` / `libcurl` | 定义统一抽象接口 `RemoteStorageClient`（连接、测速、自动建目录、流式写入、原子重命名、清理临时文件）。底层实现：1. SMB: 基于 libsmb2 的 `AMSMB2`；2. SFTP: `Citadel` (SwiftNIO SSH) 或 `libssh2` 封装；3. FTP/FTPS: 基于 `libcurl` 封装（禁止使用已废弃的 `CFStream` FTP API，规避兼容性与审核风险）。 |
| **本地数据库** | `GRDB.swift` | SQLite 高性能封装，记录资产备份状态与断点信息 |
| **安全存储** | Keychain Services | 安全存储服务器登录凭据 |

## **3.2 分层架构设计**

* **Presentation Layer（SwiftUI）**：首页概览、服务器配置页、全量备份进度页（含防误触暗屏遮罩）、已备份清理页。  
* **Domain / Coordinator Layer（备份调度引擎）**：任务队列管理、并发控制（建议串行或 2 并发以保护内存与带宽）、状态机流转、前台保活与前后台切换监听（`scenePhase`）。  
* **Media Layer（PhotoKit 封装）**：全量资产拉取、多资源拆解、流式读取、`isNetworkAccessAllowed` 控制、系统级资产删除调用。  
* **Transport Layer（远程存储客户端）**：实现 `RemoteStorageClient` 统一抽象接口，管理连接池、临时文件写入、原子重命名与目录自动创建，隔离 SMB/SFTP/FTP 差异。  
* **Persistence Layer（GRDB \+ Keychain）**：状态持久化、已备份资产索引、配置信息存储。

---

# **4\. 核心模块详细技术设计**

## **4.1 全量扫描与过滤策略**

* 使用 `PHAsset.fetchAssets(with: options)` 拉取全量资产，按 `creationDate` 升序排列（从旧到新备份，或提供倒序选项）。  
* **忽略自定义专辑**：完全不调用 `PHAssetCollectionType.album` 进行内容遍历。  
* **数据库去重机制**：基于本地 SQLite 中状态为 `completed` 或 `deleted_locally` 的 `localIdentifier` 直接跳过（并可辅助校验远程文件是否存在）。

## **4.2 流式读取与特殊媒体格式处理**

* **禁止全量加载进内存或沙盒**：必须使用 `PHAssetResourceManager.default().requestData(for:options:dataReceivedHandler:completionHandler:)` 进行分块流式读取（例如每块 1MB–4MB），直接通过 `RemoteStorageClient` 写入远程 PC，避免 4K 长视频导致 OOM（内存溢出）或沙盒空间耗尽。  
* **Live Photo 处理**：一张 Live Photo 通过 `PHAssetResource.assetResources(for: asset)` 会返回多个资源（通常为 `.photo` 静态图和 `.pairedVideo` 短视频）。需在远程 PC 上保持**相同基础文件名**（例如 `20261129_083012_A1B2C3.heic` 与 `20261129_083012_A1B2C3.mov`），以便 PC 端或第三方工具识别配对。  
* **已编辑照片处理**：若资产包含 `.adjustmentData`（`.aae` 文件），默认同时备份原始资源（`.photo`/`.video`）与 `.aae` 调整参数文件，确保无损还原。

## **4.3 iCloud 优化存储拉取策略**

* 配置 `PHAssetResourceRequestOptions` 时设置 `isNetworkAccessAllowed = true`。  
* 注册 `progressHandler` 实时更新 UI 的"iCloud 下载进度"。  
* 若 iCloud 拉取超时或网络错误，将该资产标记为 `failed` 并记录错误原因，自动跳过继续下一个任务，避免阻塞整个备份队列（支持队列末尾统一重试失败项）。

## **4.4 远程 PC 目录与命名规范**

* **目录结构**：`<共享根目录>/<年份>/<YYYY-MM>/`（例如 `/iPhoneBackup/2026/2026-11/`），若 `creationDate` 为空则归入 `/UnknownDate/`。  
* **文件命名**：`<YYYYMMDD_HHMMSS>_<ShortHashOrUUID>.<ext>`（取 `localIdentifier` 前 8 位或短哈希作为后缀，防止同一秒连拍重名覆盖）。  
* **多协议原子写入防损坏**：SMB、SFTP 及 FTP/FTPS 上传时均先写入 `<文件名>.uploading.tmp`，数据完整写入且校验一致后执行原生 Rename 操作重命名为正式文件名，彻底避免因网络中断在 PC 端留下坏文件。  
* **FTP 网络模式与安全提示**：FTP/FTPS 在移动网络及 NAT 环境下必须默认开启 PASV 被动模式；UI 上明确提示用户在外网环境传输时优先选择 SFTP 或 FTPS，避免明文 FTP 凭据泄露。

## **4.5 状态机设计**

每个资产在备份流程中的状态流转如下：

## **2.5 页面架构、Tab 导航与核心流转**

**全局导航结构**：App 底部采用 3 个主 Tab 导航：**备份**（首页）、**清理**（已备份文件管理）、**设置**（配置与日志）；首次未授权时通过全屏拦截页引导，执行备份时通过全屏模态页展示进度与暗屏遮罩。  
**6 个核心页面清单**：  
页面名称  
层级与入口  
核心元素与交互  
**权限引导页**  
启动拦截页（未获完全读写权限时弹出）  
说明为何需要“所有照片”读写权限（全量备份 \+ 一键删除），拦截“仅部分照片”授权，提供一键跳转系统设置按钮。  
**备份首页（Tab 1）**  
App 主入口  
显示当前激活的远程 PC 连接卡片；展示全量图库统计（已备份 / 待备份数量及总大小）；底部提供“开始备份”主按钮。  
**备份执行与暗屏页**  
点击“开始备份”后全屏弹出  
展示实时速率、总进度、当前状态（iCloud 拉取 / 上传 / 校验）、暂停与失败重试入口；支持切换暗屏防误触遮罩（保持屏幕常亮防休眠）。  
**已备份清理页（Tab 2）**  
底部导航或首页快捷入口  
汇总本地仍存留的已备份文件数及可释放总空间；支持按年月/大小筛选多选，顶部或底部常驻“一键删除全部已备份文件”按钮（触发系统级删除弹窗）。  
**服务器管理与配置页**  
首页服务器卡片点击进入 / 设置页二级页  
支持多台 PC 配置切换；动态表单适配 SMB（共享名）、SFTP（密码/SSH 私钥）与 FTP/FTPS（PASV 被动模式/TLS），内置“测试连接”按钮。  
**设置与记录页（Tab 3）**  
底部导航  
控制仅 Wi-Fi 传输、是否拉取 iCloud 原图、Live Photo 与 `.aae` 备份开关、备份顺序（从旧到新/从新到旧），以及失败日志排查。  
**核心流转路径**：首次进入过“权限引导页” → 首页配置并测试“远程 PC” → 进入“备份执行页”完成传输 → 切到“清理页”一键释放手机空间。

```
[pending] ──> [downloading_icloud] ──> [uploading] ──> [verifying] ──> [completed] ──> [deleted_locally]
    │                 │                    │               │                 │
    └─────────────────┴────────────────────┴───────────────┴─────────────────┴───────────> [failed]
```

* 若 App 在 `uploading` 阶段因切后台导致连接断开，重新回到前台时清理远程 `.uploading.tmp` 文件（或支持偏移量续传），并将状态重置为 `pending` 重新调度。

---

# **5\. 本地数据模型设计（SQLite / GRDB）**

## **5.1 备份记录表 `backup_records`**

CREATE TABLE backup\_records (  
local\_identifier TEXT PRIMARY KEY, \-- PHAsset.localIdentifier  
media\_type INTEGER NOT NULL,       \-- 1: Photo, 2: Video  
creation\_date REAL,                \-- Unix timestamp  
total\_bytes INTEGER NOT NULL,      \-- 资产所有资源总字节数  
remote\_dir TEXT NOT NULL,          \-- 目标相对路径，如 2026/2026-11  
remote\_base\_name TEXT NOT NULL,    \-- 不含扩展名的基础文件名  
status TEXT NOT NULL,              \-- pending, uploading, completed, deleted\_locally, failed  
error\_message TEXT,                \-- 失败原因记录  
backed\_up\_at REAL,                 \-- 备份完成时间戳  
deleted\_at REAL,                   \-- 本地清理时间戳  
updated\_at REAL NOT NULL           \-- 最后更新时间  
);  
CREATE INDEX idx\_backup\_status ON backup\_records(status);

````
### 5.2 服务器配置表 `server_configs`

```sql
CREATE TABLE server_configs (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,                -- 别名，如"家里 Windows PC"
    protocol_type TEXT NOT NULL,       -- smb / sftp / ftp / ftps
    host TEXT NOT NULL,                -- IP 或域名
    port INTEGER NOT NULL,             -- 默认 445 / 22 / 21
    share_name TEXT,                   -- 仅 SMB 使用（SFTP/FTP 可为空）
    base_path TEXT NOT NULL,           -- 备份子目录/目标路径
    username TEXT NOT NULL,            -- 密码/私钥存 Keychain，此处仅存用户名
    auth_method TEXT NOT NULL DEFAULT 'password', -- password / ssh_key
    extra_options TEXT,                -- JSON 格式存储协议专属参数（如 FTP pasv 等）
    is_active INTEGER NOT NULL DEFAULT 1
);
```
````

---

# **6\. 异常边界与 App Store 合规要求**

## **6.1 异常边界处理**

* **PC 磁盘空间不足**：写入前或收到 SMB 磁盘满错误码时立即熔断暂停整个队列，弹窗提示用户清理 PC 空间。  
* **用户相册删除取消**：在清理页触发 `deleteAssets` 时，若用户在系统弹窗点击"不允许"，捕获错误并保持页面勾选状态，不做数据变更。  
* **设备电量过低**：监听 `UIDevice.current.batteryLevel`，电量低于 15% 且未充电时弹出友好提示。  
* **iCloud 误删风险防范**：由于“iCloud 照片”为多端镜像同步而非独立冷备份，App 必须在清理流程中通过前置提示文案明确告知联动删除后果，避免用户误以为“只删手机不删云端”。

## **6.2 `Info.plist` 合规权限声明**

必须配置以下 Key 及清晰的中文用途说明，否则提审会被拒：

| Key | 配置说明（中文用途描述） |
| :---- | :---- |
| `NSPhotoLibraryUsageDescription` | 用于读取您的所有照片和视频以备份至远程电脑，并在您主动确认后一键清理已备份的本地文件。 |
|  |  |
| `NSLocalNetworkUsageDescription` | 用于发现并连接您局域网内的个人电脑或存储设备以传输备份文件。 |

---

# **7\. 开发里程碑与验收标准**

| 里程碑 | 核心交付目标 | 验收标准 |
| :---- | :---- | :---- |
| **M1：基础连通与读取** | 权限引导、SMB/SFTP/FTP 连接测试与 `RemoteStorageClient` 抽象层构建、全量 `PHAsset` 扫描 | 1\. 正确引导 `readWrite` 权限；2. 完成 `RemoteStorageClient` 抽象层及 SMB/SFTP/FTP 三种协议的连通性与磁盘读写测试；3. 全量扫描逻辑正常且验证已忽略自定义专辑。 |
| **M2：流式传输与容错** | 多协议分块流式上传、原子重命名、Live Photo 配对、iCloud 原图下载与容错 | 1\. 无内存溢出（OOM）实现大视频传输；2. 验证 SMB/SFTP/FTP 三种协议下的流式分块上传及远程生成 `.tmp` 正确重命名；3. Live Photo 配对保存无误；4. 切后台断开后切回前台能自动恢复断点。 |
| **M3：状态闭环与一键清理** | 完成本地数据库已备份统计、已备份文件列表展示及“一键删除全部已备份文件”的系统级弹窗与状态同步闭环。 | 1\. 成功在本地 SQLite 维护备份状态；2. 清理页成功唤起系统级删除确认弹窗，用户确认后资产安全移入“最近删除”并将状态更新为 `deleted_locally`。 |

