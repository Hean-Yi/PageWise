# PageWise 验证记录

本文按版本倒序记录实际执行过的自动化测试、真机/真模型抽检与构建校验结果，并明确标注未覆盖边界。

---

## v0.6.0（2026-11-29，待视觉验收）Agent Harness、书目基础设施与工作流增强

### 本版本核心验证

### 2026-11-29 · 自我改进闭环、Harness/存储优化与隐式工作流增强
- **NoteReview 游标稳定性**：修复完整一轮在同一时间戳结束时把该笔记再次排期的问题；游标持久化到 SQLite，跨会话恢复时不再重复触发。
- **自我改进与 MemorySleep 精确化**：打通 `ImplicitFeedbackEngine` 检索点击 RRF 权重闭环（30 天指数衰减 + 按书架隔离），新增本地 L1→L2→L3 程序性自省 `AgentProceduralMemory`（捕获笔记回滚与工具校验失败）；修复 `MemorySleep` 整批连坐失效（精确收敛至组内成员与传递依赖）、单条锚点召回防向量平均化稀释，并为 `MemorySleep` / `NoteReview` 补充 Markdown JSON 围栏容错。验证：`SelfImprovementTests`、`MemorySleepTests`、`MemorySleepSuccessionTests`、`AgentTrajectoryEvalTests` 共 36 项通过。
- **Agent Harness、性能与存储基建**：`AgentBatchDispatcher` 支持混合批次只读并发+写操作串行调度；`AgentContextCompactor` 优化为 $O(N)$ 增量字节估算；`AgentClient` / `AgentLoopRunner` 兼容跨轮重复 `tool_call.id` 自动加盐；预编译热路径正则；`LibraryStore` 复用 SQLite 长连接并结合 `stat()` 设备号+inode 校验防止目录移走后写入陈旧句柄；`PDFImporter` 改为 256 KiB 分块流式 SHA-256 与系统文件复制；消除 `scopeIncludes` 与 `personalContext` 组装重复逻辑并增加 `ReaderModel` $O(1)$ 论文索引缓存。验证：`AgentHarnessTests`、`AgentContextCompactorTests`、`AgentTests`、`AgentTrajectoryEvalTests` 共 113 项通过；`LibraryStoreTests`、`IncrementalPersistenceTests`、`BatchImportTests`、`PublisherFileImportTests`、`readingNoteSaveFailureRetainsDraftAndCanRetry` 共 47 项通过。
- **隐式工作流与科研效率增强**：AI 精读新增隐式论文类型自动路由（实证 / 理论 / 综述 / 系统，无需用户选模板）；阅读/翻译/助读链路对扫描页隐式触发设备端 Vision OCR；阅读器与书库统一为「科研助理」隐式范围切换；为各内置服务商预设默认推荐 `defaultFastModel`；新增 APA / IEEE / GB/T 7714 引用复制、`@ 论文` 一键生成多篇对比矩阵与 `pagewise://import` 深链抓取。验证：`Batch4EnhancementTests`、`CloseReadingEngineTests`、`BibTeXFormatterTests`、`SettingsTests`、`PDFBilingualSessionTests` 共 34 项通过；全仓 `swift-format lint --strict` 零警告通过；`ReaderSmoke` 离线端到端冒烟通过。
- **自进化深度加固与记忆语义缺陷修复（2026-12-01）**：
  - 修复检索点击反馈跨书架泄漏（新增 `scopedRetrieval` 并在全链路检索调用透传 `shelfID`，有书架时严格隔离、无书架时回退全局）；将 `ImplicitFeedbackStore` / `AgentProceduralMemoryStore` 改为 actor 内串行读-改-写以消除快速并发写入竞态。
  - 修复「撤销上次整理」仅恢复派生关联未回滚主库 `invalidAt`/`supersededBy` 的语义 bug（在 `accept` 时快照 `lastSupersededPairs` 并通过 `.unsupersede` 原子恢复旧记忆可召回状态）；`MemorySleepEdition.batch` 改为 `lastReviewedScope` 轮询调度防止大书库书架饥饿。
  - 统一语义路径显著性衰减（`ResearchMemory.relevant` 在语义排序前乘 `salienceWeight`），并在 `MemoryItem` 新增显式持久化 `Kind`（兼容旧库确定性推断）。
  - 深化 L1→L2→L3 自进化闭环：引入 `AgentClient.knownToolNames` 静态 Allowlist 双重拦截恶意/未知 `target`、跨轮次晋升门控（`distinctTurnIDs >= 2` 防单轮批量放大）、正向结果自动衰减（`recordPositiveOutcome`）、`assistantRetried` 真实接入与 `sourceEventIDs` 审计撤销。
  - **验证**：补齐全部 7 项评测缺口，`SelfImprovementTests`、`PaperAssistantPromptTests`、`MemorySleepTests`、`MemorySleepSuccessionTests`、`PaperMemoryTests`、`LibraryAgentTests`、`AgentTrajectoryEvalTests`、`AgentTests` 共 **163 项**全部通过（`1.50 s`）；全仓 `swift-format lint --strict` 零警告通过。
