import Foundation
import Testing

@testable import PaperReaderKit

@Suite("Bibliography infrastructure and v16 migration")
struct BibliographyInfrastructureTests {
    @Test func v15SnapshotMigratesToV16AndPersistsTagsAndMetadata() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "BibliographyMigration-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var paper = Paper(
            title: "Attention Is All You Need", digest: "digest-v15", originalPath: "Originals/a.pdf",
            pageCount: 15, blocks: [], warnings: [], canReflow: true)
        let shelf = try Shelf(name: "Transformers")

        // Build a v15 JSON snapshot without paperTags or bibliographic metadata.
        var v15 = LibraryState()
        v15.version = 15
        v15.papers = [paper]
        v15.shelves = [shelf]
        v15.paperShelfIDs = [paper.id.uuidString: shelf.id]
        let encodedV15 = try JSONEncoder().encode(v15)
        var rawObject = try #require(try JSONSerialization.jsonObject(with: encodedV15) as? [String: Any])
        rawObject["version"] = 15
        rawObject.removeValue(forKey: "paperTags")
        let v15Data = try JSONSerialization.data(withJSONObject: rawObject)

        let decoded = try JSONDecoder().decode(LibraryState.self, from: v15Data)
        #expect(decoded.version == LibraryState.currentVersion)
        #expect(decoded.papers.count == 1)
        #expect(decoded.papers[0].bibliographic == nil)
        #expect(decoded.paperTags.isEmpty)
        #expect(decoded.shelfID(for: paper.id) == shelf.id)

        // Persist v16 with structured bibliographic metadata and cross-shelf tags in LibraryStore.
        let store = try LibraryStore(directory: dir)
        var v16 = try await store.load()
        paper.bibliographic = BibliographicMetadata(
            itemType: .inproceedings,
            authors: ["Ashish Vaswani", "Noam Shazeer"],
            year: 2017,
            venue: "NeurIPS",
            doi: "10.48550/arXiv.1706.03762",
            arxivID: "1706.03762",
            citeKey: "vaswani2017attention"
        )
        v16.papers = [paper]
        v16.shelves = [shelf]
        v16.paperShelfIDs = [paper.id.uuidString: shelf.id]
        v16.addTags(["Transformer", "精读", "transformer"], to: paper.id)
        try await store.save(v16)

        let reloaded = try await LibraryStore(directory: dir).load()
        #expect(reloaded.version == 16)
        #expect(reloaded.tags(for: paper.id) == ["Transformer", "精读"])
        #expect(reloaded.papers[0].bibliographic?.venue == "NeurIPS")
        #expect(reloaded.papers[0].bibliographic?.year == 2017)
        #expect(reloaded.papers[0].bibliographic?.authors == ["Ashish Vaswani", "Noam Shazeer"])

        // Removing the paper cleans up its tags as well.
        var afterDelete = reloaded
        try afterDelete.removePaper(paper.id)
        #expect(afterDelete.tags(for: paper.id).isEmpty)
    }

    @Test func bibTeXAndCSLJSONRoundTripAndBetterBibTeXImportWork() throws {
        var paper = Paper(
            title: "Direct Preference Optimization", digest: "digest-dpo", originalPath: "Originals/dpo.pdf",
            pageCount: 12, blocks: [], warnings: [], canReflow: true)
        paper.sourceURL = "https://arxiv.org/abs/2305.18290"
        paper.bibliographic = BibliographicMetadata(
            itemType: .inproceedings,
            authors: ["Rafael Rafailov", "Archit Sharma"],
            year: 2023,
            venue: "NeurIPS",
            doi: "10.48550/arXiv.2305.18290",
            arxivID: "2305.18290",
            abstractText: "We derive a closed-form RLHF objective.",
            citeKey: "rafailov2023dpo"
        )

        let bib = BibTeXFormatter.entry(for: paper, tags: ["RLHF", "Alignment"])
        #expect(bib.contains("@inproceedings{rafailov2023dpo,"))
        #expect(bib.contains("author = {Rafael Rafailov and Archit Sharma}"))
        #expect(bib.contains("booktitle = {NeurIPS}"))
        #expect(bib.contains("keywords = {RLHF, Alignment}"))

        let cslData = try BibliographyCodec.encodeCSLJSON(
            papers: [paper], tagsByPaper: [paper.id.uuidString: ["RLHF", "Alignment"]])
        let cslArray = try #require(try JSONSerialization.jsonObject(with: cslData) as? [[String: Any]])
        #expect(cslArray.count == 1)
        #expect(cslArray[0]["id"] as? String == "rafailov2023dpo")
        #expect(cslArray[0]["type"] as? String == "paper-conference")
        #expect(cslArray[0]["container-title"] as? String == "NeurIPS")
        #expect(cslArray[0]["keyword"] as? String == "RLHF, Alignment")

        let zoteroBib = """
            @inproceedings{rafailov2023dpo,
              title = {{Direct Preference Optimization}: Your Language Model is Secretly a Reward Model},
              author = {Rafailov, Rafael and Sharma, Archit},
              year = {2023},
              booktitle = {NeurIPS},
              doi = {10.48550/arXiv.2305.18290},
              keywords = {RLHF, Alignment, Preference},
              file = {Full Text PDF:/Users/tester/Zotero/storage/ABC/dpo.pdf:application/pdf}
            }
            """
        let parsed = BibliographyCodec.parseBibTeX(zoteroBib)
        #expect(parsed.count == 1)
        #expect(parsed[0].citeKey == "rafailov2023dpo")
        #expect(parsed[0].metadata.itemType == .inproceedings)
        #expect(parsed[0].metadata.year == 2023)
        #expect(parsed[0].metadata.venue == "NeurIPS")
        #expect(parsed[0].tags == ["RLHF", "Alignment", "Preference"])
        #expect(parsed[0].localPDFPaths == ["/Users/tester/Zotero/storage/ABC/dpo.pdf"])
    }

    @Test func magicWandExtractsMultipleIdentifiersAndTitleIndexSearchesMetadataAndTags() async throws {
        let batch = """
            https://arxiv.org/abs/2305.18290
            10.1038/s41586-021-03819-2, 2401.12345v2
            """
        let queries = BibTeXFormatter.extractOnlineQueries(from: batch)
        #expect(queries == ["2305.18290", "10.1038/s41586-021-03819-2", "2401.12345v2"])

        var paper = Paper(
            title: "Scaling Laws for Neural Language Models", digest: "digest-scale",
            originalPath: "Originals/scale.pdf", pageCount: 30, blocks: [], warnings: [], canReflow: true)
        paper.bibliographic = BibliographicMetadata(
            authors: ["Jared Kaplan"], year: 2020, venue: "arXiv", arxivID: "2001.08361")

        let index = LibraryTitleIndex()
        let docs = [LibraryTitleIndex.Document(paper, tags: ["Scaling", "LLM"])]
        let byAuthor = try await index.search("Kaplan", in: docs)
        let byTag = try await index.search("Scaling", in: docs)
        let byYear = try await index.search("2020", in: docs)
        #expect(byAuthor.map(\.id) == [paper.id])
        #expect(byTag.map(\.id) == [paper.id])
        #expect(byYear.map(\.id) == [paper.id])
    }

    @Test func agentTagPapersIntentAndArgumentParsingWork() throws {
        let allowed = LibraryOrganizationIntent.tools(for: "帮我给这两篇论文打上 RLHF 标签")
        #expect(allowed.contains("tag_papers"))

        let readOnly = LibraryOrganizationIntent.tools(for: "不要动标签，只列出有哪些标签")
        #expect(!readOnly.contains("tag_papers"))

        let id = UUID()
        let json = """
            {"paper_ids":["\(id.uuidString)"],"add_tags":["RLHF","精读"],"remove_tags":["旧标签"]}
            """
        let parsed = try AgentToolArguments.parse(name: "tag_papers", json: json, limits: .init())
        #expect(parsed == .library(.tagPapers([id], add: ["RLHF", "精读"], remove: ["旧标签"])))
    }

    @Test func bibTeXParserExpandsStringMacrosAndDecodesLatexDiacritics() {
        let bib = #"""
            @string{neurips = "Advances in Neural Information Processing Systems"}
            @string{proc = {Proceedings of }}
            @inproceedings{muller2024garcon,
              title = {R\'esum\'e of {M\"uller}'s {Se\~nor} and Gar\c{c}on in {Na\"ive} {Gro\ss} Spaces},
              author = {M{\"u}ller, Bj{\o}rn and Fran\c{c}ois, Ren\'e},
              booktitle = proc # neurips,
              year = {2024},
              keywords = {NLP, nlp, Deep Learning, deep learning}
            }
            """#
        let records = BibliographyCodec.parseBibTeX(bib)
        #expect(records.count == 1)
        let record = records[0]
        #expect(record.title == "Résumé of Müller's Señor and Garçon in Naïve Groß Spaces")
        #expect(record.metadata.authors == ["Müller, Bjørn", "François, René"])
        #expect(record.metadata.venue == "Proceedings of Advances in Neural Information Processing Systems")
        #expect(record.tags == ["NLP", "Deep Learning"])
    }
}
