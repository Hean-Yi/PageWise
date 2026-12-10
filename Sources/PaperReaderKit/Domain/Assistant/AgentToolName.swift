import Foundation

/// Single source of truth for all Agent tool names, concurrency/exclusivity metadata,
/// budget overrides, and reader-facing Chinese activity labels.
public enum AgentToolName: String, CaseIterable, Sendable {
    case searchLibrary = "search_library"
    case searchReadingNotes = "search_reading_notes"
    case searchOnline = "search_online"
    case searchWeb = "search_web"
    case recommendRelated = "recommend_related"
    case readPaper = "read_paper"
    case listLibrary = "list_library"
    case researchOverview = "research_overview"
    case explorePaperGraph = "explore_paper_graph"

    case presentResults = "present_results"
    case prepareImport = "prepare_import"
    case openPaper = "open_paper"
    case closeReadPaper = "close_read_paper"
    case createReadingNote = "create_reading_note"
    case askUser = "ask_user"

    case proposeResearchQuestion = "propose_research_question"
    case rememberPreference = "remember_preference"
    case proposeMemory = "propose_memory"
    case reviseMemory = "revise_memory"
    case forgetMemory = "forget_memory"

    case createShelf = "create_shelf"
    case renameShelf = "rename_shelf"
    case prepareDeleteShelf = "prepare_delete_shelf"
    case movePapers = "move_papers"
    case tagPapers = "tag_papers"
    case prepareDeletePaper = "prepare_delete_paper"
    case prepareLocalImport = "prepare_local_import"

    /// Read-only tools that can execute concurrently in a single batch without mutating state.
    public var isReadOnly: Bool {
        switch self {
        case .searchLibrary, .searchReadingNotes, .searchOnline, .searchWeb, .recommendRelated,
            .readPaper, .listLibrary, .researchOverview, .explorePaperGraph:
            true
        default:
            false
        }
    }

    /// Tools that must be invoked alone in a round so side effects, confirmations, or
    /// memory writes cannot interleave with unrelated calls.
    public var isSingleCallOnly: Bool {
        switch self {
        case .askUser, .createReadingNote, .closeReadPaper, .proposeResearchQuestion,
            .rememberPreference, .proposeMemory, .reviseMemory, .forgetMemory:
            true
        default:
            false
        }
    }

    /// Search/discovery/reading tools tracked for stall detection across consecutive no-gain rounds.
    public var isSearchRead: Bool {
        switch self {
        case .searchLibrary, .searchReadingNotes, .searchOnline, .searchWeb, .recommendRelated,
            .readPaper, .explorePaperGraph:
            true
        default:
            false
        }
    }

    /// Silent memory maintenance tools that may complete a turn without requiring a follow-up prose round.
    public var isSilentMemoryMutation: Bool {
        switch self {
        case .proposeMemory, .reviseMemory, .forgetMemory:
            true
        default:
            false
        }
    }

    public func maxArgumentBytes(default base: Int) -> Int {
        self == .createReadingNote ? max(base, 16_384) : base
    }

    public func maxOutputTokens(default base: Int) -> Int {
        self == .createReadingNote ? max(base, 8_192) : base
    }

    /// Reader-facing Chinese label used consistently across both Library Agent and Paper Assistant UIs.
    public var displayTitle: String {
        switch self {
        case .researchOverview: "查看研究记忆"
        case .proposeResearchQuestion: "记录待查研究问题"
        case .rememberPreference: "记录回答偏好"
        case .proposeMemory: "记录长期研究记忆"
        case .reviseMemory: "更新长期研究记忆"
        case .forgetMemory: "移除长期研究记忆"
        case .listLibrary: "查看书库清单"
        case .createShelf: "新建书架"
        case .renameShelf: "重命名书架"
        case .prepareDeleteShelf: "准备移除书架"
        case .movePapers: "移动论文"
        case .tagPapers: "管理跨架标签"
        case .prepareDeletePaper: "准备删除论文"
        case .prepareLocalImport: "准备导入本地 PDF"
        case .searchLibrary: "检索书库"
        case .searchReadingNotes: "检索阅读笔记"
        case .searchOnline: "在线检索论文"
        case .searchWeb: "检索 GitHub / OpenReview"
        case .recommendRelated: "检索相关论文"
        case .readPaper: "阅读原文"
        case .explorePaperGraph: "探索关联脉络"
        case .presentResults: "整理结果"
        case .prepareImport: "准备导入论文"
        case .openPaper: "定位论文"
        case .closeReadPaper: "精读论文"
        case .createReadingNote: "在原文记笔记"
        case .askUser: "等待确认"
        }
    }

    public static let readOnlyNames: Set<String> = Set(allCases.filter(\.isReadOnly).map(\.rawValue))
    public static let singleCallNames: Set<String> = Set(allCases.filter(\.isSingleCallOnly).map(\.rawValue))
    public static let searchReadNames: Set<String> = Set(allCases.filter(\.isSearchRead).map(\.rawValue))
    public static let silentMemoryNames: Set<String> = Set(allCases.filter(\.isSilentMemoryMutation).map(\.rawValue))
}