- **代码审查第一阶段止血修复（2026-12-01）**：
  - **Agent / 思考链 / 记忆修复**：修复论文助读 `search_library` 缺少结果 ID 导致 `AgentLoopRunner` 误触发空转熔断（补齐 `paper_id`/`block_id` 并在 `extractResultIDs` 兼容 `citation_id`）；修复未闭合 `<think>` 降级为正文时未发 `onReasoning("")` 导致思考区与正文双份显示；将 `AgentBatchDispatcher.dispatch` 改为以写操作为因果屏障的连续只读分段并发；将本地快捷记忆命令改为 `async` 等待 `await save()` 后确认并补齐 `$0.isActive` 过滤（同时在 `LibraryAgent` 与论文助读对齐先偏好后研究记忆的拦截顺序）；为 `MemorySleepSession.endForegroundWork()` 补齐 `max(0, ...)` 下界保护。
  - **UI 交互修复**：窗口拖拽导入放行 `.bib`；书架空状态按筛选/收藏/已读/书架区分文案并在筛选为空时提供「清除筛选」；助读侧栏与精读入口未配置 Key 时透传 `pendingSettingsAction` 实现保存设置后自动续接。
  - **验证**：`swift-format lint --strict` 零警告通过；`AgentHarnessTests`、`StreamingTests`、`PaperAssistantPromptTests`、`PaperMemoryTests`、`AgentTrajectoryEvalTests`、`LibraryAgentTests` 共 **129 项**测试全部通过；macOS `xcodebuild` 构建通过（注：全量 857 项测试中 1 项与本次无关的既有 `BatchImportTests.swift:140` 失败，已保留原状；UI 变动尚未做 Mac 实窗 Computer Use 视觉验收）。
- **代码审查第二阶段 · Agent 自进化闭环与协议加固（2026-12-01）**：
  - **强类型归因与自进化闭环**：引入 `AgentToolErrorKind` 与 `ReaderError.toolValidation`，废弃脆弱的中文子串匹配；升级 `AgentProceduralProfile` 按 `errorKind` 生成精准可执行提示，并新增 `noteReviewHint` 注入 `NoteReviewActions.reviewNoteBatch` 闭合笔记回滚教训；补齐 `.noteRevisionRolledBack`、`.assistantRetried` 与论文助读双入口的正向结果退场（`recordPositiveOutcome`），统一读写书架作用域并排除网络/配置类重发误归因。
  - **双助理门控与协议兼容**：`AgentToolGroup` 补齐 `search_web` 覆盖全部 26 个工具，统一 `violatesSingleCallConstraint` 接入 `LibraryAgent` 与 `AssistantActions`；`ChatCompletionStreamDecoder` 兼容单工具流式 delta 省略 `index`、透出帧内 429 为 `ModelStreamFailure.rateLimited` 以复用 `AgentClient` 自动重试，并复用同一 `<think>` 状态机处理非流式响应；无 `onReasoning` 回调时思考流不再提前锁死断线重试。
  - **NoteReview 调度与关系改进**：积压未完时缩短调度间隔（`min(180s, interval)`），输出预算按批内笔记数动态扩展（`1,200–3,200` tokens），缓存关系感知新增笔记，收紧冲突否定正则减少学术文本误报；`AgentHarnessSupport.verifyFullRequestPrefixStability` 改为结构化 JSON 比对 `tools`。
  - **验证**：`swift-format lint --strict` 零警告通过；`SelfImprovementTests`、`AgentHarnessTests`、`StreamingTests`、`AgentTests`、`PaperAssistantPromptTests`、`PaperMemoryTests`、`AgentTrajectoryEvalTests`、`LibraryAgentTests` 共 **163 项**测试全部通过（`1.74 s`）；macOS `xcodebuild` 构建通过。
- **代码审查第三阶段 · 基建性能与 UX 精雕（2026-12-01）**：
  - **存储与检索基建优化**：`SemanticVectorCache` 升级为复用 SQLite 持久长连接（带 `stat()` inode/设备号校验防止文件被外部替换后写入陈旧句柄），`SemanticPassageIndex.fill()` 落盘批大小从 4 提升至 64（末尾 `defer` 刷盘），消除大量高频开关库开销；`PaperFileRemoval.finishFileRemoval` 补齐清理 `NoteBindings/<id>.json` 孤儿文件；`VaultService.notes()` 增加按 `(path, size, mtime)` 缓存，避免每次论文助读提问全盘重读 Obsidian Markdown 文件。
  - **UX 精雕与安全保护**：阅读器内切入全库检索模式（`.library`）时，在 `WorkspaceAssistantSidebar` 顶部显示显式「← 返回当前论文助读」返回条；为助理结果卡「移除书架」补齐确认对话框；为 `MemoryView` 删除单条研究记忆增加顶部「撤销」恢复条；同步 `QuickStartGuide` 术语为「科研助理」。
  - **验证**：`swift-format lint --strict` 零警告通过；`SemanticPassageIndexTests`、`SemanticVectorMatrixTests`、`PaperDeletionWorkflowTests`、`NoteWriterTests`、`QuickStartNavigationTests` 共 **30 项**测试全部通过（`0.43 s`）；macOS `xcodebuild` 构建通过（UI 变动尚未做 Mac 实窗 Computer Use 视觉验收）。
