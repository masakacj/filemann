# FileMann 归档与队列重构方案（2026-12-01）

## 结论

需要**分阶段重构传输核心**，不要一次性重写整个 App。已上线实现的 `ArchiveViewModel` 超过 2,400 行，混合了 Share Inbox 导入、NAS 权限探测、重复扫描、URLSession 调度、完成校验、状态持久化、系统后台唤醒、缓存清理与 SwiftUI 状态管理。该结构容易造成不同回调同时修改同一任务，且失联的后台任务可能维持一个永远不会结束的“上传中”状态。

注意：用户反馈“156 项只有 150 项显示”，**目前未发现任何 150 项硬编码上限**。现有源代码的多个路径会减少显示集合：
- Share Extension 实际得到的 provider 数量可能少于 Photos 用户选择数量
- 分享扩展部分 provider 可能失败、被判为不支持或未处理
- 主 App 的 `importShareInbox()` 曾跳过已有任务、空文件、不支持格式和读取失败，却不记录数量
- 传输页面“只看待命名”的筛选会隐藏其他行
- NAS 浏览页过去曾过滤 `.other` 媒体格式
- FileMann 媒体库默认只扫描映射目录的直接子文件（不递归）

实际缺哪 6 项，必须在真机记录各阶段数量之后才能下结论，不能靠估计补写 6 条成功记录。

## 阶段 A：可观测性与不丢任务（本 PR）

- 分享扩展每一批建立持久审计：系统实际交付、已处理、已暂存、不支持、失败、未处理。扩展异常退出时审计也不会伪装成“全部完成”
- 主 App 对 Share Inbox 的每个可见文件逐项记账：新增、已入队、未支持、空/不可读、导入失败
- 传输页同时显示队列总量 / 当前显示量、验证成功、上传中、排队、暂停、失败、待命名和异常的任务 ID
- NAS 媒体浏览不再悄悄隐藏非图片/非视频类型；使用无法预览的普通文件图标，并提示数量
- URLSession 系统任务已经消失却仍标为 uploading 的任务转入 paused + 待核验，而不是算作成功或永久阻塞队列；恢复前仍需要按原 NAS endpoint 和路径验证
- CI 回归 156/150 账目、掉线任务、不重复认定成功、分享中断/完成等情况

## 阶段 B：队列引擎与可靠恢复（下一独立 PR）

1. 拆分 `ArchiveViewModel` 为 UI 状态读取层和单一 `TransferOrchestrator` actor
2. 任务状态转换统一：`ready → checking → submitted → transferring → verifying → verified`；失败明确为 `retryable` / `blocked-by-name` / `blocked-by-access` / `fatal`，独立维护最后错误、重试次数、操作幂等键和提交的 URLSession identifier
3. `TaskStore` 不再高频对全部任务双写 JSON 和 UserDefaults。设计迁移版本、原子写入、可恢复 WAL/备份、写入失败可观测、按任务/批次 checkpoint，而不是每收到进度回调就重写整个列表
4. 恢复顺序固定为 `reconnect sessions → replay receipts → inspect live tasks → reconcile NAS partial/final → resume eligible queue`；同一个 taskID 不会二次提交
5. 分离 `DuplicateScanner`：首次同大小/哈希验证与 NAS 清单按批次复用；对重新出现的文件实时查重；每次恢复不重复全库扫描
6. 上传错误分级退避重试与失败报告；不因一个坏文件阻塞后面的好文件。以连续性、CPU、磁盘水位与电量评估真正的最大并发，不盲目升到 64 路
7. 前台保持明确的持续调度窗口，后台已提交交给 iOS URLSession。BGTask 只负责机会性补队列，不能宣称能绕过系统让 App 永久后台运行

## 阶段 C：暂存空间所有权（下一独立 PR）

- FileMann 自有 staging 放进明确目录、每项由 `taskID` 关联、记录来源和生命周期
- iOS 后台上传使用文件任务时可能建立系统临时副本；必须把系统空间与 App 自有缓存分开统计，不承诺能直接删除系统 daemon 的副本
- 回收前要求持久队列无引用、URLSession 无活跃/结束中任务、NAS 已确认落盘；清理只操作可证明由 FileMann 创建的文件
- 显示“占用总量 / App 所属 / OS 代管 / 可安全回收 / 尚在使用”，避免“清理完成却还占 2.9 GB”而无解释

## 发布验收门槛

- 分享导入：至少 156 项 HEIC/JPG/MOV/MP4（含 Live Photo）逐项记录，`收到 = 已暂存 + 失败 + 未支持 + 未处理`；“队列显示”有明确总量和筛选数量
- 大批量：至少 223 个任务，至少 10 次前台退后台、断 Wi-Fi、路由故障、系统终止、再启动；每次状态经过核验，不重传已落盘的项目，不出现永久上传中
- 目标存储：完成后所有 FileMann 自有临时文件可按引用安全回收，NAS/Photos 原件零误删；OS 代管空间需单独标示
- CI：全套单元/UI/WebDAV 测试、arm64 IPA 构建、签名安装中心实际返回成功；发布前对单台真机做有记录的长时间锁屏测试
- 从旧版升级：保留 JSON 队列、旧 App Group、URLSession 三套历史会话标识和已有成功收据；不得强制清空/重导入
- 所有“成功”以原 NAS endpoint、目标真实路径和字节数的验证记录为准；WebDAV 服务器不支持可恢复上传时不承诺从断开字节处继续

## 不作为本次 PR 成功标准的事项

本 PR 提供计数可见性并修复明确的 orphaned-upload 状态处理；并**不**代表完整重构 B/C 已完成，也不代表 iOS 保证后台上传 156/223 项不停顿。真正能否运行连续长批次需在设备上做端到端测试。
