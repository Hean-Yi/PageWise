# PageWise 验证记录

本文按版本倒序记录实际执行过的自动化测试、真机/真模型抽检与构建校验结果，并明确标注未覆盖边界。

---

## 本地开发版验收

- **原文查找与版本导入**。macOS 隔离构建经 Computer Use 实窗复测。未重排的两页示例中，`Abstract` 命中第一页，`system` 命中两页，`denominator` 命中第二页。点击结果与实际页码一致。全库检索的两条原文均排在无关笔记之前，摘要显示命中词，回车定位第二页。检索中文笔记可回到第一页编辑原笔记。未验证纯扫描件的全文查找。

- **同名版本**。列表和封面菜单均能打开文件选择器。取消后普通导入仍拦截同名冲突并提示版本入口。使用只改作者元数据的同名示例副本，专用入口创建并关联「版本 2」，重复导入不新增记录。新版本无原件笔记，原件的笔记、收藏和第二页书签均保留。

- **回归范围**。严格格式、ReaderSmoke、macOS 构建及签名校验通过。首次全量运行中助理长对话滚动断言失败一次，单独复测和串行全量复跑通过。复跑发现 933 项，43 项按条件跳过，执行项零失败。另行启用真实模型的混合检索用例，论文检索、笔记检索与结果卡均成功，抽检 128K 上下文与节省 75% 显存的结论和页码与合成材料一致。真实模型通过测试进程调用，实窗未配置模型。此前跨论文对比笔记实测单次写入成功、含跨文链接。

- 文献版本与真实语料定向测试均通过，共 54 项。来源为 ACL Anthology 2023–2025 年公开 XML 的标题与摘要，按标题去重后固定抽样，未使用向量模型。1,000 / 5,000 / 10,000 条的首次索引约 0.216 / 1.112 / 2.194 秒，复用磁盘索引约 69 / 349 / 677 毫秒。30 次热查询 P95 约 2.86 / 14.59 / 29.58 毫秒。另在本机隔离副本上索引 27 份 PDF、680 页，首次提取和索引约 5.02 秒，重开 6.3 毫秒，10 次热查询中位数约 1.20 毫秒。没有进行一万份全文或完整 E5 编码的压测。

- 融合改动后再次运行三项真实测试均通过。抽检 Quartz 合成论文，两组都回答 31.47%，给出第 1 页及准确原句；未启用提示的一组还报告使用了材料未提及的 GPU 调度检索词，应关注扩展检索的偏移。

- E5 增补召回与融合权重的 10 项定向测试通过。开发集纯语义 Top-5 从 10/12 变为 11/12，混合 Top-1、Top-5 维持 5/12 和 11/12，无关命中均为 0/8。独立探针中混合的对立表述首位命中从 2/3 提至 3/3，跨语言 Top-5 保持 16/16，但 MRR@5 从 0.891 降至 0.877。仅表明小样本权衡，不能外推为全面改善。

- 真实模型盲评以 100 个唯一合成任务比较默认提示与 read_paper 登记 ID 反思规则，每组各调用一次，固定解析器不接收组别。默认组 95 个正确、3 个不符合约束的拟调用、78,640 token；候选组 94 个正确、4 个不符合约束的拟调用、82,995 token。候选新增 4 个正确、丢失 5 个正确，未通过晋升。没有执行工具或变更生产策略。

- 模型凭证切换后 13 项定向测试通过。通过本机钥匙串配置的 DeepSeek Flash 使用合成书库重跑六条在线用例，全部通过。包含多轮只读工具、记忆修改保护、对比笔记跨文链接、错误经验退役、静态前缀与召回以及三对数值证据任务。对比笔记首次引文格式被拒绝，模型随后修正并保存。

- 上一轮 macOS 自动化验收连续三轮各发现 921 项，实际执行通过 882 项，按条件跳过 39 项。覆盖旧 JSON 仅迁移展示字段、论文变更使历史失效、无效 PDF 清理、追问延迟布局定位。严格格式检查、ReaderSmoke、隔离标识的 macOS 构建及本地签名校验通过。

- 随包 E5 额外测试共 6 项通过。冻结开发集上，中心化阈值由 0.05 调至 0.08，纯语义 Top-5 从 12/12 降至 10/12，混合检索由 12/12 降至 11/12，两者无关命中均从 2/8 降为 0/8。另一组 12 条跨语言样本 E5 Top-1 为 11/12，Top-5 为 12/12。16 条跨语言质量探针中混合检索 Top-1 为 13/16、Top-5 为 16/16，纯词项为 14/16 和 16/16。尚不能断言整体排序优于纯词项。