- **跨论文知识网络 M1/M2/M3（2026-12-01）**：
  - **M1 确定性骨架与 PPR 引擎**：新增 `KnowledgeGraph`、`KnowledgeGraphEngine` 与 `KnowledgeGraphStore`（`DerivedIndexes/knowledge_graph.sqlite`，持久长连接 + inode 校验 + 可删库重建）；零 Token 提取参考文献直接引用（`cites`）、文献耦合（`bib_coupled`）、笔记引用与 `pagewise://open` 深链（`note_links`/`compared_with`）及同作者边，配合纯内存稀疏矩阵 Personalized PageRank（1–2 跳多跳扩散）。
  - **M2 Agent 工具与预览脉络**：新增只读工具 `explore_paper_graph` 注册至 `AgentToolGroup.librarySearch` 与 `AgentToolConcurrency.readOnlyTools`；在 `ShelfPaperPreview` 新增「库内关联脉络」卡片支持点击直跳关联论文。
  - **M3 双时态语义论断层与书架谱系视图**：支持按需由 `fastModel` 从阅读笔记增量抽取强语义学术三元组（`improves_over`/`conflicts_with`/`evaluates_on`/`extends`/`reproduces`）并按 `sourceRevisionHash` 双时态失效；新增按年份分层的 `ShelfKnowledgeGraphView` 书架关联脉络视图并在 `LibraryWorkspaceView` 顶栏提供「脉络」入口。
  - **验证**：`swift-format lint --strict` 零警告通过；`KnowledgeGraphTests`、`AgentHarnessTests`、`AgentTests`、`LibraryAgentTests`、`PaperPreviewTests` 共 **94 项**测试全部通过（`1.59 s`）；macOS `xcodebuild` 构建通过（`ShelfPaperPreview` 与 `ShelfKnowledgeGraphView` 尚未做 Mac 实窗 Computer Use 视觉验收）。
- **持久化 FTS5、图谱 × E5 深度融合与高频 UX 收口（2026-12-01）**：
  - **持久化 FTS5 + 三路统一 RRF**：`LibraryFTSIndex` 持久化至 `DerivedIndexes/search.sqlite`（含 `paper_fts_meta` 指纹去重与 `paper_fts_rows` rowid O(1) 删除）；`LibraryAgentSearchIndex.search` 将 FTS5 BM25、4-bit E5 向量与知识图谱 PPR 整合为单一 RRF 管线，消除两套并行检索策略；`KnowledgeGraphEngine.consolidateSemanticEntities` 复用内置 4-bit E5 自动合并语义实体别名，并对纯原版 PDF 尾 3 页做一次性参考文献抽取。
  - **高频 UX 收口（去重）**：在 `BibTeXActions.citationMenuItems` 统一 5 种引用格式（BibTeX / APA / IEEE / GB/T 7714 / CSL-JSON）并在封面右键、书目预览与阅读器顶栏三处复用；精简阅读器底栏重复的「高亮」按钮；为书库助理新增 `DerivedIndexes/agent_sessions.json` 轻量派生持久化（`LibraryView` 启动自动恢复，`reset()` 清除，隐私轮不落盘）。
  - **验证**：`swift-format lint --strict` 零警告通过；`KnowledgeGraphTests`、`SemanticPassageIndexTests`、`LibraryPaperSearchTests`、`LibraryAgentTests`、`PaperPreviewTests` 共 **79 项 + 71 项**测试全部通过；macOS `xcodebuild` 构建通过（新增 UI 变动尚未做 Mac 实窗 Computer Use 视觉验收）。
- **红队复审缺陷修复与代码去重收口（2026-12-01）**：
  - **P0/P1/P2 缺陷修复**：`KnowledgeGraphStore` 新增 `replaceSemanticLayer` 并在实体别名合并后原子替换语义层（修复重复边共存）；`consolidateSemanticEntities` 补齐 `shelfID` 隔离校验并保留 `scannedNoteHashes`/`dismissedEdgeIDs`；`LibraryFTSIndex` 新增 `allPaperIDs()` 在 `LibraryAgentSearchIndex.refresh` 清理冷启动前的已删孤儿论文并在 `toAgentHits` 过滤幽灵命中；`ReaderModel.load()` 增加低优先级后台 `refreshKnowledgeGraph()` 预热确保冷启动即启用三路 PPR 融合；`LibraryAgent.restorePersistedTurnsIfEmpty()` 同步重建 `history` 与 `historySettings` 使重启后追问具备上下文；`NoteReviewSession` 增加 `evaluatedRelationWatermarks` 消除无关新笔记导致的永久缓存抖动。
  - **代码与抽象去重**：移除冗余类型 `AgentToolValidationError`，全量统一至 `ReaderError.toolValidation`（含 `AgentToolArguments` 全部参数校验）；提取共享 `ReaderModel.buildGraphExplorationPayload` 消除书库助理与论文助读约 150 行重复图谱序列化代码；提取共享 `SQLitePersistentHandle` 供 `SemanticVectorCache` 与 `KnowledgeGraphStore` 复用；精简 `AgentToolGroup.violatesSingleCallConstraint`。
  - **验证**：`swift-format lint --strict` 零警告通过；`KnowledgeGraphTests`、`SelfImprovementTests`、`AgentHarnessTests`、`AgentTests`、`LibraryAgentTests`、`PaperAssistantPromptTests`、`PaperMemoryTests`、`SemanticPassageIndexTests`、`LibraryPaperSearchTests` 共 **149 项**测试全部通过（`2.50 s`，含实体隔离/语义层替换、FTS5 冷启动清理与重启历史续接 3 项新增回归测试）；macOS `xcodebuild` 构建通过（无新增 UI 变更，未执行 Mac 实窗 Computer Use 视觉验收）。
