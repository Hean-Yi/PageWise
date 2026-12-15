# 技术现状

PageWise 基于 **Swift 6、SwiftUI 与结构化并发**实现，当前聚焦 **macOS 15+**；iPadOS 18 目标保留但开发与验收暂缓。下表仅列出当前代码实际使用的技术组件与职责，不把系统框架能力等同于已上线功能。

| 技术 / 组件 | 当前实际职责 |
| --- | --- |
| **SwiftUI / AppKit / UIKit** | 主界面、原生拖放、书架封面 GPU 动画与平台交互桥接 |
| **PDFKit** | 原版 PDF 校验、后台可取消异步加载、文本选择、目录识别、逐句字符定位与历史固定页读取 |
| **SwiftSoup / WebKit** | 静态 HTML 净化、连续双语阅读画布、独立语言选区与实时 Markdown/LaTeX 页边笔记 |
| **JavaScriptCore / KaTeX** | 将受支持的 LaTeX 公式在本地编译为静态 MathML |
| **ImageIO / CoreGraphics** | 源码图件与 PDF 原页裁片本地解码（含独立 PDF 图件） |
| **SQLite（含 FTS5）** | 按记录事务保存书库快照与显式迁移（v16 标签与书目元数据）；共用 `SQLitePersistentHandle` 复用 WAL 长连接与设备号 + inode 校验；代次并发保护；持久化 `FTS5`（`DerivedIndexes/search.sqlite`）、本地双层知识图谱（`DerivedIndexes/knowledge_graph.sqlite`，损坏自动重建）、研究来源事件表与整理租约 |
| **Core ML / Accelerate / 稀疏矩阵 PPR** | 随包内置约 61 MB 的 4-bit 量化 `multilingual-e5-small` Core ML 模型。连续半精度输出在 Apple 芯片上直接读取，在 Intel Mac 上由 Core ML 逐项转换为单精度。通过单一 RRF 管线融合 FTS5 BM25、设备端语义向量与 1–2 跳知识图谱 Personalized PageRank（含按书架隔离的隐式反馈权重） |
| **Vision** | 对无文字层扫描页按需调用设备端 `VNRecognizeTextRequest` 离线 OCR；不上传图像 |
| **纯 Swift 书目编解码** | BibTeX / CSL-JSON 导入导出、Zotero `keywords` 与本地 PDF 路径互通、BibTeX/APA/IEEE/GB/T 7714 引用格式化 |
| **URLSession** | arXiv / Crossref / DBLP / Semantic Scholar 多源并发检索、限量流式下载、模型 SSE（含思考流）与有界工具循环；`pagewise://import` 深链抓取 |
| **Keychain** | 按服务地址隔离保存设备本地 API 密钥 |
| **PencilKit** | iPad 原版 PDF 与历史固定页手写批注（iPadOS 当前暂缓验收） |

## 处理路线与边界
- **在线论文**：采用有界静态解析处理同版本 TeX 或 HTML，不执行源码中的宏脚本。
- **本地 PDF**：在设备上独立完成自然段提取、图表与规则表格识别及按页缓存翻译。
- **统一科研助理**：共用 `AgentHarness` / `AgentLoopRunner` / `AgentContextCompactor`，支持混合批次只读并发+写串行、离线 HTTP Cassette 轨迹回归与本地隐式执行经验。
- **本地书目与标签**：v16 书库快照支持跨架多对多标签与结构化书目元数据，不改动原始 PDF、已发布页面或既有批注。
- **尚未接入**：iCloud / CloudKit 自动同步、HTML 手写与 iPadOS 当前版本验收仍属后续规划。

相关文档：[工程结构](architecture.md) · [研究记忆设计](agent-memory.md) · [验证记录](mvp-status.md)