- 阅读与导航定向回归通过 240 项，4 项在线用例跳过。覆盖引导、标题与证据键盘选择、笔记、高亮、书签、跳转、引用、预览和 Obsidian；自动化结果不代表实窗验收。

- 书库定向测试实际通过 50 项，跳过 2 项。Debug 单段合成数据 1,000 / 5,000 / 10,000 篇首次索引刷新约 73 / 367 / 750 ms，修改单篇后约 6 / 32 / 65 ms。未计 PDF 解码、完整语义编码和窗口绘制。快照恢复覆盖 SQLite、笔记、墨迹、损坏文件与符号链接。

- 经验评测、助理与笔记定向回归执行 119 项通过，13 项按条件跳过。

- 可靠性回归修复后，macOS 串行 Swift Testing 全量 913 项中 875 项执行通过、38 项按条件跳过。

## v0.7.0（2026-12-15，Build 8）跨论文检索、阅读与版本管理

- **Mac 分发**。通用安装包 `PageWise-0.7.0-macOS.dmg` 支持 macOS 15 及以上，包含 Apple 芯片与 Intel 两种架构。只读挂载检查通过，确认版本号、构建号、应用签名、内置示例和本地语义模型。采用本地签名，未经过 Apple 公证。
- **检索兼容性**。修正 Intel 目标的半精度类型编译问题后，10 项检索与定位测试通过。真实模型用例成功调用书库检索、笔记检索和结果展示，主要结论与第二页数据吻合。背景论文的总页数出现一次异常格式，仍应以原件为准。

### 核心主题验收

- **跨论文知识网络与三路统一检索**
  - 新增本地可重建双层知识图谱（`DerivedIndexes/knowledge_graph.sqlite`，后台 `Task.detached` 增量构建、SQLite 损坏自动重建）：零 Token 提取参考文献与原版 PDF 尾页 `cites`/`bib_coupled`、笔记深链 `note_links`/`compared_with` 与 `shared_author`，以及由用户显式触发、经 `fastModel` 抽取并做原文落地校验的双时态语义论断层（复用内置 4-bit E5 在同书架同类型内合并实体别名并经 `replaceSemanticLayer` 原子替换防重复边，支持驳回墓碑与反馈回流）。
  - `LibraryFTSIndex` 持久化至 `DerivedIndexes/search.sqlite`（指纹去重、rowid $O(1)$ 删除与冷启动孤儿清理）；`LibraryAgentSearchIndex` 以单一多路 RRF 管线深度融合 FTS5 BM25、4-bit E5 向量与知识图谱 PPR（无 E5 时保留 FTS5 + PPR 二路融合，透传书架偏置与隐式关系权重）；书库助理与论文助读双入口开放 `explore_paper_graph`（语义过滤自动放行 `.mentions` 桥接边），并在书目预览与书架顶栏提供按年份分层的「脉络」视图。
  - 验证：`KnowledgeGraphTests` 全部 11 项通过（含 200 篇/1,000 边大书库 PPR 基准 56 ms 与连续索引数组逐位确定性、跨书架隔离、语义层替换、FTS5 冷启动清理、SQLite 损坏自愈重建）。