- **全仓最小化冗余代码治理与约束固化（2026-12-01）**：
  - **规范固化**：在 `AGENTS.md` 与 `docs/engineering.md` 正式确立「最小化冗余代码（单一事实来源）」工程不变量。
  - **第 1 批（`PaperReaderKit` 核心层去重）**：`LibraryStore` 统一复用 `SQLitePersistentHandle`；抽取 `KeyedAsyncLock` 替代 `ArxivMetadataRequests`/`ScholarlyIndexes`/`PDFSentenceTranslationStore` 三处复制的取消感知异步互斥锁；抽取 `ModelHTTPPolicy` 统一 `ModelClient`/`AgentClient`/`ChatCompletionStream` 重试与状态码映射（补齐 `AgentClient` 遗漏的 `.notConnectedToInternet`）；`MemorySleepEdition.extractJSONObject` 委托给支持 `<think>` 剥离的 `ModelJSON.extractObject`；抽取 `DerivedJSONProfileStorage` 复用至 `ImplicitFeedbackStore`/`AgentProceduralMemoryStore`；抽取 `SHA256.hex`/`Digest.hexString` 替换全仓 15 处内联十六进制格式化；`SemanticPassageIndex.fused` 统一 2 路与 3 路 RRF；清理 `AgentToolRisk`、`ReaderPreference.hasResearchSignal`、`KnowledgeGraphNode.noteNodeID`、`ObsidianReadingDocument.color` 与 `BibTeXFormatter` 重复年份解析。验证：`swift-format lint --strict` 零警告通过，`PaperReaderKitTests` 全量 **471 项**通过（`5.75 s`）。
  - **第 2 批（`PaperReaderUI` 协调与界面层去重）**：全仓统一通过 `ReaderClipboard.copy` 替换 3 处手写 `NSPasteboard/UIPasteboard`；`copyBibTeX(for:)` 委托给 `copyCitations(for:style:.bibTeX)`；抽取 `DesignSystem/FlowLayout.swift` 合并 `FlowTagLayout` 与 `ShelfRows`；抽取 `BackgroundMaintenanceGate` 复用至 `MemorySleepSession`/`NoteReviewSession`；抽取 `DesignSystem/AssistantSharedViews.swift`（`ModelSetupBanner`/`AssistantSendButton`/`AssistantDisclosureSection`）复用至 `PaperAssistantView`/`LibraryAgentView`；在 `AgentMemoryToolExecutor` 扩展共享的本地记忆快捷指令与三路图谱检索入口；清理 `DeletePaperButton`、`refreshModelCredentialState` 与未使用 `JSONEncoder`。验证：`swift-format lint --strict` 零警告通过，`ShelfRowsTests`/`PaperPreviewTests`/`LibraryAgentTests`/`PaperAssistantPromptTests`/`PaperMemoryTests`/`MemorySleepTests`/`MemorySleepSuccessionTests`/`BibliographyInfrastructureTests`/`AgentTrajectoryEvalTests` 共 **142 项**通过（`5.60 s`）；macOS `xcodebuild` 构建通过（共享组件替换尚未做 Mac 实窗 Computer Use 视觉验收）。
- **书架→书目预览过渡动画对齐与流畅度修复（2026-12-01）**：
  - **消除位置偏差**：移除 `LibraryWorkspaceView` 中 `ShelfPaperPreview` 外层的 `.padding(.leading/.trailing)`，改为将 `leadingInset`/`trailingInset` 传入 `ShelfPaperPreview` 内部定位预览面板，使 `ShelfFlyingCover` 与 `ShelfCoverFlight.coordinateSpace` 坐标系严格重合（修复左侧栏打开时起飞起点右偏整个侧栏宽度的问题）；将 `BookCoverView` 的 `.onGeometryChange` 移至悬停 `.offset(y: -6)` 之后，消除悬停触发时的 6 pt 纵向偏差。
  - **消除过渡卡顿**：移除主线程 60–120 Hz 逐帧触发 SwiftUI 重绘的 `PreviewFade` 自定义 `Animatable` 修饰符，改用原生 GPU 合成 `.opacity` + `.compositingGroup()`；`ShelfPaperPreview` 打开首帧直接读取已预热的 `knowledgeGraphSnapshot` 避免阻塞起飞帧；`ShelfFlyingCover` 限幅 `ImageRenderer` 过采样倍率并保持窗口缩放纹理复用。
  - **验证**：`swift-format lint --strict` 零警告通过；`ShelfCoverCanvasTests`、`ShelfCoverFlightTests`、`ShelfPreviewKeysTests`、`PaperPreviewTests` 共 **11 项**通过（`1.06 s`）；macOS `xcodebuild` 构建通过（动画观感仍需在 Mac 实窗中验证）。
