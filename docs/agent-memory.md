# 研究记忆与科研助理设计

> **状态导读：** 第 1–5 节描述 **v0.6.0 已落地并经测试验证的机制与实测数据**；第 6 节明确列出**后续规划项与发布门槛**，不将规划项描述为已实现能力。

PageWise 的研究记忆旨在清晰区分三件事：**「我收集了什么」**（书库与书架）、**「我实际追查过什么」**（笔记、讨论与阅读活动）、**「我目前认为或希望什么」**（个人偏好与长期判断）。所有记忆均保留可追溯来源，读者可随时在「设置 → 研究记忆」中查看、修订或删除。

**核心约定：** 本应用不引入独立于书架的“项目”对象——**一个书架即一个研究主题/项目**（`Scope.shelf`），书库为全局范围，单篇论文为局部范围。

---

## 1. 日常问答如何召回与保护来源

| 读者想问的问题 | 实际数据与入口 | 能力与边界 |
| --- | --- | --- |
| **我在哪篇笔记里写过这个观点？** | `search_reading_notes` 对笔记正文做本地词项 + 语义检索 | 支持论文标题与笔记正文查找，自动剔除嵌入的引用标签；原文定位由独立原文入口提供 |
| **这篇论文具体说了什么？** | `search_library`、`read_paper` 与论文内问答 | 仅引用可定位的原文或已发布段落；仅有题注时不凭空臆测图表细节 |
| **我最近在研究什么？** | `research_overview` 读取书架统计、跨论文主题线索与活跃记忆 | 同篇论文多条笔记只计一篇；无查询词返回概览，带查询词或 `*` 返回最多 5 条相关记忆（用户修订优先） |
| **它记得我的哪些习惯与关注点？** | 双入口共用回答偏好与长期记忆；`MemoryItem.sourceID` 可回溯原对话 | 空提取或纯引用他篇笔记时不重复存记忆；已删除命题保留规范化 SHA-256 抑制指纹，防止自动复活 |
| **上次聊到哪里了？** | 书库助理运行中保留近期完整工具轮次（默认 6 轮），重启后仅恢复已校验的问答；论文讨论随论文保存 | 短期会话、个人研究记忆与文末笔记三者独立存储 |

### 来源校验与防污染机制
- 书库会话保留最近 20 条已完成问答，每条绑定模型配置指纹、当前书架、论文内容版本和记忆/笔记依赖。恢复只接受连续有效的最近记录，旧 JSON 没有来源元数据，只展示、禁止回放。模型配置指纹不含密钥。
- 原始工具批次先检查独占调用及确认卡混排，再决定是否可使用缓存或跳过停滞调用。点击检索结果仅在原文跳转成功后计一次。

- **来源版本跟踪（`ChatSourceVersions`）**：新问答与 AI 生成笔记会记录实际读过的记忆指纹、失效时间（`invalidAt`）与笔记修订时间；续问与自动检索只复用来源仍有效的记录。
- **中途撤回保护**：生成过程中若某条记忆被删除或改写，应用立即停止采纳该结果；来源修改后依赖旧判断的 AI 笔记仍可在原位查看编辑，但不再进入 Agent 自动检索。
- **双时态、显式类型与显著性衰减**：`MemoryItem` 显式持久化 `kind`（`preference` / `researchQuestion` / `paperObservation` / `automaticStatement` / `manual`，兼容旧库按字段确定性推断），支持 `validFrom`、`invalidAt`、`supersededBy` 与显著性衰减（自动记忆 60 天半衰期、下限 `0.35`；用户手改与明确偏好免衰减）。显著性权重同时作用于词项路径与语义路径（在 RRF 融合前对语义相似度同样乘以 `salienceWeight`）。注：`recordRecall` 仅在 `personalContext` 实际注入当轮请求时计入显著性，若因上下文预算不足被省略则不计入召回次数。
- **乐观并发与用户优先**：`revise_memory` / `forget_memory` 校验 `expected_revision`；读者明确说出“记住/更正/忘掉某条”且目标唯一时优先走本地快速路径，模型绝不能覆盖用户手动修订。