- **Agent Harness、自进化闭环与真实 API 端到端实测**
  - 统一强类型工具校验错误 `ReaderError.toolValidation`（删除冗余 `AgentToolValidationError`），`AgentClient.Tool.make` 强绑定 `AgentToolName` 枚举并统一 `search_web.limit`（`1...10`）；`AgentLoopRunner` 在 `answerOnly` 转换采用合法 `[assistant, user]` 双消息尾缀兼顾 100% KV Prefix Cache 与零 `[tool, user]` 协议违规，扩展 `extractResultIDs` 覆盖 `url`/`doi`/`arxiv_id` 消除 `search_web` 停滞误熔断，入口差量剥离已退役/变更的隐式经验防跨轮泄露；`AgentContextCompactor` 禁止截断带 `reasoningSignature` 的推理链，`ModelCapabilities` 对未知 `.other` 兼容网关保守关闭 `replaysReasoningInToolTurns`；`LibraryAgent` 将动态任务指令后置至用户消息保证跨轮 `system` 前缀 100% 静态稳定。
  - 重构自进化闭环：通过因果分区（未调用工具零连坐）+ 延迟归因（对话级 Lesson 在下一轮用户重试/不满或正常推进时结算）根治有害规则无法退役的计数死锁；接入确定性工具反思器（`reflectToolValidationRule`）、NFKC+零宽剥离安全过滤（不误杀学术词）、`0.78` 平滑衰减与 `global`+书架双衰减；`NoteReviewCursor` 持久化 `confirmedAIRevisionIDs` 保证跨重启幂等并支持多书架联合 `noteReviewHint(shelfIDs:)`；`AssistantActions.startAsking` 消除双击竞态。
  - 修复论文助读 `search_library` 误删当前论文 FTS 索引及并发 `CancellationError` 静默吞答、`list_library` 未排除 `pendingImportIDs`、`shouldStopEarly` 早停轮次补齐 `assistant` 收尾并落盘、`prepare_import` 书架校验与 `search_web` 字节上限。
  - **相关检索、全文核对与多篇对比笔记链路升级**：`ArxivDOISearch`（DataCite）与 `ArxivClient`（arXiv Atom）均由纯标题严格与查询升级为「标题 + 摘要」相关性检索（`sortBy=relevance`）；`recommend_related` 补齐本地论文 `DOI / arXiv ID` 种子；`candidateCard` 向模型透传在线候选完整摘要（最多 1,200 字）；确立不设页数硬上限的「按目标章节路由」协议——找相关论文时参考本地种子论文摘要、Related Work 与文末 References 溯源前置经典并向外扩展近期成果（其余本地相关论文粗读第 1 页，在线候选读完摘要剔除噪声并提醒下载到本地后可全篇深读）；多篇对比/写笔记时跳过 Related Work，细读正文全篇主要章节（问题定义、核心方法、实验与结果、结论与局限，必要时再读附录）；`create_reading_note` 支持最多 12 处跨论文原文摘录、`AgentClient` 自动提升其 `maxOutputTokens` 至 8,192 防截断，并在保存后直接于对话区呈现完整对比笔记与回跳卡片。
  - 验证：
    - **真实 DeepSeek API（`deepseek-flash`）特化验收 3/3 全部通过（0 失误）**：`liveHarnessMultiRoundPermissionsAndConcurrentReadOnly`（15.7 s，6 轮并发只读与私密权限隔离 0 错）、`liveHarnessStaticSystemPrefixAndRecallZeroMistake`（29.5 s，8 轮请求 `systemIdentical=true`、`protocolViolation=false`、论文原页/笔记/书架隔离记忆 100% 精准召回且 0 幻觉引用）、`liveSelfImprovementDeferredRetirementAndZeroLeakage`（42.4 s，4 轮闭环验证延迟归因、2 轮重试自动退役、`leakedRetiredHint=false`、未调用对照工具 `uninvokedSuccess=0 / uninvokedFail=0`、`protocolViolation=false` 与零幻觉召回）。
    - **定向自动化套件全绿**：`AgentHarnessTests`、`AgentContextCompactorTests`、`AgentTests`、`AgentTrajectoryEvalTests`、`SelfImprovementTests`、`LibraryAgentTests`、`NoteReview`、`MemorySleep` 全部通过（0 失败），`xcrun swift-format lint --strict` 零警告通过。

- **阅读性能、交互流畅度与安全边界加固**
  - `PDFDisplayDocument.load` 全异步化（后台可取消构建 + `PDFCoordinator` 代次令牌与 80 ms 延迟加载态占位）；`ReaderModel.state` 阶段 1 热点解耦（纯翻页走 `@ObservationIgnored pendingWorkspaceUpdates` 缓冲、书架静置 60s 定时器短路、`PDFCoordinator` 按 `stateRevision` 做 $O(1)$ 批注短路）；`PDFCanvas` 增加 `Ink/` 键集缓存与 `dismantleNSView` 清理；修复书架封面→预览飞行坐标系偏移与 `PreviewFade` 主线程逐帧重绘卡顿；优化侧栏/双语分栏拖拽防重排。
  - 修复设置页「完成」按钮误拦截 Return、书目预览编辑态 Esc 静默丢稿、多选模式跨书架残留隐藏选中项、隐藏 `⇧⌘V` 劫持系统粘贴、设置页打开时 `⌘O`/`⌘F` 冲突、引导/下载中 Esc 误取消；收紧 `importedPaperID` 标题去重（复用 `LibraryQuery.titleKey` 保留 `C++` 等符号、要求长度 ≥ 16 且无冲突 DOI）。

