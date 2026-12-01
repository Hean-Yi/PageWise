import Foundation

/// A node in the local disposable scholarly knowledge graph (`DerivedIndexes/knowledge_graph.sqlite`).
public struct KnowledgeGraphNode: Codable, Sendable, Equatable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case paper
        case note
        case entity
    }

    public enum EntityType: String, Codable, Sendable {
        case method
        case dataset
        case task
        case metric
    }

    public let id: String
    public let kind: Kind
    public let entityType: EntityType?
    public let label: String
    public let paperID: UUID?
    public let shelfID: UUID?
    public let year: Int?
    public let updatedAt: Date

    public init(
        id: String, kind: Kind, entityType: EntityType? = nil, label: String,
        paperID: UUID? = nil, shelfID: UUID? = nil, year: Int? = nil, updatedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.entityType = entityType
        self.label = label
        self.paperID = paperID
        self.shelfID = shelfID
        self.year = year
        self.updatedAt = updatedAt
    }

    public static func paperNodeID(_ paperID: UUID) -> String { "paper:" + paperID.uuidString }
    public static func noteNodeID(_ noteID: UUID) -> String { "note:" + noteID.uuidString }
    public static func entityNodeID(_ canonicalKey: String, shelfID: UUID? = nil) -> String {
        if let shelfID {
            return "entity:\(shelfID.uuidString):\(canonicalKey)"
        }
        return "entity:global:\(canonicalKey)"
    }
}

/// A directed, weighted, bi-temporal edge in the local scholarly knowledge graph.
/// Every semantic edge MUST remain grounded in a local paper/note revision hash so edits or
/// deletions automatically invalidate stale claims.
public struct KnowledgeGraphEdge: Codable, Sendable, Equatable, Hashable, Identifiable {
    public enum Layer: String, Codable, Sendable {
        case structural
        case semantic
    }

    public enum Relation: String, Codable, Sendable, CaseIterable {
        case cites
        case bibliographicCoupling = "bib_coupled"
        case noteLinks = "note_links"
        case comparedWith = "compared_with"
        case sharedAuthor = "shared_author"
        case improvesOver = "improves_over"
        case conflictsWith = "conflicts_with"
        case evaluatesOn = "evaluates_on"
        case extends
        case reproduces
        case mentions

        public var displayTitle: String {
            switch self {
            case .cites: "引用"
            case .bibliographicCoupling: "共同引文"
            case .noteLinks: "笔记关联"
            case .comparedWith: "对比笔记"
            case .sharedAuthor: "同作者"
            case .improvesOver: "改进"
            case .conflictsWith: "结论冲突"
            case .evaluatesOn: "评测于"
            case .extends: "扩展"
            case .reproduces: "复现"
            case .mentions: "提及实体"
            }
        }

        public var isSemantic: Bool {
            switch self {
            case .improvesOver, .conflictsWith, .evaluatesOn, .extends, .reproduces:
                true
            case .cites, .bibliographicCoupling, .noteLinks, .comparedWith, .sharedAuthor, .mentions:
                false
            }
        }
    }

    public let id: String
    public let sourceID: String
    public let targetID: String
    public let layer: Layer
    public let relation: Relation
    public let weight: Double
    public let evidencePaperID: UUID?
    public let evidenceNoteID: UUID?
    public let evidencePage: Int?
    public let evidenceQuote: String?
    public let validFrom: Date
    public var invalidAt: Date?
    public let sourceRevisionHash: String?

    public var isActive: Bool { invalidAt == nil }

