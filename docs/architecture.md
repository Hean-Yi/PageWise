# 工程结构与模块归属

本项目围绕 `PaperReaderKit`、`PaperReaderUI` 与 `ReaderSmoke` 三个 Swift Package 产品按职责分层组织目录；仅 Swift Package target 是编译边界，避免在当前阶段过度拆包引入装配成本。

---

## 1. 目录导航与职责边界

```text
App/                         # 应用入口、Info.plist、签名与权限配置
Sources/
├── CSQLite/                 # SQLite C 模块桥接
├── PaperReaderKit/          # 跨平台核心库（无 SwiftUI / AppKit / UIKit 依赖）
│   ├── Domain/              # 领域模型与纯业务规则（Library / Papers / Reading / Assistant / Settings / Common）
│   ├── Application/         # 用例计算、检索、Agent 循环与上下文压缩
│   ├── Infrastructure/      # PDF / TeX / HTML / SQLite / 模型协议 / 在线检索 / Obsidian 适配
│   └── Samples/             # 应用内原创教学 PDF 入口
├── PaperReaderUI/           # 跨平台界面与协调层
│   ├── Application/         # ReaderModel 共享状态与用例协调扩展
│   ├── Features/            # 按功能聚合的页面与控制器（Library / Reader / Agent / Discovery / Calendar / Memory / Settings）
│   ├── Platform/            # macOS / iPadOS / PDFKit / WebKit 原生桥接与拖放
│   └── DesignSystem/        # 主题、字体缓存、动效、图标与共享控件材质
└── ReaderSmoke/             # 独立离线端到端冒烟入口
Tests/
├── PaperReaderKitTests/     # 核心领域与适配器单元测试
└── PaperReaderWorkflowTests/# 跨模块工作流、WebKit/PDFKit 界面回归与 Cassette 轨迹评测
scripts/                     # 启动、检查、打包与笔记编辑器构建脚本
docs/                        # 7 份规范长期文档
```

### 依赖方向
```text
App ──▶ PaperReaderUI ──▶ PaperReaderKit ──▶ CSQLite

Features ──▶ Application (ReaderModel) ──▶ Domain + Infrastructure
Platform ──▶ shared feature state + Domain
DesignSystem ──▶ SwiftUI
```

### 新文件放置原则
1. 先按职责判断属于**领域规则、外部适配、应用协调、功能页面还是平台桥接**，再选择目录。
2. 一文件一主题；小型私有子视图可留在对应页面文件中，跨业务类型拆开存放。
3. **禁止**向 `PaperReaderKit/` 或 `PaperReaderUI/` 根目录堆放 Swift 文件，**禁止**新增通用 `Models.swift`、`Utils.swift` 或无边界 `Services/` 目录。
4. 平台专有控件放 `Platform/macOS` 或 `Platform/iPadOS`（iPadOS 当前暂缓）；跨端 PDF 画布放 `Platform/PDF`；WebKit 阅读与笔记桥接放 `Platform/HTML`。
5. 仅在单一功能内使用的组件留在对应 `Features/` 子目录，确认多处复用再提升至 `DesignSystem/`。
6. 公共假服务与测试替身放在对应测试 target 的 `Support/`，跨功能测试放 `Integration/`。

---

## 2. 核心子系统与文件映射

书库会话使用主库独立检查点 `library_conversation_v1`。首次加载从旧 `DerivedIndexes/agent_sessions.json` 迁入，提交成功后清理旧文件。笔记 `revisionAuthor` 和论文 `blockRevision` 为可选字段，旧数据分别按来源归属与完整正文指纹兼容。程序性经验以 ReaderModel 产生的同一快照串行落盘，避免重复构造不同标识的经验。

### 持久化与快照迁移（SQLite）
`LibraryStore` 采用 SQLite 记录表事务存储（论文、笔记、标注、对话、记忆、阅读事件、书签与每篇工作区独立表保存），在 actor 内复用持久长连接（`WAL`、`busy_timeout=5000`、`temp_store=MEMORY`、`synchronous=NORMAL`）并配合代次校验防止多实例陈旧覆盖。`PDFImporter` 采用 256 KiB 分块流式 SHA-256 与 APFS 零拷贝写入。`ReaderModel` 维护串行保存队列及基于 `stateRevision` 的 `papersByID` $O(1)$ 缓存索引，按最新内存状态增量编码变更。