- **上线前全维度大筛查修复与 9 项真实 DeepSeek API 端到端实测（2026-12-01）**：
  - **Agent 全链路与检索图谱加固**：`LibraryAgentSearchIndex.search` 新增 `excludingPaperIDs` 避免论文助读 `search_library` 误删当前论文 FTS 索引，版本竞态改为重试一次而非抛 `CancellationError` 静默吞答，无 E5 时保留 `FTS5 + PPR` 二路融合并透传 `preferredShelfID` 与隐式关系权重；`list_library` 排除 `pendingImportIDs` 防导入中自毁；`LibraryAgent` 对 `shouldStopEarly` 轮次补齐 `assistant` 收尾并落盘；`KnowledgeGraphEngine` 在按语义关系过滤时自动放行 `.mentions` 桥接边；`refreshKnowledgeGraph` 移入后台 `Task.detached` 避免主线程解析 PDF；`AssistantActions.ask` 入口先判取消防连发丢问并补全 `explore_paper_graph` 状态文案；`search_web` 补齐 `maxToolResultBytes` 字节裁剪，`prepare_import` 校验 `shelf_id` 存在性；`effectiveSleepMemory` 版本变更回退原始记忆不抛 `CancellationError`；`ChatCompletionStream` 兼容重复 `tool_call.id` 与省略 `index`，`upsertStreamingThinking` 收到空串清除重复思考气泡。
  - **UI 流畅度与交互合理性修复**：`PDFCanvas` 增加 `Ink/` 目录键集缓存与 `dismantleNSView` 完整清理；助读侧栏拖拽改用局部 `@State` 仅在松手写 `@AppStorage`；双语分栏分隔条松手提交新比例防逐像素重排；移除设置页「完成」按钮 `.defaultAction` 防止研究记忆按 Return 误关设置；`ShelfPaperPreview` 编辑态按 Esc/点遮罩先退出编辑不静默丢稿；多选模式切换书架/筛选同步清理隐藏选中项，并隔离封面的 Return/Space 快捷键；移除劫持系统「粘贴并匹配样式」的隐藏 `⇧⌘V`；设置页打开期间禁用 `⌘O`/`⌘F`；移除 `QuickStartOverlay` 全局 Esc，下载中禁用 `SearchView` Esc 关闭；补齐「重新精读」设置引导守卫并禁用运行中的「新对话」。
  - **验证**：`swift-format lint --strict` 零警告通过；真实 DeepSeek API `LiveHarnessMemorySleepTests` 全部 **9 项**端到端测试（含新增的知识图谱语义抽取+探索、论文助读 3 路并发工具+重启追问）与离线回归共 **88 项**全绿；UI/工作流测试与 macOS `xcodebuild` 构建通过（注：新增 UI 交互与性能改动尚未执行 Mac 实窗 Computer Use 视觉验收）。
- **`PDFDisplayDocument.load` 全异步化（M1 + M2，2026-12-01）**：
  - **M1 后台可取消构建**：将 `PDFDisplayDocument.load(urls:expectedPageCount:)` 升级为 `async throws`，在 `Task.detached(priority: .userInitiated)` 中执行磁盘解析、多文件 `CGContext` 合成与逐字符坐标校验，每页检查 `Task.checkCancellation()` 并通过单向 `LoadedPayload` 移交主线程，避免主线程卡死并消除双入口冗余。
  - **M2 `PDFCoordinator` 异步加载状态机**：引入 `loadTask` 与 `loadGeneration` 代次令牌，切论文或关闭阅读器时自动取消前序解析并清空旧文档；异步返回后校验代次、论文 ID 与页表一致，再统一经 `applyLoadedDocument` / `syncAnnotationsAndNavigation` 挂载滚动监听、批注与页码跳转。
  - **验证**：`swift-format lint --strict` 零警告通过；`PDFDisplayTests`（含取消测试）、`PDFCanvasNavigationTests`、`PDFReadingNoteTests`、`PDFBilingualSessionTests`、`PDFMarginNoteTests`、`PDFStrokeNoteTests`、`WorkspaceWorkflowTests` 共 **48 项**测试全部通过（`3.50 s`）；macOS `xcodebuild` 构建通过（打开大 PDF 时的实窗入场动画流畅度仍待 Mac 实窗验收）。
- **`ReaderModel.state` 阶段 1 · 热点解耦与修订号短路（2026-12-01）**：
  - **翻页热点解耦**：在 `ReaderModel` 新增 `@ObservationIgnored pendingWorkspaceUpdates` 缓冲，连续滚页仅更新缓冲与 `visiblePage`，不再触发整库 `@Observable var state` 广播；状态变更立即发布，普通页位变动统一在 450 ms 防抖保存、离页或 `save()` 事务前经 `flushPendingWorkspaceUpdates()` 一次性合并，不引入额外类型或冗余状态。
  - **定时器短路与 PDF 批注 O(1) 短路**：`endReading()` 在书架静置且无缓冲更新时直接短路；`PDFCoordinator` 复用 `model.stateRevision` 跳过无关 `updateHighlights`/`updateNotes` 重算。
  - **验证**：`swift-format lint --strict` 零警告通过；`WorkspaceWorkflowTests`（含新增 `scrollingIntermediatePagesBuffersWithoutMutatingObservableState`）、`IncrementalPersistenceTests`、`PaperDeletionWorkflowTests`、`PDFCanvasNavigationTests`、`PDFReadingNoteTests` 共 **37 项**测试全部通过（`4.71 s`）；macOS `xcodebuild` 构建通过。