- **检索、知识图谱、存储与 PDF 管线极致性能优化 + 无损去冗余（阶段 1–3）**
  - **全库混合检索与 FTS5**：`LibraryAgentSearchIndex` 改用 $O(1)$ 轻量内容指纹与按论文增量语料缓存，彻底消除每次检索全库重算签名与 N+1 查 SQLite；`LibraryFTSIndex` 升级派生索引 v2 并内置 CJK 2-gram 列，2 字中文查询直达 FTS5 BM25（`fallbacks = 0`）；`SemanticPassageIndex` 支持 `corpusRevision` $O(1)$ 短路；`PaperSearchWarmup` 改用单事务 `replaceBatch` 批量预热。实测（2,000 段落磁盘索引，Debug）：批量建库 **48.33 ms / 1 事务**，Latin 热检索 **3.58 ms**，2 字中文热检索 **3.59 ms**。
  - **知识图谱**：文献耦合由 $O(N^2 R)$ 升级为倒排索引 $O(\sum d^2)$；实体消歧接入 `Accelerate` `vDSP_dotpr`；PPR 采用双缓冲零分配 + 可复用 CSR 紧凑索引并全量移出 `@MainActor`；`KnowledgeGraphStore` 复用 11 条预编译 `sqlite3_stmt`、消除热路径 3 次全表扫描、实现增量 SQL 写入并持久化 `kg_pdf_refs` 参考文献缓存。实测（200 篇 / 1,000 边，Debug）：CSR 复用 PPR **8.06 ms**（逐位确定性一致），两次增量写 **3.17 ms**。
  - **持久化与保存热路径**：`LibraryRecords` 与 `LibraryStore.appendResearchEvents` 复用预编译 `sqlite3_stmt` 并对未变集合与单条追加走快速路径；`ReaderModel.save()` 合并目录字段与提交变更为最多 1 次 `state` 赋值（纯 `save()` 0 次多余刷新）。实测（Debug）：连续 50 次 `workspace` 保存 **15.87 ms（0.32 ms/次）**，连续 50 次 `bookmark` 保存 **19.16 ms（0.38 ms/次）**。
  - **PDF 解析、OCR 缓存、并发翻译与无损去冗余**：`PDFSentenceExtractor` 与 `PDFCaptionRegionDetector` 共享单次 `selectionsByLine()` 行几何；`PDFScannedPageOCR` 增加 128 页有界内存 LRU 与可选磁盘缓存；`PDFDocumentTranslationQueue` 在当前页独占优先后对后台页启用 3 路有界并发；合并 `LibraryAgentTools`/`AgentSharedTools`/`ReadingNoteMemoryIndex`/`Retriever`/`CloseReading*`/`AIReflow*`/PDF Navigation 中的重复样板并清理死代码。
  - **验证**：`PDFDocumentTranslationQueue|PDFSentenceExtractor` **37/37**（1.73 s）与阶段 1–3 全模块综合回归套件 **181/181**（1.70 s）合计 **218/218 全绿通过**；`xcrun swift-format lint --strict` 零警告；真实 `deepseek-flash` API 复跑 `liveHarnessStaticSystemPrefixAndRecallZeroMistake`（13.0 s，`systemIdentical=true`，`protocolViolation=false`）与 `liveSelfImprovementDeferredRetirementAndZeroLeakage`（52.2 s，`leakedRetiredHint=false`，`uninvokedSuccess=0 / uninvokedFail=0`）**2/2 全部 0 失误通过**。