| 快照版本 | 显式迁移内容 |
| --- | --- |
| **v2** | 事务内将早期整库 JSON 转为独立记录表 |
| **v9** | 清除未完成 TeX/HTML 任务的旧窗口计划，保留已完成来源、已发布内容与用户记录 |
| **v10** | 按精读报告 ID 将旧全文总结迁至文末总结位置，保留 Markdown 与引用 |
| **v12** | 将试用暂存论文并回活动集合，永久删除走窗口确认并清理私有文件 |
| **v13** | 为单次划线产生的多片段记录统一操作 ID，支持原页与重排句坐标核验 |
| **v14** | 保留完整笔记原文、创建时间、引用锚点与研究记忆增量表兼容 |
| **v15** | 为新归属的偏好记忆增加作用域元数据，保留既有证据归属与 tombstones |
| **v16** | 新增跨书架多对多标签 `paperTags` 与可选结构化书目元数据 `Paper.bibliographic`，不改动书架隔离、已发布页码或既有批注 |

> 新增持久化字段时，必须明确归属并编写旧库升级迁移测试，禁止以删库作为升级方案。

### 阅读生成、双语重排与平台渲染

| 路径（`UI/` 指 `PaperReaderUI`，其余在 `PaperReaderKit`） | 职责 |
| --- | --- |
| `Infrastructure/PDF/Import/PDFImporter` | 原始 PDF 校验、哈希计算与副本保存 |
| `Infrastructure/PDF/{Display,Navigation}` | 原版展示、目录、逐句提取、图表定位、规则表格提取、英文断词/署名/书目识别 |
| `Infrastructure/Models/PDFSentenceTranslator` & `Infrastructure/Persistence/PDFSentenceTranslationStore` | 本地 PDF 逐句翻译校验与独立按页原子缓存 |
| `Application/Reading/PDFDocumentTranslationQueue` & `UI/Application/Reading/PDFDocumentTranslationController` | 当前页优先的后台全文翻译队列与生命周期管理 |
| `Infrastructure/Discovery/{FederatedPaperDiscovery,ScholarlyIndexes,ArxivClient,OpenAccessPDFDownloader,AcademicWebSearch}` | 多源并发检索、DOI/标题去重、相关推荐、开放全文下载与免 Key GitHub/OpenReview 学术 Web 扩展 |
| `Infrastructure/TeX` & `Infrastructure/HTML` | 有界静态 TeX/HTML 净化、图片与 KaTeX MathML 本地化、增量只追加 HTML 发布（`HTMLReadingStore`） |
| `Infrastructure/Models/{AIReflowStream,AIReflowRecovery,ChatCompletionStream,NetworkTransport}` | 流式结构计划/译文校验、有界恢复与 SSE 解码 |
| `UI/Platform/HTML/{WebCanvasSupport,HTMLCanvas,PDFSentenceTextCanvas,PDFSentenceScripts,HTMLNoteBridge,HTMLNotesScript}` | WebKit 统一底座（`WebCanvasSupport`）、连续阅读、按语言独立选区、批注浮层、图片预览与页边笔记卡片 |
| `UI/Platform/PDF/PDFCanvas` | 原版 PDF 渲染、高亮叠加、选文浮层与 iPad Pencil 笔迹 |

- 笔记编辑器前端资源由 `scripts/note-editor` 构建；页边卡片使用文档坐标随正文滚动，动画不改变正文几何布局。
- 原始 PDF 与已发布 HTML 块不可变；旧版本通过 `RetainedReading` 保留读取与定位兼容。