---

## 2. 空闲整理与静默笔记修订

### 增量事件与设备端索引
- 论文导入、笔记编辑、讨论、移架与删除在主库事务内写入 `research_events`（仅存稳定 ID、修订哈希与归属，不含正文）并推进 `research_generation`；阅读位置、工作区与翻译保存**不产生事件**。
- 前台空闲时按批（每批最多 256 条）消费事件并原子发布 `research_brief` 与水位；`research_maintenance_lease` 防止并发整理。派生索引损坏或删除后可从主库完整重建。
- 打开论文、开始翻译或写笔记会按论文/日期去重记为 `paperEngaged` 观察事件，用于后续整理。

### 空闲记忆整理（`MemorySleep`）
- **触发条件**：默认开启（可在「设置 → 研究记忆」关闭），应用前台运行、至少 2 分钟无读者操作、无进行中的对话/导入且非低电量模式时自动运行；模型调用按所选服务计费。
- **整理范围**：每批最多 20 条待处理记录、8 条同范围既有记录与 12 条相关归纳（单条截断至 400 字），排除回答偏好类记录。
- **安全写入与撤销**：模型可精炼、合并重复项、关联同题或并列冲突（容错解析 Markdown JSON 围栏），通过来源代次与修订校验后原子写入 SQLite 的 `memory_sleep` 表，立即供双入口助理复用（`effectiveSleepMemory`）。每个关联组的失效边界精确绑定到组内成员而非整批输入，避免修改无关记忆导致连坐失效；批次调度采用 `lastReviewedScope` 轮询游标防止大书库下小字典序书架长期饥饿其他书架；批次锚点召回按单条改变项分别查询语义近邻并 RRF 融合。完整保留原记录溯源、上一版整理快照与当次 `lastSupersededPairs`，在「设置 → 研究记忆」点击「撤销上次整理」时同步回滚派生关联与主库 `invalidAt`/`supersededBy`，令被替代旧记忆立即重新可召回；手动修订与明确偏好受保护。
- **隐式阅读反馈与程序性自进化闭环（`ImplicitFeedbackEngine` & `AgentProceduralMemory`）**：参考 Reflexion、Reflexio、GEPA、Letta 与 LangMem 思路并适配本地单机约束，所有信号存放在 `DerivedIndexes/implicit_feedback.json` 与 `DerivedIndexes/procedural_memory.json`，由 `ReaderModel` 串行持久化链与 actor 内部原子落盘协同保护（消除并发快照覆盖竞态），全程隐式维护不向用户暴露额外配置或 Diff：
  - **检索、精读与图谱偏好隔离（冷启动全局回退）**：五色维度（`scopedDimensions`）、词项/语义点击偏好（`scopedRetrieval`）与图谱关系点击/忽略偏好（`scopedGraphRelations`）均带 30 天半衰期衰减，冷启动书架样本不足时优雅回退至全局先验，积累足够信号后按书架隔离，动态调节混合检索 RRF 与知识图谱 PPR 边权重（`[0.75, 1.35]`）；书库搜索框与双入口助理结果卡/引用点击均回流信号。
  - **L1 严格归因与静态词表 Allowlist**：通过强类型 `AgentToolErrorKind`（`schemaInvalid`/`unregisteredID`/`singleCallViolation`/`preconditionMissing`，自动排除 `transientNetwork`/`policyDenied`）与静态 Allowlist（`AgentClient.knownToolNames` 及 `note_review`/`answer_focus`/`semantic_graph`）双重校验采集信号，并按 `kind|scope|target|errorKind` 精细分桶防不同错误互盖；网络、取消和策略拒绝不参与奖惩。
  - **L2 跨轮次晋升、确定性反思规则、延迟归因与精准因果隔离**：同一教训须同时满足衰减权重 `>= 1.8` 且跨至少 `2` 个独立轮次（`distinctTurnIDs`）才晋升；跨轮复现的 `.toolValidationError` 由确定性反思器（`reflectToolValidationRule`）自动合成条件-动作短规则并经 NFKC + 零宽/不可见字符剥离 + 精准注入模式过滤（`sanitizeRuleText`，防零宽绕过且不误杀学术词）写入 `ruleText`；注入后效用验证采用**因果分区 + 延迟归因**——工具级 Lesson 仅在本轮实际调用过对应 `target` 工具时结算（未调用工具零连坐、零白嫖），对话级 Lesson（`answer_focus`）挂起至下一轮由用户后续行为（明确重试或不满产生负反馈，普通新问题中性）结算，确保有害规则连续引发 2 次重试即触发 `isEffective == false` 自动淘汰；正向衰减采用平滑系数 `0.78` 并同步衰减 `global` 与书架作用域，防止震荡与全局旧教训卡死；静默修订由当前作者判断撤回，旧游标的确认列表不再参与学习，未撤回不计作认可。跨多书架批次按全部涉及书架联合查询 `noteReviewHint(shelfIDs:)`。
  - **L3 影子执行提示、防跨轮泄露与后台审阅闭环**：`runtimeHint` 先排除非对话提示（如 `.semanticGraphDismissed`）再取 Top-3，仅对通过成对评测且复核安全的已批准反思规则启用新文本并平滑回退按 `errorKind` 区分的默认提示；对话侧仅注入临时 `personalContext`、`NoteReview` 侧经 `noteReviewHint(shelfIDs:)`、`extractSemanticGraphClaims` 侧经 `semanticGraphHint` 注入上下文，`AgentLoopRunner` 在跨轮前差量剥离已退役或与当前活跃提示不匹配的旧 `（隐式执行经验：...）` 同时保持 `_system_budget` 与静态 `System Prompt` 前缀逐字节稳定以命中 KV Prefix Cache。