- **真实模型专项抽检与 Harness/并发/权限优化（2026-11-29，DeepSeek 隔离库实测）**：
  - **代码审计与修复**：消除并发只读工具（`research_overview` / `search_library` / `search_reading_notes`）在异步挂起期间直接写 `paperRegistry` / `recalledSources` / `lastResearchBrief` 的状态交错风险，改为通过 `AgentToolOutcome` 返回并在 `executeToolBatch` 按原始调用顺序确定性合并；收紧 `availableToolNames` 与运行时权限门控一致（无活跃记忆时不暴露 `revise_memory`、纯检索对比提问不提前暴露 `propose_research_question`、关闭记忆时运行时统一拦断全部记忆读写工具）；补齐 `search_library` / `research_overview` / 论文助读跨篇检索的隐式 RRF 权重传递；过滤非参数校验类权限拒绝，避免污染程序性自省信号。
  - **真实模型 7 项专项实测全部通过（`LiveHarnessMemorySleepTests`，12.66 s）**：
    1. **Harness 多轮权限与只读并发**：真实模型连续发出并发只读批次 `["search_library", "search_reading_notes"]` 与 `["read_paper", "read_paper"]`，全轮工具成功率 100%（0 失败），多轮 KV Prompt Cache 前缀逐字节稳定断言通过；隐私轮（“不要使用记忆”）完整剥离全部 5 个记忆工具（`11.06 s`）。
    2. **Memory 生命周期与手改保护**：`propose_memory` 写入成功，普通学术讨论“修改消融配置”0 覆写 `userEdited` 记忆，自然纠错成功更新至新研究方向（`12.66 s`）。
    3. **MemorySleep 归纳与零连坐失效**：真实模型合并同义预算记忆为 1 组 `duplicate`，删除同批无关语音记忆后该关联组保持 100% 有效（0% 连坐失效，`0.95 s`）。
    4. **自进化闭环**：L1→L2→L3 程序性经验晋升后经临时 `personalContext` 注入真实模型请求，静态 System Prompt 保持纯净（`2.19 s`）。
    5. **相关论文本地去重 + 对话直驱批量导入**：本地无 `onlineSource` 的拖入 PDF 通过归一化标题与 DOI 去重，推荐结果优先排布未入库论文；对话直接发出批量导入请求后，真实模型单次调用 `prepare_import(candidate_ids:auto_start:true)` 自动串行下载并入库 2 篇新论文（`8.44 s`）。
    6. **多篇对比 → 落成可追溯笔记**：实测揪出并修复 `create_reading_note` 4 KiB 参数上限截断中文对比表（放宽至 16 KiB）及 schema 旧文案问题；调优后真实模型 0 失败执行 `["read_paper", "read_paper"] → create_reading_note`，在主论文保存对比矩阵并自动附加可点击 `pagewise://open?paper=<uuid>&page=<1-based>` 跨论文深链（`7.36 s`）。
    7. **免 Key 学术 Web 扩展（GitHub + OpenReview）按需门控**：常规学术问答下 `search_web` 保持隐藏；询问开源仓库/星标/审稿时自动解锁，精准召回 `Dao-AILab/flash-attention` 并声明非论文原文证据，接口限流时如实说明且不编造数据（`6.05 s`）。
  - **回归验证**：`AcademicWebSearchAndBatchImportTests`、`AgentTests`、`LibraryAgentTests`、`AgentTrajectoryEvalTests`、`PublisherFileImportTests` 共 114 项离线测试全部通过；全仓 `swift-format lint --strict` 零警告通过。
- **v16 书目与标签基础设施**：`LibraryState` 升至 v16，新增跨书架多对多 `paperTags` 与可选 `Paper.bibliographic`；提供 BibTeX / CSL-JSON 导入导出、Zotero / Better BibTeX 互通、APA / IEEE / GB/T 7714 引用格式化与 `tag_papers` Agent 工具。验证：`BibliographyInfrastructureTests`（v15→v16 迁移、标签去重、删除清理、BibTeX/CSL 往返）、`Batch4EnhancementTests` 通过。
- **macOS 界面重构**：统一左右侧栏 `ZStack` 滑入/滑出与单次 inset 重排、原生工具栏左右切换按钮、阅读器与助读侧栏 56 pt 顶栏对齐、书架封面同色阴影底与返回过渡；修复侧栏开合白边与书架列数跳变。验证：`WorkspaceNavigationViewTests`、`ShelfCoverCanvasTests`、`QuickStartNavigationTests`、`ReadingNoteHoverTests`、`PDFMarginNoteTests` 等自动化和 Mac 构建通过；**实窗视觉验收待用户执行**。

### 回归验证
- 2026-11-29 全量 **840 项**测试中 **839 项**通过；`libraryTranscriptLoadsRichAnswerOnlyAsItApproachesTheViewport` 在 no-parallel 下偶发滚动时序失败，单独复跑通过；`swift-format lint --strict` 通过；Mac `xcodebuild` 通过。
- 真实 DeepSeek 隔离库 7 项专项抽检（Harness 多轮权限/只读并发、Memory 生命周期与手改保护、MemorySleep 零连坐、自进化 L1→L2→L3、相关论文去重与对话直驱批量导入、多篇对比落笔记与跨论文深链、免 Key GitHub/OpenReview 按需搜索）全部通过，耗时 12.66 s。

### 未覆盖边界
- 本版本尚未完成用户主导的 Mac 实窗 Computer Use 视觉验收（含结果卡新增的「批量导入」「对比并记笔记」按钮实际渲染检查）；0.6.0 DMG 打包与 Release 发布待视觉验收后进行。
- 未构建或验收 iPadOS（按当前约束暂缓）；真实模型覆盖上述 7 项专项，未做大书库长测，GitHub/OpenReview 免 Key 接口受上游匿名限流影响。

---

## v0.5.0（2026-11-27）Agent 稳定性、阅读交互与检索底座