- **波次 1 无损架构收敛与代码瘦身（零功能/UI 变更）**
  - **WebKit 画布与脚本桥接（`Platform/HTML/`）**：20 文件收敛为 14 文件（净减 6 文件、**-878 LOC / -20.2%**），新增 `WebCanvasSupport` 统一 5 处 `WKWebView` 配置、消息注册/注销、导航拦截与 HTML 文档壳，合并 `PDFSentenceScripts`、`HTMLNotesScript` 与 `HTMLNoteStyle` 重复模板（12 段内嵌 JS 经 JavaScriptCore 语法校验全过）；WebKit 专项回归 **11/11 通过**（1.08 s）。
  - **双 Agent 编排底座收敛**：将 `LibraryAgent` 与 `AssistantActions` 重复的 `AgentLoopRunner` 回调装配、流式节流、有效记忆召回与记忆/笔记校验下沉至 `ReaderAgentBase.runAgentLoop` / `recallEffectiveMemory`，6 文件净削减 **-434 LOC**。
  - **DesignSystem / Discovery / 文件型持久化去冗余**：`DesignSystem/` 26 文件按主题合并为 7 文件（净减 19 文件、-223 LOC）；`Discovery/` 抽出共享 `BoundedTTLCache` 与 `DiscoveryHTTP`（12→9 文件、-99 LOC）；文件型持久化统一复用 `JSONCoding.writeAtomic` / `readIfPresent`（-42 LOC）。
  - **波次 1 汇总**：`Sources/` 由 63,039 LOC 降至 **61,363 LOC**（精确净削减 **-1,676 LOC**、净减 **28 个碎片文件**）；`xcrun swift-format lint --strict` 零警告；Discovery / Agent / Memory / Persistence 回归 **221/221 通过**（2.55 s）+ WebKit 回归 **11/11 通过**（1.08 s）。

- **全仓最小化冗余代码治理**
  - **全仓最小化冗余代码治理与双入口 Harness 整合**：将「最小化冗余代码（单一事实来源）」正式写入 `AGENTS.md` 与 `docs/engineering.md`；统一 `SQLitePersistentHandle`、`KeyedAsyncLock`、`ModelHTTPPolicy`、`DerivedJSONProfileStorage`、`SHA256.hex`、`ReaderClipboard`、`FlowLayout`、`BackgroundMaintenanceGate`、`BibTeXActions.citationMenuItems`、`buildGraphExplorationPayload`、`AssistantSharedViews`、`AgentToolCall.deduplicateIDs` 与 `encodeBoundedToolJSON`；引入 `AgentToolName` 收口全部 27 个工具元数据与中文展示名，并抽象公共基类 `ReaderAgentBase` 将 `LibraryAgent` 与 `PaperAssistantAgent` 整合为两个专职子类，同步清理全仓零调用死代码。

### 回归验证与未覆盖边界
- **自动化验证**：`xcrun swift-format lint --strict` 零警告通过；全量 `swift build --build-tests` 零警告通过；核心 Agent / 自进化 / Harness / MemorySleep / 知识图谱 / 存储备份 / 书目 / 双助理工作流套件 **217/217 项全部通过**（含新增的反思规则安全过滤与效用自淘汰、只读工具缓存与 `StreamUsage` 透传、`LibraryStore` 迁移前热备、`LibraryFTSIndex` 损坏自动重建、`KnowledgeGraphStore` 差量写与 TEXT 列校验、`BibTeX` `@string` 宏与变音符测试）；`ReaderSmoke` 离线端到端冒烟通过。
- **验收边界**。Computer Use 在 Apple 芯片 Mac 的隔离构建中验证了文内查找、书库搜索和版本导入。未在 Intel 真机运行，也未在全新 Mac 上验证首次安装。iPadOS 与 iCloud 同步继续暂缓。

---

## v0.6.0（2026-11-29）Agent Harness、书目基础设施与 macOS 界面重构

### 本版本核心验证
- **自我改进、Agent Harness 与存储基建**：打通 `ImplicitFeedbackEngine`（30 天衰减 + 书架隔离）与 `AgentProceduralMemory` L1→L2→L3 闭环；落地 `AgentBatchDispatcher`、`AgentContextCompactor`（$O(N)$ 增量字节估算）、`LibraryStore` WAL 长连接与 `PDFImporter` 流式 SHA-256。
- **v16 书目基础设施与隐式工作流**：`LibraryState` 升至 v16，新增跨架标签 `paperTags` 与 `Paper.bibliographic`，支持 BibTeX / CSL-JSON / Zotero 互通与 APA / IEEE / GB/T 7714 引用格式化；新增 AI 精读隐式体裁路由与扫描页设备端 Vision OCR。
- **macOS 界面重构**：统一左右侧栏 `ZStack` 滑入/滑出与单次 inset 重排、原生工具栏左右切换、阅读器与助读侧栏 56 pt 顶栏对齐。
- **回归验证**：全量 840 项测试中 839 项直接通过（1 项滚动时序用例单独复跑通过）；真实 DeepSeek 7 项专项抽检通过（12.66 s）；`swift-format lint --strict` 与 Mac `xcodebuild` 通过。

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