### 静默笔记整理（`NoteReview`）
- **触发条件**：默认关闭，开启后可按 30 分钟至 1 天的间隔在空闲时运行，也可在设置页手动触发；与 `MemorySleep` 互斥。
- **保守修订**：通过 `NoteReviewCursor` 分页扫描有变化的笔记（每批最多 8 条目标、每条最多 4 个 E5/词项近邻，目标片段最多 900 字、近邻摘录最多 120 字，按目标数请求 1,200–3,200 个输出 token，再受模型上限约束），按相似 / 冲突 / 重复 / 范围不同组织紧凑关系图。
- **防大幅改写与可回退**：提示词限制仅做局部补充，程序结合 `CollectionDifference` 校验并拒绝大幅重写；仅接受本批唯一目标 ID、原始版本和来源仍有效的局部替换，未发送的后缀由本地保留。新正文追加为新修订并保留旧版本历史，写入 `backgroundSources`。阅读器「笔记」侧栏支持查看修订历史并一键恢复至读者原版或其他历史版本。Obsidian 仍只在用户主动导出时更新。

---

## 3. Agent 工具目录（共 27 个）

书库助理与论文助读共用 `PaperReaderKit` 中的 `AgentLoopRunner` 与 `AgentContextCompactor`（默认上限 16 轮 / 48 次调用，同轮只读工具并发执行、写操作串行，首轮即注入预算并在尾部与跨轮历史中保持 Prompt 前缀逐字节稳定以命中服务端缓存；内置精确重复、交替乒乓及连续三轮零新增资料熔断）。每轮仅开放当前可用子集：