### 本版本核心验证
- **P1 · Agent 稳定性与阅读交互**：稳定跨轮 KV Cache 前缀与工具轨迹保真、新增只读零增量停滞熔断、修复 4+ 反引号代码块内 `<think>` 误判、放宽非用户编辑记忆的自然修正识别；新增 `fastModel` 双档模型路由与配置后自动续行；优化阅读器顶栏/宽屏页边布局/右侧栏拖拽调宽、笔记来源分层与历史版本一键回滚；为书库搜索、阅读笔记与研究记忆接入本地混合检索。回归验证：`AgentTrajectoryEvalTests`、`ReadingNoteRevisionTests` 共 37 项通过，`swift-format lint --strict` 通过。
- **P2 · 阅读与书库工作流**：新增 HTML 内部引用悬停预览浮窗、书库助理 `@ 论文` 多篇显式点选与论文助读「新对话」/工具调用轨迹展示、`pagewise://open` 双向深链与 Obsidian YAML Frontmatter、封面菜单手动编辑论文标题与来源链接。回归验证：`ObsidianReadingDocumentTests`、`AgentTrajectoryEvalTests`、`NoteWriterTests`（9 项）通过，`swift-format lint --strict` 通过。
- **P3 · 派生向量与离线 OCR**：将 7 个派生语义向量缓存统一收敛至单一 `DerivedIndexes/vectors.sqlite`（WAL 模式 + 命名空间隔离），随后优化为 rowid 行表 + 16 KiB 页 + 大命名空间线性扫描与紧凑连续矩阵 `SemanticVectorMatrix`（`vDSP_mmul` 批量打分，兼容原地迁移旧 `vectors_ns`）；单篇语义索引上限由 `400` 提至 `2,000` 区块，并新增基于 Apple `Vision` 的设备端离线 OCR 引擎 `PDFScannedPageOCR`（`allowOCR` 按需开启，保留无文字层扫描页默认原排回退不变量）。在 Apple M2 / 8 GiB Release 实测（384 维合成单位向量）：对比优化前，20 万条 SQLite 文件体积缩小 64%（`894 → 323 MiB`），冷启动+首查提速 19.3×（`22.8 s → 1.18 s`），端到端 `SemanticPassageIndex.matches` 热查询 p50 提速 55×（`755 → 13.7 ms`）；同机对比静态编译的 `sqlite-vec v0.1.9`（ARM NEON），热查询比 `float32` 快 16–37×、比 `int8` 快 5× 且保持 100% 精确召回，因此不引入第三方 C 扩展。回归验证：`SemanticVectorMatrixTests`、`SemanticPassageIndexTests`、`RetrieverTests` 共 16 项通过，`swift-format lint --strict` 通过。
- **0.5.0 打包与分发校验**：`bash scripts/package-mac.sh` 生成 `Artifacts/PageWise-0.5.0-macOS.dmg`（78 MB，Build 6，SHA-256 `22c9fc379000c74d78e4a5957133c2c2834ffa87b6b6662da094f3ddfd78665c`），通过 `arm64 + x86_64` 双架构校验、严格代码签名校验、零本机路径泄漏检查、内置资源逐文件比对与 `hdiutil verify`。
- **回归验证**：2026-11-27 全量 817 项测试中 813 项直接通过；4 项 macOS UI 时序用例在并行下偶发失败，串行复跑全部通过（`selectingAnOriginalPDFQuoteOpensTheFloatingNoteActionAtItsExactRange`、`iconButtonActivatesOnceAndItsInkReturnsToRest`、`wrappedNoteHoverCanCrossToFloatingPreviewWithoutMovingIt`、`marginNoteHoverTracksWrappedTextAndCardWithoutMeasuringOtherPages`）；`swift-format lint --strict` 通过。

### 未覆盖边界
- 0.5.0 发布前未执行 iPad 模拟器/真机构建与自动化 Computer Use Mac 窗口视觉验收；Mac Release DMG 已构建并通过签名、架构、资源与校验和检查。
- 真实模型结果受服务商版本与网络波动影响，静默笔记整理链路已跑通但复杂改写质量与大书库长测仍待后续评估。

---

## v0.4.0（2026-11-27）设备端语义记忆、Agent 编排与界面性能

### 本版本核心验证
- **4-bit 内置语义检索与 FTS5 混合底座**：
  - 将 4-bit 量化 `multilingual-e5-small` Core ML 模型（约 61 MB，权重 SHA-256 `8a00cee4...`）随包内置，阈值统一为 `minScore = 0.15`，配合渐进式冷启动与覆盖度门控、SQLite `FTS5` BM25 论文检索落地。
  - 在 Apple M2 / 8 GiB 上对照实测：12 条未调参独立科研集 Top-1 `11/12`、Top-5 `12/12`（MRR@5 `0.944`）；100 条 Tatoeba 中查英 Top-1 `90/100`、Top-5 `95/100`（较 FP16 仅差 1 条，P95 从 182.7 ms 降至 69.7 ms）；100 条笔记首查词项返回约 `64 ms`，后台预热完成后热查询约 `20–33.5 ms`、峰值 RSS 约 `175 MiB`。
- **Agent 编排、记忆安全与离线评测**：
  - 统一 `AgentLoopRunner` / `AgentContextCompactor`，覆盖循环检测、同轮只读工具并发、Prompt Cache 稳定前缀、实时 `<think>` / `reasoning_content` 思考流、双时态记忆（`validFrom`/`invalidAt`/`supersededBy`）、显著性衰减、`expected_revision` 乐观并发校验、书架作用域隔离与 `NoteReview` 静默分页修订。
  - 新增脱敏 HTTP Cassette 离线轨迹评测框架（`AgentTrajectoryEvalTests`）；2026-11-26 全量串行回归通过 **738 项**自动化测试与严格 `swift-format` 检查。
  - 真实 DeepSeek（`deepseek-flash`）在隔离复制书库上复测通过：`propose_memory` → `revise_memory` → `forget_memory` 全链路（5.7 s）、自然工具选择与本地遗忘快路径（5.0 s）、只读并发检索零命中区分（3.2 s）、`read_paper` 跨页定位引用（6.7 s）、中英文及临时偏好覆盖（6.1 s）、静默笔记整理（0.8 s）与空闲记忆合并（1.4 s）。