    public init(
        id: String? = nil, sourceID: String, targetID: String, layer: Layer, relation: Relation,
        weight: Double, evidencePaperID: UUID? = nil, evidenceNoteID: UUID? = nil,
        evidencePage: Int? = nil, evidenceQuote: String? = nil,
        validFrom: Date = Date(), invalidAt: Date? = nil, sourceRevisionHash: String? = nil
    ) {
        self.id =
            id
            ?? "\(layer.rawValue)|\(relation.rawValue)|\(sourceID)|\(targetID)|\(evidenceNoteID?.uuidString ?? "-")"
        self.sourceID = sourceID
        self.targetID = targetID
        self.layer = layer
        self.relation = relation
        self.weight = weight
        self.evidencePaperID = evidencePaperID
        self.evidenceNoteID = evidenceNoteID
        self.evidencePage = evidencePage
        self.evidenceQuote = evidenceQuote
        self.validFrom = validFrom
        self.invalidAt = invalidAt
        self.sourceRevisionHash = sourceRevisionHash
    }
}

public struct KnowledgeGraphSnapshot: Codable, Sendable, Equatable {
    public var nodes: [KnowledgeGraphNode]
    public var edges: [KnowledgeGraphEdge]
    public var fingerprint: String
    public var scannedNoteHashes: Set<String>
    public var dismissedEdgeIDs: Set<String>

    public init(
        nodes: [KnowledgeGraphNode] = [], edges: [KnowledgeGraphEdge] = [], fingerprint: String = "",
        scannedNoteHashes: Set<String> = [], dismissedEdgeIDs: Set<String> = []
    ) {
        self.nodes = nodes
        self.edges = edges
        self.fingerprint = fingerprint
        self.scannedNoteHashes = scannedNoteHashes
        self.dismissedEdgeIDs = dismissedEdgeIDs
    }

    private enum CodingKeys: String, CodingKey {
        case nodes, edges, fingerprint, scannedNoteHashes, dismissedEdgeIDs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        nodes = try container.decodeIfPresent([KnowledgeGraphNode].self, forKey: .nodes) ?? []
        edges = try container.decodeIfPresent([KnowledgeGraphEdge].self, forKey: .edges) ?? []
        fingerprint = try container.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        scannedNoteHashes = try container.decodeIfPresent(Set<String>.self, forKey: .scannedNoteHashes) ?? []
        dismissedEdgeIDs = try container.decodeIfPresent(Set<String>.self, forKey: .dismissedEdgeIDs) ?? []
    }

    public var activeEdges: [KnowledgeGraphEdge] {
        edges.filter { $0.isActive && !dismissedEdgeIDs.contains($0.id) }
    }
}

public struct KnowledgeGraphNeighbor: Sendable, Equatable, Identifiable {
    public enum Direction: String, Sendable, Equatable {
        case outgoing
        case incoming
    }

    public let id: String
    public let node: KnowledgeGraphNode
    public let relation: KnowledgeGraphEdge.Relation
    public let direction: Direction
    public let weight: Double
    public let evidenceNoteID: UUID?
    public let evidencePage: Int?
    public let evidenceQuote: String?

    public init(
        id: String, node: KnowledgeGraphNode, relation: KnowledgeGraphEdge.Relation,
        direction: Direction, weight: Double, evidenceNoteID: UUID? = nil,
        evidencePage: Int? = nil, evidenceQuote: String? = nil
    ) {
        self.id = id
        self.node = node
        self.relation = relation
        self.direction = direction
        self.weight = weight
        self.evidenceNoteID = evidenceNoteID
        self.evidencePage = evidencePage
        self.evidenceQuote = evidenceQuote
    }
}

public struct KnowledgeGraphPPRHit: Sendable, Equatable, Identifiable {
    public var id: String { nodeID }
    public let nodeID: String
    public let paperID: UUID?
    public let label: String
    public let score: Double
    public let hops: Int
    public let viaRelations: [KnowledgeGraphEdge.Relation]

    public init(
        nodeID: String, paperID: UUID?, label: String, score: Double, hops: Int,
        viaRelations: [KnowledgeGraphEdge.Relation]
    ) {
        self.nodeID = nodeID
        self.paperID = paperID
        self.label = label
        self.score = score
        self.hops = hops
        self.viaRelations = viaRelations
    }
}