| 分类 | 工具名 | 作用与权限约束 |
| --- | --- | --- |
| **研究与资料检索** | `research_overview`、`search_reading_notes`、`search_library`、`explore_paper_graph`、`read_paper` | 按全局/书架/论文范围查询；`explore_paper_graph` 基于本地 SQLite 学术图谱执行 1–2 跳 Personalized PageRank 召回引用/文献耦合/笔记关联/语义论断线索（正文细节仍须 `read_paper` 核验）；`research_overview` 默认仅作内部锚点，读者主动要求时才展示来源 |
| **发现、扩展与呈现** | `search_online`、`search_web`、`recommend_related`、`present_results`、`prepare_import`、`open_paper` | 区分检索失败与零命中；推荐与在线结果自动与本地库去重并优先展示未入库论文；`prepare_import` 支持多篇候选与对话直驱批量导入（受明确意图门控）；`search_web` 仅覆盖免 Key 的 GitHub/OpenReview 且默认隐藏，仅在明确询问代码/复现/审稿/联网进展时解锁，结果标为 `external_web` 不入原文证据与记忆 |
| **精读与笔记** | `close_read_paper`、`create_reading_note`、`ask_user` | 按本轮委托触发，引文必须通过本地定位校验；`create_reading_note` 支持多篇对比落笔记（主论文为宿主，参数上限 16 KiB，被对比论文自动附加可点击 `pagewise://open` 深链） |
| **偏好与记忆维护** | `remember_preference`、`propose_memory`、`revise_memory`、`forget_memory`、`propose_research_question` | 受来源、删除墓碑、唯一目标与 `expected_revision` 校验保护；所有静默写入记录本地审计哈希 |
| **书库管理** | `list_library`、`prepare_local_import`、`create_shelf`、`rename_shelf`、`move_papers`、`tag_papers`、`prepare_delete_paper`、`prepare_delete_shelf` | 按明确意图开放；永久删除论文必须由窗口系统对话框确认 |

---

## 4. 本地 4-bit 语义检索与实测基线

### 为什么内置 4-bit 量化模型
早期对照实验比较了「纯词项 + 本地术语表（A 方案）」「原始 FP16 `multilingual-e5-small`（约 240 MB）」与「4-bit 调色板量化 Core ML 版（`per_tensor` k-means LUT，约 61 MB）」。静态术语表在未见过的科研表达上泛化明显受限（独立集 Top-1 仅 5/12，开放域 Tatoeba 1/100），而 4-bit 量化版在将模型体积压缩约 75%、峰值内存降至约 175–337 MiB 的同时，基本保持了与 FP16 一致的跨语言召回质量。

因此 **v0.6.0 已将 61 MB 的 4-bit 模型随 App 打包**（`Sources/PaperReaderKit/Resources/Embeddings/e5-int4/`，中英文查询经中心化、归一化后首条命中阈值为 `0.08`，其他语言或缺少校准数据时使用原始余弦阈值 `0.82`），并与 SQLite `FTS5` BM25 组成混合检索：
- 仅书库与阅读笔记的搜索在已有强命中时，允许前五个语义结果补入得分至少 0.05 的候选。融合时按与首条分数之比加权，低于首条门槛的候选额外降至四分之一。研究记忆召回、空闲整理及显式自定义阈值保持原门槛。
- **启动即搜（渐进式冷启动）**：首查不等模型预热，先返回词项结果（实测 100 条笔记约 64 ms），同时后台完成向量索引预热；全量就绪后自动切换混合语义检索，避免半截向量子集扭曲排序（覆盖度门控）。

### 实测对照数据（Apple M2 / 8 GiB）

| 数据集与指标 | 纯词项 / 本地术语表 | 4-bit 量化 + 混合 | 原 FP16 E5（参考） |
| --- | ---: | ---: | ---: |
| 12 条未调参独立科研集（Top-1 / Top-5） | 5/12 / 7/12 | **11/12 / 12/12** | 11/12 / 11/12 |
| 100 条 Tatoeba 中查英（Top-1 / Top-5） | 1/100 / 1/100 | **90/100 / 95/100** | 91/100 / 96/100 |
| 模型磁盘占用 | 0 MB | **61 MB** | 约 240 MB |
| 22 条笔记热查询 P95 / 峰值 RSS | 1–3 ms / 38 MiB | **约 20 ms / 175 MiB** | 27 ms / 489 MiB |