- **快速上手引导与侧边栏/书架动画性能**：
  - 引导从 11 步精简为 6 步，新增「如何记录笔记」流程示意与可交互「笔记悬停状态展示」预览，并改为先预加载内置示例再切步。
  - 修复 macOS 左右侧栏开合期间书架逐帧重排与“先变大后变小”问题，书封改用标准版面 GPU 缩放与 `shadowPath`，缓存 `ReaderTheme.editorial` 字体，WebKit 窗口缩放防抖 48 ms。
  - 回归验证：`QuickStartNavigationTests`、`WorkspaceNavigationViewTests`、`ShelfCoverCanvasTests`、`ReadingNoteCardTests`、`ReadingNoteHoverTests`、`PDFMarginNoteTests` 共 21 项通过；`swift-format lint --strict` 通过。
- **0.4.0 打包与分发校验**：
  - `bash scripts/package-mac.sh` 生成 `Artifacts/PageWise-0.4.0-macOS.dmg`（77 MB，SHA-256 `fb4819d54eb7ca9ea8747ea6519d9c8c9c35839a49c261d19b393065e541c2c6`），通过 `arm64 + x86_64` 双架构校验、严格代码签名校验、零本机路径泄漏检查、内置资源逐文件比对与 `hdiutil verify`。

### 未覆盖边界
- 2026-11-27 界面性能优化与引导改版后，按用户要求交由用户直接体验验收，未执行自动化 Computer Use 视觉回归，也未完成全量 `scripts/check.sh` 与 iPad 模拟器/真机验收。
- 真实模型结果受服务商版本与网络波动影响，静默笔记整理链路已跑通但复杂改写质量与大书库长测仍待后续评估。

---

## v0.3.0（2026-11-25）科研助理、AI 精读与增量索引

- **全量回归与真模型验证**：全仓 **645–715 项**自动化测试通过；真实 DeepSeek 在隔离库中验证提议/回顾/删除研究问题闭环，以及 26 页公开论文 [SR-OPSD](https://arxiv.org/abs/2608.09745v2) 重新精读（保存 38 条页边批注、8 节文末笔记、31 处文末依据，离线复核 244 个片段全部可重新定位）。
- **增量事件与热保存性能**：在 48 篇、3,840 个区块的合成隔离库中，24 次工作区/译文保存与分钟计时检查耗时约 `0.11–0.126 s`，不生成事件也不触发简报重建；Apple M2 Debug 样本中 320 段连续核验 12 处引文从 `2.412 s` 降至 `0.025 s`，连续追加 16 份阅读快照从 `0.088 s` 降至 `0.036 s`。
- **增量事件与静默修订回归**：覆盖事件去重、事务回滚、租约互斥与续租、分批发布、派生表删除重建、冲突笔记小幅修订与含糊遗忘回退模型路径。

---

## 历史专题验证归档（2026-11-16 ~ 2026-11-24）

### 2026-11-24 · 多来源论文检索
- 原生 Mac 窗口验证 arXiv / Crossref 检索、开放 PDF 下载、出版页后备入口与单源超时提示；通过 Crossref DOI 从 ACL Anthology 实际下载导入 16 页 BERT 正式版与 18 页 EMNLP 论文，Semantic Scholar 返回 3 张相关推荐卡；DBLP 路径由离线样例覆盖。
- 严格格式检查、451 项自动化测试与离线 TeX 冒烟通过；iPad 验证范围为模拟器构建。

### 2026-11-23 · 英文断词、首页署名与参考文献
- 在 33 篇 PDF / 196 页固定样本上对照基线：图片化原排片段由 `1,500` 处降至 `803` 处，可选非表格文字由 `435,143` 增至 `517,375` 字符，31/33 篇首页提供结构化署名；参考文献支持编号制、作者年份制与同页附录恢复翻译；标准 TeX 署名与引用由设备端静态解析。
- `bash scripts/check.sh` 通过 300 项自动化测试、离线 TeX 冒烟及 Mac/iPad 模拟器构建。

### 2026-11-22 · 本地 PDF 段落重排、连续阅读与可选表格
- 完成本地 PDF 逐句提取、当前页优先的后台全文翻译队列、跨页连续阅读（窗口化前后页加载与回收）及原页图表/规则表格提取。
- 在 33 篇 / 196 页离线样本对照中，随正文直显图表从 `115` 处增至 `144` 处（96 表、48 图），可逐格复制表格从 `13` 张增至 `19` 张；多篇真实论文在 Mac 隔离窗口中核对中英文双向定位、暂停续译、表格一键复制与图表就地放大，导入副本 SHA-256 与源文件一致。
- 各里程碑均通过 `bash scripts/check.sh`（测试数由 234 增至 283 项），iPad 真机手势与 Pencil 交互待真机验收。

### 2026-11-16 · 线上源码重排路线收敛
- 收敛在线论文路线为静态 TeX / 同版本 HTML 重排（原始 PDF 与历史批注保持读取兼容），快照升级至 v9。
- 通过 222 项自动化测试、离线 TeX 冒烟、Mac/iPad 模拟器构建及 Mac 实际窗口排版检查（公式、SVG、表格与原版 PDF 导入）。