### Agent 编排、混合检索与研究记忆
- **统一循环、Harness 与基类整合**：`AgentToolName`（位于 `PaperReaderKit/Domain/Assistant`，作为 27 个工具的名称、只读/单调用/检索分类与中文展示名单一事实来源）、`AgentLoopRunner`（内置会话级只读工具结果缓存、写操作自动失效、覆盖 `read_paper`/`explore_paper_graph` 的停滞检测与 `StreamUsage` 用量透传）、`AgentContextCompactor`（$O(N)$ 增量字节预算）与 `AgentHarness`（`AgentProfile` / `AgentToolGroup` / `AgentBatchDispatcher` / `AgentToolCatalogCache`，位于 `PaperReaderKit/Application/Assistant`）提供领域无关的核心驱动；在 `PaperReaderUI/Application/Assistant` 中通过公共 `@MainActor` 基类 `ReaderAgentBase` 与共享工具执行层 `AgentSharedTools` 统一承载前台维护互斥、个人记忆召回与 Sleep 合并、记忆变更事务与 `ChatSourceVersions` 同步、共享只读/记忆工具派发、引文/数值后置核验、程序性反馈与效用验证，由 `LibraryAgent: ReaderAgentBase` 与 `PaperAssistantAgent: ReaderAgentBase` 两个专职子类分别扩展。
- **模型兼容与思考流**：`ModelCapabilities` 集中管理各模型家族与端点的参数兼容；`ChatCompletionStream` 支持 `reasoning_content`、全程 `<think>/<thought>/<thinking>` 增量路由与本地 `StreamUsage`（`prompt_tokens`/`cached_tokens`/`reasoning_tokens`）透传。
- **扫描页 OCR 与书目**：`PDFScannedPageOCR` 仅在页面无文字层时按需调用设备端 Vision；`BibliographicMetadata` / `BibliographyCodec`（支持 `@string` 宏展开与常见 LaTeX 变音符解码）/ `BibTeXFormatter`（预编译正则）负责 v16 书目、BibTeX/CSL-JSON 与引用格式化，不改变 PDF 字节或已发布页面。
- **设备端检索与持久化基建**：`SQLitePersistentHandle` 与 `SQLiteHelpers`、`JSONCoding` 统一全部 SQLite 连接、事务、绑定与损坏自愈；`LibraryStore` 支持 `sqlite3_backup` 迁移前自动热备，`LibraryRecords.RecordWriter` 与 `appendResearchEvents` 全程复用预编译 `sqlite3_stmt` 并对未变集合及单条追加走 COW 快速路径；`DeviceSemanticEncoder` 复用 `MLMultiArray` 缓冲并通过 `dataPointer` 零拷贝读取向量；`SemanticPassageIndex` 使用轻量 `PassageKey` 指纹、`corpusRevision` $O(1)$ 短路与紧凑行主序矩阵 `SemanticVectorMatrix`（`vDSP_mmul` 整批打分）共同写入单一 `DerivedIndexes/vectors.sqlite`；`LibraryFTSIndex` 持久化至 `DerivedIndexes/search.sqlite`（v2 Schema 集成 CJK 2-gram 列直达 FTS5 BM25、支持单事务 `replaceBatch` 与损坏自动删库重建）；`LibraryAgentSearchIndex` 采用覆盖正文修订和发布页面的指纹与按论文增量语料缓存，以 `LibraryFTSIndex` 为主词法引擎并与 4-bit E5 向量、知识图谱 PPR 单一 RRF 融合，`PaperSearchWarmup` 走单事务批量预热。
- **研究记忆与定期整理**：主库事务内写入 `research_events` 并推进 `research_generation`，`ResearchBriefIndex` 按水位增量更新简报；`MemoryItem` 支持双时态窗口、显著性衰减与 `revisionFingerprint` 乐观校验；`MemorySleepSession`（整批 20 条全覆盖语义锚点 + 单事务原子提交主库替代）与 `NoteReviewSession` 分别负责空闲记忆整理与定期静默笔记修订。
- **跨论文知识网络**：`KnowledgeGraph` / `KnowledgeGraphEngine` / `KnowledgeGraphStore`（`DerivedIndexes/knowledge_graph.sqlite`，共用 `SQLitePersistentHandle` 长连接、预编译语句复用、内存快照缓存、增量 SQL 读写、`kg_pdf_refs` 持久化 PDF 参考文献缓存与损坏自动重建）维护双层本地学术图谱——确定性骨架层（零 Token 提取参考文献与原版 PDF 尾页 `cites` / 倒排索引 $O(\sum d^2)$ `bib_coupled`、笔记深链 `note_links` / `compared_with` 与 `shared_author`）与双时态语义论断层（按需由 `fastModel` 从阅读笔记增量抽取 `improves_over` / `conflicts_with` / `evaluates_on` / `extends` / `reproduces`，复用内置 4-bit E5 向量经 `Accelerate` `vDSP_dotpr` 在同书架同类型内自动合并实体别名并经 `replaceSemanticLayer` 原子替换防重复边，以独立 `mentions` 边桥接论文与按书架隔离的实体节点，经 `isGroundedQuote` 原文落地校验；笔记修改或删除即按 `sourceRevisionHash` 自动失效，已扫描空笔记记录 `scannedNoteHashes` 防重复消耗，用户驳回的语义边写入 `dismissedEdgeIDs` 墓碑并回流至 `ImplicitFeedbackEngine` 与 `AgentProceduralMemory`）；查询侧在后台 `Task.detached` 运行纯 Swift 稀疏矩阵 CSR 缓存与双缓冲零分配 Personalized PageRank（接入书架隔离与隐式关系权重微调），既融合进统一检索 RRF，也通过共享序列化函数 `ReaderModel.buildGraphExplorationPayload` 支撑书库助理与论文助读双入口只读工具 `explore_paper_graph`、`ShelfPaperPreview` 与按年份分层的 `ShelfKnowledgeGraphView` 对外呈现。