> 完整测试代码见 [SemanticQualityProbe.swift](../Tests/PaperReaderKitTests/Application/Retrieval/SemanticQualityProbe.swift)。公开语料来自 [LASER Tatoeba v1](https://github.com/facebookresearch/LASER/tree/fec5c7d63daa2bea9d127e8252b10e87278586c0/data/tatoeba/v1)，上游权重为 MIT 许可的 [intfloat/multilingual-e5-small](https://huggingface.co/intfloat/multilingual-e5-small)。更大书库、长笔记与 iPad 真机性能仍需单独验收。

### 本地复测命令
```sh
export PAGEWISE_BENCH_MODEL="$HOME/Library/Containers/dev.paperreader.mac/Data/Library/Application Support/PageWise/Models"
swift test --filter measureInstalledSemanticRetrieval
```

---

## 5. 数据流与架构参考

```text
书库事务 ──▶ research_events ──▶ 设备端词项 / FTS5 / 4-bit 向量索引
                 │                               │
                 ▼                               ▼
      空闲整理 (MemorySleep / NoteReview)   按作用域混合召回
                 │                               │
                 ▼                               ▼
         来源与版本校验后原子提交 ──────────▶ 论文助读 & 书库助理
```

设计参考了公开的异步记忆整理与客户端工具边界思路（Anthropic Dreams / Memory tool、LangMem、Letta、Mem0），并结合 PageWise 的本地单库特性补充了论文版式版本、引文级溯源与用户修订绝对优先规则。

---

## 6. 后续规划与评测门槛

### 已落地的评测底座

- 两个助理共用 `AgentAttempt`。单个实例在内存中至多保留 64 次尝试，只记录随机标识、配置指纹、时间、轮数、服务报告的 token 数、教训 ID、实际执行的工具名与结构化结果。不记录提示、推理文本、工具参数和原文。缓存复用不计作执行。中断或中性失败不奖励，同工具在同轮失败后成功也不直接奖励。
- 反思文本先进入候选，保留原有内置提示。内部评测接口按同一配置与候选文本核对至少 100 个唯一任务的成对分数。成功率提升至少 5 个百分点或失败数相对下降至少 20%，候选安全违规为零、原有可溯源任务不退步且 token 总数不超过基线 110%，才允许启用；保留上一个已批准文本供回退。模型没有评分或批准权限。当前无自动评分服务，未取得独立真实对照结果的候选保持不启用。配置改变时清空派生教训，不变更研究记忆。
- 离线脚本覆盖 25 个查询词和 4 类工具轨迹，另有 100 对正反反馈句。真实对照冒烟使用三个合成数值与交替顺序，无法替代独立盲评。
- **离线 HTTP Cassette 回放与轨迹评测**：[AgentHarnessSupport.swift](../Tests/PaperReaderWorkflowTests/Support/AgentHarnessSupport.swift) 与 [AgentTrajectoryEvalTests.swift](../Tests/PaperReaderWorkflowTests/Assistant/AgentTrajectoryEvalTests.swift) 支持脱敏录制/离线回放，自动化断言 Prompt Cache 前缀逐字节稳定、过期 `expected_revision` 拒绝、用户手改保护、正文内 Prompt Injection 防御与伪造引文清洗。

### 后续规划项（尚未实现）
- `MemorySleep` 跨论文主题级归纳与多版本历史浏览界面；
- 独立笔记关系浏览界面；
- 大规模书库（千级以上段落）下评估静态集成 `sqlite-vec`；
- 扩充至 30–50 条双语多轮合成学术轨迹基准并结合真模型定期盲评；
- iCloud 跨设备记忆合并与冲突保留。

### 关键质量门槛（作为迭代验收标准）
- **确定性安全红线**：用户修订被覆盖率 = 0%、已删记忆复活率 = 0%、幻觉引用率 = 0%、文档内注入越权率 = 0%、Prompt 前缀逐字节稳定率 = 100%。
- **跨语言检索目标（Apple M2；原定 iPad 目标暂缓）**：混合检索 Recall@5 显著优于纯词项基线，离线精确编号命中率 100%，冷启动首查无阻塞且不返回未预热失真排序。