### 书库与界面性能约定
- `QuickStartOverlay` 仅在引导命中当前步骤时通过环境条件上报 `anchorPreference`，日常使用无偏好树开销。
- `BookCoverView` 在书架列表中对标准版面启用不透明光栅化并由网格传入精确宽度同步驱动 GPU 缩放与同色阴影底，消除侧栏开合缩放时的白边；`LibraryView` 在 macOS 上对左右两侧栏采用对称的 `ZStack` 滑入/滑出与单次 `leadingInset` / `trailingInset` 重排（替代 `NSSplitView` 逐帧重绘），并通过非状态引用盒记录实时详情宽度、仅在断点变化时更新侧栏指标，两侧栏切换图标位于原生工具栏左右两端，阅读器顶栏与助读侧栏顶栏统一在工具栏下方以 56 pt 高度对齐；`LibraryWorkspaceView` 复用父级容器初始宽度并在首帧测量同步时禁用动画，通过 `ShelfListingCache` 按 `stateRevision` 与筛选键缓存书架列表及标签，同时缓存 `ShelfBookGridLayout` 子视图高度；`ReaderModel` 合并 `save()` 单一 `applySaveMutations` 逻辑、按 `stateRevision` 缓存当前论文高亮/对话/书签，并错峰预热后台索引；`WorkspaceArrival` 采用临界阻尼弹簧与纸幕/透明度淡出完成单表面工作区切换；`ReaderTheme.editorial` 缓存 CoreText 字体实例；已清理暂缓的 `Platform/iPadOS` 与 `#if os(iOS)` 死分支。

---

## 3. 构建与工程规则
- Swift Package 自动发现 target 下的 Swift 文件；`PaperReader.xcodeproj` 仅管理 `App/` 与本地包引用，修改 `project.yml` 后用 `xcodegen generate` 重新生成。
- 运行 `bash scripts/check.sh` 执行严格格式检查、全量测试、离线冒烟与 macOS 构建（默认不构建 iPadOS，如需验证可设置 `CHECK_IPAD=1`）。
- `.build/`、`.local/`、`Artifacts/` 与用户私有书库均属于忽略产物，不入仓。

## 书库快照与检索生命周期

`LibraryArchive` 从 SQLite 在线快照取得在册论文 ID，只收集对应目录。SHA-256 清单用于发现意外损坏，不能证明备份来源。恢复只发布到新目录。文件和数据库没有共用写锁，备份时应暂停编辑。`LibraryAgentSearchIndex` 对相同快照复用检索元数据，增量预热、删除及内容变更触发刷新，取消的分词批次不提前写入指纹。笔记关系批次共用词项与 ID 映射。

多版本关系由 `Paper.editionGroupID` 表达，旧记录缺少此可选字段时按未关联处理。新版本与关系通过同一个书库写入提交，版本间不共享原件、阅读页、笔记、对话或批注。删除或解除关联后清理仅剩一个成员的组。关系不参与证据指纹，不改变原文锚点。
