#if os(macOS)
    import Foundation
    import PaperReaderKit
    import PaperReaderTestSupport
    import Testing
    import WebKit
    @testable import PaperReaderUI

    @Test @MainActor func readingNoteCardPersistsAcrossSidebarChangesAndAnnotationRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try ReaderModel(root: directory)
        await model.load()
        let block = TextBlock(sourcePage: 0, text: "Alpha beta gamma delta evidence.")
        var paper = Paper(
            title: "Note fixture", digest: "notes", originalPath: "unused.pdf", pageCount: 1, blocks: [block],
            warnings: [], canReflow: true)
        paper.htmlReading = try await HTMLReadingStore().append(
            [BilingualBlock(block: block, translation: "中文证据与想法。")], to: nil, paper: paper, root: directory)
        paper.translatedBlockCount = 1
        model.state.papers = [paper]
        #expect(await model.save())
        model.select(paper.id)
        let coordinator = HTMLCoordinator(model: model)
        let web = coordinator.makeView()
        web.frame = CGRect(x: 0, y: 0, width: 1500, height: 900)
        defer { coordinator.stop(web) }
        coordinator.update(web)
        try await noteWait { (try? await noteJS(web, "return !!window.paperNotes")) as? Bool == true }
        _ = try await noteJS(
            web,
            "window.p=document.querySelector('section p');window.original=p.outerHTML;window.height=p.getBoundingClientRect().height;getSelection().setBaseAndExtent(p.firstChild,1,p.firstChild,8)"
        )
        try await noteWait { model.selectionText == "lpha be" }
        _ = try await noteJS(web, "document.querySelector('#annotation-menu .add-note').click()")
        #expect(try await noteJS(web, "return window.paperNotes.editing()") as? Bool == true)
        try await noteWait {
            (try? await noteJS(
                web, "return document.querySelector('.reader-note-card').getAnimations().some(a=>a.id==='note-emerge')"))
                as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                "return !!document.querySelector('.note-link') && document.activeElement.closest('.note-editor')!==null && p.outerHTML===original && p.getBoundingClientRect().height===height"
            ) as? Bool == true)
        _ = try await noteJS(
            web, "for(const a of document.querySelector('.reader-note-card').getAnimations())a.finish()")
        try await noteWait { (try? await noteJS(web, "return !document.querySelector('.note-link')")) as? Bool == true }

        #expect(
            try await noteJS(web, "return document.querySelector('#annotation-menu').classList.contains('note-docked')")
                as? Bool == true)
        var source =
            "# My note\n\n**Evidence** $x^2$\n\n" + String(repeating: "Long content stays accessible.\n\n", count: 20)
        _ = try await web.callAsyncJavaScript(
            "window.editor=document.querySelector('.reader-note-card .note-editor');editor.value=source;editor.dispatchEvent(new Event('input',{bubbles:true}));editor.setSelectionRange(3,6)",
            arguments: ["source": source], in: nil, contentWorld: .defaultClient)
        try await noteWait { model.currentReadingNotes.count == 1 }
        #expect(
            try await noteJS(
                web,
                "const pos=editor.value.indexOf('Evidence')+2;editor.setSelectionRange(pos,pos);editor.querySelector('.cm-content').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',code:'ArrowRight',bubbles:true}));const moved=editor.selectionStart===pos+1;editor.setSelectionRange(3,6);return moved"
            ) as? Bool == true)
        #expect(model.currentReadingNotes[0].anchors[0].text == "lpha be")
        #expect(model.currentHighlights.isEmpty)
        coordinator.update(web, sidebarOpen: false)
        try await noteWait {
            (try? await noteJS(web, "return document.querySelector('.reader-note-card').dataset.placement")) as? String
                == "right"
        }
        #expect(
            try await noteJS(web, "return editor.value===source && editor.selectionStart===3", ["source": source])
                as? Bool == true)
        _ = try await noteJS(web, "document.querySelector('[data-color=blue]').click()")
        try await noteWait { model.currentHighlights.count == 1 }
        coordinator.update(web)
        _ = try await noteJS(web, "document.querySelector('[data-mode=underline]').click()")
        try await noteWait { model.currentHighlights.first?.style == .underline }
        coordinator.update(web)
        _ = try await noteJS(web, "document.querySelector('#annotation-menu .remove').click()")
        try await noteWait { model.currentHighlights.isEmpty }
        #expect(model.currentReadingNotes.count == 1)
        coordinator.update(web, sidebarOpen: true)
        try await noteWait {
            (try? await noteJS(web, "return document.querySelector('.reader-note-card').dataset.placement")) as? String
                == "floating"
        }
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.note-content math')")) as? Bool == true
        }
        source += "\n\n**Live update** $z_1$"
        _ = try await noteJS(
            web,
            "editor.value='Old preview';editor.dispatchEvent(new Event('input',{bubbles:true}));editor.value=source;editor.dispatchEvent(new Event('input',{bubbles:true}))",
            ["source": source])
        try await noteWait {
            (try? await noteJS(
                web,
                "return [...document.querySelectorAll('.note-content strong')].some(e=>e.textContent==='Live update') && document.querySelectorAll('.note-content math').length===2"
            )) as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                "return getComputedStyle(document.querySelector('.note-content')).display==='none' && getComputedStyle(editor).display!=='none' && !!editor.querySelector('.cm-content') && !document.querySelector('.reader-note-card textarea')"
            ) as? Bool == true)
        #expect(
            try await noteJS(
                web,
                "return document.querySelector('.reader-note-card').getBoundingClientRect().height<=420 && p.outerHTML===original && p.getBoundingClientRect().height===height"
            ) as? Bool == true)
        try await noteWait {
            (try? await noteJS(web, "return editor.querySelectorAll('math').length===2")) as? Bool == true
        }
        _ = try await noteJS(
            web,
            "window.mathPosition=editor.value.indexOf('$z_1$');editor.setSelectionRange(mathPosition+2,mathPosition+2)")
        #expect(try await noteJS(web, "return editor.querySelectorAll('math').length===1") as? Bool == true)
        _ = try await noteJS(web, "editor.noteEditor.view.dispatch({changes:{from:mathPosition+4,insert:'^2'}})")
        try await noteWait { model.currentReadingNotes.first?.markdown.contains("$z_1^2$") == true }
        _ = try await noteJS(web, "editor.noteEditor.undo()")
        try await noteWait { model.currentReadingNotes.first?.markdown == source }
        _ = try await noteJS(web, "editor.setSelectionRange(editor.value.length,editor.value.length)")
        _ = try await noteJS(web, "window.paperNotes.finish()")
        await model.flushReadingNotes()
        #expect(model.savedNoteRevision == model.noteRevision)
        coordinator.update(web, sidebarOpen: false)
        try await noteWait {
            (try? await noteJS(
                web,
                "return !document.querySelector('.reader-note-card').hidden && !document.querySelector('.reader-note-card').classList.contains('active')"
            )) as? Bool == true
        }
        // WebKit pauses visual animation clocks in the offscreen fixture. Settle before checking final geometry.
        _ = try await noteJS(
            web, "for(const a of document.querySelector('.reader-note-card').getAnimations())a.finish()")
        #expect(
            try await noteJS(
                web,
                "return document.querySelector('.reader-note-card').getBoundingClientRect().height<=168.5 && document.querySelectorAll('.note-wave').length>0 && !document.querySelector('.note-link')"
            ) as? Bool == true)
        // Scrolling must use native document coordinates, without rebuilding decorations or relocating cards.
        _ = try await noteJS(
            web,
            "const pad=document.createElement('div');pad.style.height='2000px';document.body.append(pad);window.wave=document.querySelector('.note-wave');window.card=document.querySelector('.reader-note-card');window.documentTop=card.getBoundingClientRect().top+scrollY;window.placements=0;const place=paperNoteLayout.place;paperNoteLayout.place=(...a)=>{placements++;return place(...a)};window.scrollTo(0,120)"
        )
        try await noteWait { (try? await noteJS(web, "return scrollY===120")) as? Bool == true }
        #expect(
            try await noteJS(
                web,
                "return document.querySelector('.note-wave')===wave && Math.abs(card.getBoundingClientRect().top+scrollY-documentTop)<0.5 && placements===0"
            ) as? Bool == true)
        _ = try await noteJS(web, "window.scrollTo(0,0)")
        try await noteWait { (try? await noteJS(web, "return scrollY===0")) as? Bool == true }
        // Hover works in both directions; the direct connector floats above text without intercepting it.
        _ = try await noteJS(
            web,
            "window.anchor=paperNoteLayout.rects(paperSelection.parts()).at(0);const r=document.createRange();r.setStart(p.firstChild,1);r.setEnd(p.firstChild,8);window.anchor=r.getBoundingClientRect();p.dispatchEvent(new PointerEvent('pointermove',{bubbles:true,clientX:anchor.left+2,clientY:anchor.top+2}))"
        )
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.note-link')")) as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                #"""
                window.forward=document.querySelector('.note-link').getAttribute('d');
                for(const animation of card.getAnimations())animation.finish();
                const cardBox=card.getBoundingClientRect(),endpoint=document.querySelector('.note-link-end');
                const decoration=getComputedStyle(document.querySelector('#reader-note-decoration')),lift=getComputedStyle(document.querySelector('#reader-note-lift'));
                return Math.abs(Number(forward.split(' ')[2])-(anchor.top+anchor.bottom)/2)<.5
                  && Math.abs(Number(endpoint.getAttribute('cy'))-scrollY-(cardBox.top+cardBox.bottom)/2)<.5
                  && Math.abs(Number(endpoint.getAttribute('cx'))-cardBox.left)<.5
                  && !forward.includes(' L ') && forward.includes(' C ')
                  && Number(decoration.zIndex)>Number(lift.zIndex) && decoration.pointerEvents==='none'
                  && document.querySelectorAll('#reader-note-lift span').length>0;
                """#
            ) as? Bool == true)
        _ = try await noteJS(
            web, "document.querySelector('.reader-note-card').dispatchEvent(new MouseEvent('mouseenter'))")
        try await noteWait {
            (try? await noteJS(web, "return document.querySelector('.note-link')?.getAttribute('d')!==forward"))
                as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                "return document.querySelectorAll('.note-link-start,.note-link-end').length===2 && document.querySelector('.note-wave').getAttribute('d').includes(' C ')"
            ) as? Bool == true)
        _ = try await noteJS(
            web,
            "document.dispatchEvent(new PointerEvent('pointermove',{clientX:0,clientY:0}));await new Promise(resolve=>setTimeout(resolve,60))"
        )
        #expect(
            try await noteJS(web, "return !document.querySelector('.reader-note-card').classList.contains('active')")
                as? Bool == true)
        _ = try await noteJS(
            web,
            "for(let i=0;i<8;i++)p.dispatchEvent(new PointerEvent('pointermove',{bubbles:true,clientX:anchor.left+2+i,clientY:anchor.top+2}));await new Promise(resolve=>setTimeout(resolve,60))"
        )
        #expect(
            try await noteJS(web, "return document.querySelector('.reader-note-card').classList.contains('active')")
                as? Bool == true)
        let saved = try #require(model.currentReadingNotes.first)
        let reopened = try ReaderModel(root: directory)
        await reopened.load()
        #expect(reopened.state.readingNotes == [saved])
        _ = try await noteJS(web, "card.querySelector('header button[aria-label=\"删除笔记\"]').click()")
        try await noteWait { model.currentReadingNotes.isEmpty }
        coordinator.update(web)
        _ = try await noteJS(web, "document.querySelector('#reader-note-undo').click()")
        try await noteWait { model.currentReadingNotes.first?.markdown == source }
        coordinator.update(web)
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.reader-note-card')")) as? Bool == true
        }
        _ = try await noteJS(web, "window.paperNotes.open(id,true)", ["id": saved.id.uuidString])
        try await noteWait {
            (try? await noteJS(web, "return !!document.activeElement?.closest('.reader-note-card .note-editor')"))
                as? Bool == true
        }
        #expect(
            try await noteJS(web, "return document.querySelector('.reader-note-card .note-editor').value") as? String
                == source)
        #expect(
            try await noteJS(
                web,
                "const r=document.querySelector('.reader-note-card').getBoundingClientRect();return [...document.querySelectorAll('#annotation-menu .swatch')].every(e=>{const b=e.getBoundingClientRect();return b.left>=r.left && b.right<=r.right;})"
            ) as? Bool == true)
        #expect(
            try await noteJS(
                web,
                "const e=new ClipboardEvent('copy',{clipboardData:new DataTransfer(),cancelable:true});document.dispatchEvent(e);return !e.defaultPrevented"
            ) as? Bool == true)
        _ = try await noteJS(web, "window.paperNotes.finish()")
        try await noteWait {
            (try? await noteJS(
                web,
                "const card=document.querySelector('.reader-note-card');return !card.getAnimations().some(a=>a.id==='note-emerge') && card.style.willChange==='';"
            )) as? Bool == true
        }
        model.select(nil)
    }

    @Test @MainActor func clickingChineseAnnotationUsesExactHitAndDoesNotPaintCollapsedWhitespace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try ReaderModel(root: directory)
        await model.load()
        let block = TextBlock(sourcePage: 0, text: "Original evidence.")
        var paper = Paper(
            title: "Chinese note fixture", digest: "chinese-note", originalPath: "unused.pdf", pageCount: 1,
            blocks: [block], warnings: [], canReflow: true)
        paper.htmlReading = try await HTMLReadingStore().append(
            [BilingualBlock(block: block, translation: String(repeating: "中文跨行证据包含不同文字与标点。", count: 10))],
            to: nil, paper: paper, root: directory)
        model.state.papers = [paper]
        #expect(await model.save())
        model.select(paper.id)
        let coordinator = HTMLCoordinator(model: model)
        let web = coordinator.makeView()
        web.frame = CGRect(x: 0, y: 0, width: 900, height: 900)
        defer { coordinator.stop(web) }
        coordinator.update(web)
        try await noteWait { (try? await noteJS(web, "return !!window.paperNotes")) as? Bool == true }
        _ = try await noteJS(
            web,
            #"""
            window.section=document.querySelector('section');window.cn=section.querySelector('.translation');
            cn.firstChild.data='\n  '+cn.textContent+'\n';window.before=section.innerHTML;
            paperSelection.highlights([{key:section.dataset.key,text:'Original evidence.',range:[0,18],sourceOnly:true}]);
            window.initialLines=[...CSS.highlights.get('saved')].filter(r=>r.startContainer===cn.firstChild);
            window.initialBoxes=initialLines.flatMap(r=>[...r.getClientRects()]).filter(r=>r.width>.01&&r.height>0).map(r=>({left:r.left,top:r.top+scrollY,width:r.width,height:r.height}));
            window.r=document.createRange();r.setStart(cn.firstChild,3);r.setEnd(cn.firstChild,5);window.box=r.getBoundingClientRect();
            window.clickAt=(x,y)=>{cn.dispatchEvent(new PointerEvent('pointerdown',{bubbles:true,clientX:x,clientY:y}));cn.dispatchEvent(new MouseEvent('click',{bubbles:true,clientX:x,clientY:y}));};
            clickAt(box.left-2,(box.top+box.bottom)/2);
            """#)
        #expect(try await noteJS(web, "return paperNotes.editing()") as? Bool == false)
        #expect(
            try await noteJS(
                web,
                #"""
                const painted=[...document.querySelectorAll('#reader-annotation-backgrounds span')];
                return initialLines.length>3 && initialLines.every(r=>[...r.getClientRects()].filter(b=>b.width>.01&&b.height>0).length===1)
                  && initialBoxes.every(b=>painted.some(e=>['left','top','width','height'].every(k=>Math.abs(parseFloat(e.style[k])-b[k])<.5)));
                """#
            ) as? Bool == true)
        _ = try await noteJS(web, "clickAt(box.left+2,(box.top+box.bottom)/2)")
        try await noteWait {
            (try? await noteJS(web, "return document.querySelectorAll('#reader-note-lift span').length>0")) as? Bool
                == true
        }
        #expect(
            try await noteJS(web, "return paperSelection.parts().every(p=>p.target==='translation')") as? Bool == true)
        #expect(
            try await noteJS(
                web,
                #"""
                const spans=[...document.querySelectorAll('#reader-note-lift span')];
                const backgrounds=[...document.querySelectorAll('.note-lift-highlight')];
                return backgrounds.length===initialBoxes.length && backgrounds.every((e,i)=>['left','top','width','height'].every(k=>Math.abs(parseFloat(e.style[k])-initialBoxes[i][k])<.5))
                    && section.innerHTML===before && spans.every(s=>!s.textContent.includes('\n') && getComputedStyle(s).fontFamily===getComputedStyle(cn).fontFamily && parseFloat(s.style.lineHeight)<parseFloat(getComputedStyle(cn).lineHeight))
                    && Math.abs(parseFloat(spans[0].style.top)-box.top-scrollY)<1;
                """#) as? Bool == true)
        _ = try await noteJS(web, "paperNotes.finish()")
        try await noteWait {
            (try? await noteJS(web, "return !document.querySelector('.note-lift-group')")) as? Bool == true
        }
        // The reported case ends partway through a line while the remaining highlight continues below.
        _ = try await noteJS(
            web,
            #"""
            window.cut=initialLines[3].startOffset+5;
            paperSelection.restore([{key:section.dataset.key,target:'translation',start:3,end:cut,text:cn.textContent.slice(3,cut)}]);paperNotes.begin();
            """#)
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.note-lift-highlight')")) as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                #"""
                const rest=[...CSS.highlights.get('saved')].filter(r=>r.startContainer===cn.firstChild);
                const lifted=[...document.querySelectorAll('.note-lift-highlight')];
                const tail=rest[0].getBoundingClientRect(),last=lifted.at(-1);
                return rest[0].startOffset===cut && lifted.length===4
                  && rest.every(r=>[...r.getClientRects()].filter(b=>b.width>.01&&b.height>0).length===1)
                  && Math.abs(parseFloat(last.style.left)+parseFloat(last.style.width)-tail.left)<.5
                  && Math.abs(parseFloat(last.style.top)-tail.top-scrollY)<.5
                  && Math.abs(parseFloat(last.style.height)-tail.height)<.5 && section.innerHTML===before;
                """#) as? Bool == true)
        _ = try await noteJS(web, "paperNotes.finish()")
        model.select(nil)
    }

    @Test @MainActor func readingNoteSaveFailureRetainsDraftAndCanRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try ReaderModel(root: root)
        await model.load()
        let note = ReadingNote(
            paperID: UUID(), contentVersion: "stable",
            anchors: [NoteAnchor(key: "a", target: "source", text: "word", start: 0, end: 4)],
            markdown: "Never lose $x^2$.")
        model.state.readingNotes = [note]
        model.noteRevision = 1
        // Keep the original directory in place. A persistent WAL connection survives a directory rename.
        let blocker = try LibraryStore(directory: root)
        var newer = try await blocker.load()
        newer.shelves = [try Shelf(name: "External writer")]
        try await blocker.save(newer)
        await model.flushReadingNotes()
        #expect(model.noteSaveFailed)
        #expect(model.savedNoteRevision == 0)
        #expect(model.state.readingNotes == [note])
        // Reload the committed baseline and merge the retained draft, just as a conflict retry must do.
        let refreshed = try await model.store.load()
        model.state.shelves = refreshed.shelves
        await model.flushReadingNotes()
        #expect(!model.noteSaveFailed)
        #expect(model.savedNoteRevision == 1)
        let reopened = try ReaderModel(root: root)
        await reopened.load()
        #expect(reopened.state.readingNotes == [note])
        #expect(reopened.state.shelves == newer.shelves)
    }

    @Test @MainActor func noteLiftTransfersOnlySelectedPaintAndRestoresItOnExit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try ReaderModel(root: directory)
        await model.load()
        let block = TextBlock(sourcePage: 0, text: "Alpha beta gamma delta evidence.")
        var paper = Paper(
            title: "Lift fixture", digest: "lift", originalPath: "unused.pdf", pageCount: 1, blocks: [block],
            warnings: [], canReflow: true)
        paper.htmlReading = try await HTMLReadingStore().append(
            [BilingualBlock(block: block, translation: "中文独立标记。")], to: nil, paper: paper, root: directory)
        model.state.papers = [paper]
        model.select(paper.id)
        let coordinator = HTMLCoordinator(model: model)
        let web = coordinator.makeView()
        web.frame = CGRect(x: 0, y: 0, width: 1500, height: 900)
        defer { coordinator.stop(web) }
        coordinator.update(web)
        try await noteWait { (try? await noteJS(web, "return !!window.paperNotes")) as? Bool == true }
        _ = try await noteJS(
            web,
            #"""
            window.p=document.querySelector('section p');window.before=p.outerHTML;window.height=p.getBoundingClientRect().height;
            window.key=p.closest('section').dataset.key;
            window.marks=[{key,target:'source',text:p.textContent.slice(0,10),range:[0,10],color:'red',style:'highlight'},
              {key,target:'source',text:p.textContent.slice(10,20),range:[10,20],color:'blue',style:'underline'},
              {key,target:'source',text:p.textContent.slice(21),range:[21,p.textContent.length],color:'purple'}];
            paperSelection.highlights(marks);
            const untouched=CSS.highlights.get('saved-purple-highlight'),fragment=[...untouched][0];
            const pixels=document.querySelector('#reader-annotation-backgrounds > div:last-child span');
            const cut=document.createRange();cut.setStart(p.firstChild,3);cut.setEnd(p.firstChild,14);
            const intact=()=>untouched===CSS.highlights.get('saved-purple-highlight')&&untouched.has(fragment)&&pixels.isConnected;
            paperSelection.liftRanges([cut]);window.keptUnrelatedPaint=intact();
            paperSelection.liftRanges([]);window.keptUnrelatedPaint&&=intact();
            window.note={id:'lift-note',anchors:[{key,target:'source',text:p.textContent.slice(3,14),start:3,end:14}],markdown:'A note',html:'<p>A note</p>'};
            paperNotes.sync([note]);paperNotes.open(note.id,true);
            """#)
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.note-lift-underline')")) as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                #"""
                const lifted=document.querySelector('.note-lift-group');window.group=lifted;
                const red=[...CSS.highlights.get('saved-red-highlight')];
                const blue=[...CSS.highlights.get('saved-blue-underline')];
                return keptUnrelatedPaint && red.length===1 && red[0].startOffset===0 && red[0].endOffset===3
                  && blue.length===1 && blue[0].startOffset===14 && blue[0].endOffset===20
                  && lifted.querySelector('.note-lift-highlight').style.background==='rgb(245, 170, 166)'
                  && lifted.querySelector('.note-lift-underline').style.background==='rgb(181, 213, 248)'
                  && !!lifted.querySelector('.note-lift-waves .note-wave')
                  && !!document.querySelector('#reader-note-decoration .note-wave[mask]')
                  && [...CSS.highlights.get('reader-selection')].length===0
                  && paperSelection.copyText()===note.anchors[0].text
                  && p.outerHTML===before && p.getBoundingClientRect().height===height;
                """#) as? Bool == true)
        // Changing the saved paint during editing updates the same moving unit, without replaying its lift.
        _ = try await noteJS(web, "marks[0].color='green';paperSelection.highlights(marks)")
        try await noteWait {
            (try? await noteJS(
                web,
                "return document.querySelector('.note-lift-highlight')?.style.background==='rgb(183, 219, 158)'"))
                as? Bool == true
        }
        #expect(try await noteJS(web, "return document.querySelector('.note-lift-group')===group") as? Bool == true)
        _ = try await noteJS(web, "paperNotes.finish()")
        try await noteWait {
            (try? await noteJS(web, "return !document.querySelector('.note-lift-group')")) as? Bool == true
        }
        #expect(
            try await noteJS(
                web,
                #"""
                const green=[...CSS.highlights.get('saved-green-highlight')],blue=[...CSS.highlights.get('saved-blue-underline')];
                return green[0].startOffset===0 && green[0].endOffset===10 && blue[0].startOffset===10 && blue[0].endOffset===20
                  && !CSS.highlights.has('note-lift') && !document.querySelector('.note-wave[mask]')
                  && !document.querySelector('#note-wave-cutouts') && p.outerHTML===before;
                """#) as? Bool == true)
        model.select(nil)
    }

    @Test(arguments: [false, true]) @MainActor
    func insertingAndOpeningLibraryNotesUsesTheRealNoteEditor(pdf: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try ReaderModel(root: root, credentials: WorkflowCredentials())
        await model.load()
        let file = root.appendingPathComponent("evidence.pdf")
        try AttentionFixture.write(to: file)
        let target = try #require(await model.importURLs([file]).first)
        model.select(target)
        let document = try #require(model.paper)
        let quote = "Multiple attention heads"
        let passage = Evidence(id: "source", title: document.title, text: quote, paperID: target, sourcePage: 1)
        let memory = try await model.saveDiscussionNote(
            in: model.discussionNoteScope(for: target), sources: [(passage, quote)],
            markdown: "检索预算不同，比较时应按实际消耗分组。", requestID: UUID())
        let block = TextBlock(sourcePage: 0, text: "A reader can check the evidence.")
        let noteID = UUID()
        let web: WKWebView
        var pdfCoordinator: StandaloneReadingNoteEditor.Coordinator?
        var htmlCoordinator: HTMLCoordinator?
        if pdf {
            let fragments = try await PDFReadingNoteLocator().locate(quote: "Understanding", pageIndex: 0, in: file)
            let note = ReadingNote(
                id: noteID, paperID: target, contentVersion: "", anchors: fragments.map(\.anchor), markdown: "")
            let session = PDFNoteEditorSession(note: note, marks: [])
            model.pdfNoteEditor = session
            let coordinator = StandaloneReadingNoteEditor(model: model, note: session.note).makeCoordinator()
            pdfCoordinator = coordinator
            web = coordinator.makeView()
        } else {
            var paper = Paper(
                title: "A local reading", digest: "fixture", originalPath: "unused.pdf", pageCount: 1,
                blocks: [block], warnings: [], canReflow: true)
            paper.htmlReading = try await HTMLReadingStore().append(
                [BilingualBlock(block: block, translation: "证据")],
                to: nil, paper: paper, root: root)
            paper.translatedBlockCount = 1
            model.state.papers.append(paper)
            model.select(paper.id)
            model.openRetainedReading(nil)
            let anchor = NoteAnchor(key: block.id.uuidString, target: "source", text: "reader", start: 2, end: 8)
            try #require(model.updateReadingNote(id: noteID, anchors: [anchor], markdown: "A reference"))
            let coordinator = HTMLCoordinator(model: model)
            htmlCoordinator = coordinator
            web = coordinator.makeView()
            coordinator.update(web)
        }
        web.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        defer {
            pdfCoordinator?.stop()
            htmlCoordinator?.stop(web)
        }
        if pdf {
            try await noteWait { (try? await noteJS(web, "return !!window.pdfEditor")) as? Bool == true }
            pdfCoordinator?.updateCitationRequest(1, in: web)
        } else {
            try await noteWait {
                (try? await noteJS(web, "return !!document.querySelector('.reader-note-card')")) as? Bool == true
            }
            _ = try await noteJS(web, "paperNotes.open(id,true)", ["id": noteID.uuidString])
            try await noteWait {
                (try? await noteJS(
                    web, "return document.querySelector('.note-icon-button[title=\"引用阅读笔记\"]').offsetWidth>0"))
                    as? Bool == true
            }
            let issues = try await noteJS(
                web,
                """
                const e=document.querySelector('.note-editor').noteEditor;e.setSelectionRange(2,11);
                const b=document.querySelector('[aria-label="引用阅读笔记"]'), plate=b.querySelector('.ink-plate');
                const reduced=matchMedia('(prefers-reduced-motion:reduce)').matches;
                const companion=plate.nextElementSibling;
                plate.style.transition=companion.style.transition='none';
                const rest=getComputedStyle(plate).transform, width=b.offsetWidth, height=b.offsetHeight;
                b.dispatchEvent(new KeyboardEvent('keydown',{key:' ',bubbles:true}));
                const pressed=getComputedStyle(plate).transform;
                const second=getComputedStyle(companion).transform;
                b.dispatchEvent(new KeyboardEvent('keyup',{key:' ',bubbles:true}));
                b.click();
                const issues=[];
                if((rest!==pressed)!==!reduced)issues.push('ink press: '+rest+' to '+pressed);
                if((plate.getAnimations().length>0)!==!reduced)issues.push('missing release animation');
                if((second!=='none')!==!reduced || (companion.getAnimations().length>0)!==!reduced)issues.push('second quotation motion');
                const paper=document.querySelector('[aria-label="删除笔记"] .ink-plate'), rim=paper.ownerSVGElement;
                if(!rim.ownerSVGElement || Math.abs(rim.viewBox.baseVal.height-9.1)>0.01 || getComputedStyle(rim).overflowX!=='hidden')issues.push('wastebasket rim');
                const source=document.querySelector('[aria-label="定位笔记原文"]'), page=source.querySelector('.ink-plate');
                page.style.transition='none';
                source.dispatchEvent(new KeyboardEvent('keydown',{key:' ',bubbles:true}));
                const turn=getComputedStyle(page).transform;
                if(reduced ? turn!=='none' : new DOMMatrix(turn).a>=0)issues.push('page stayed on the same side');
                source.dispatchEvent(new KeyboardEvent('keyup',{key:' ',bubbles:true}));
                if(width!==b.offsetWidth || height!==b.offsetHeight)issues.push('button resized');
                return issues;
                """)
            #expect(issues as? [String] == [])
        }
        try await noteWait { model.notePassageSheet != nil }
        guard case .picker(let draft) = model.notePassageSheet else {
            Issue.record("引用选择器未打开")
            return
        }
        let choices = try await model.readingNoteEvidence(query: "检索预算")
        let choice = try #require(choices.first { $0.readingNoteID == memory.id })
        try await model.insertNotePassage(choice, into: draft)
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.cm-content a[data-passage]')")) as? Bool == true
        }
        let note = try #require(model.currentReadingNotes.first { $0.id == noteID })
        let citation = try #require(note.citations?.first)
        #expect(note.markdown.contains(citation.url.absoluteString))
        if !pdf { #expect(note.markdown.hasPrefix("A [reference](")) }
        // Exercise the down/up sequence on the live CodeMirror DOM. An editable mark can
        // disappear during mousedown, before click is ever dispatched to the link.
        for gesture in ["mouse", "touch", "keyboard"] {
            model.notePassageSheet = nil
            let stable = try await noteJS(
                web,
                """
                const e=document.querySelector('.note-editor').noteEditor;
                const a=e.view.contentDOM.querySelector('a[data-passage]');
                if(!a || a.isContentEditable || a.tabIndex!==0) return false;
                const before=e.value, caret=e.selectionStart;
                if(gesture==='keyboard'){
                    a.focus();
                    a.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true}));
                }else{
                    const rect=a.getBoundingClientRect(), event={bubbles:true,cancelable:true,
                        button:0,clientX:rect.left+rect.width/2,clientY:rect.top+rect.height/2};
                    a.dispatchEvent(new PointerEvent('pointerdown',{...event,pointerType:gesture,buttons:1}));
                    if(gesture==='mouse') a.dispatchEvent(new MouseEvent('mousedown',{...event,buttons:1}));
                    await new Promise(resolve=>setTimeout(resolve,20));
                    if(!a.isConnected || a!==e.view.contentDOM.querySelector('a[data-passage]') || e.selectionStart!==caret) return false;
                    a.dispatchEvent(new PointerEvent('pointerup',{...event,pointerType:gesture}));
                    if(gesture==='touch') a.dispatchEvent(new MouseEvent('mousedown',{...event,buttons:1}));
                    a.dispatchEvent(new MouseEvent('mouseup',event));
                    a.dispatchEvent(new MouseEvent('click',event));
                }
                return a.isConnected && e.value===before;
                """, ["gesture": gesture])
            try #require(stable as? Bool == true, "打开引用时编辑选区与链接应保持稳定：\(gesture)")
            try await noteWait {
                if case .preview = model.notePassageSheet { return true }
                return false
            }
        }
        model.notePassageSheet = nil
        let editable = try await noteJS(
            web,
            """
            const e=document.querySelector('.note-editor').noteEditor;
            const a=e.view.contentDOM.querySelector('a[data-passage]');
            const source=e.value;
            a.focus();a.dispatchEvent(new KeyboardEvent('keydown',{key:'F2',bubbles:true,cancelable:true}));
            const showingSource=!e.view.contentDOM.querySelector('a[data-passage]') && e.view.contentDOM.textContent.includes('paperreader://passage/');
            e.setSelectionRange(source.length,source.length);
            return showingSource && source===e.value && !!e.view.contentDOM.querySelector('a[data-passage]');
            """)
        #expect(editable as? Bool == true)
        #expect(model.notePassageSheet == nil)
        let preview = try await model.previewLocalPassage(noteID: note.id, citationID: citation.id)
        #expect(
            preview.noteMarkdown == memory.markdown && preview.readingNoteID == memory.id
                && preview.title == model.state.papers.first { $0.id == target }?.title)
        if !pdf {
            model.notePassageSheet = nil
            _ = try await noteJS(
                web, "paperNotes.finish();document.querySelector('.note-content a[data-passage]').click()")
            try await noteWait {
                if case .preview = model.notePassageSheet { return true }
                return false
            }
        }
        await model.flushReadingNotes()
        try await model.openLocalPassage(preview)
        #expect(model.selectedPaperID == target && model.visiblePage == 1 && model.pdfNoteEditor?.id == memory.id)
    }

    @Test @MainActor func documentSummaryFollowsTheHTMLPaperOutsideItsAnnotationLayer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try ReaderModel(root: directory)
        await model.load()
        let block = TextBlock(sourcePage: 0, text: "A paired comparison holds the budget fixed.")
        var paper = Paper(
            title: "Budget", digest: "budget", originalPath: "unused.pdf", pageCount: 1,
            blocks: [block], warnings: [], canReflow: true)
        let html = try await HTMLReadingStore().append(
            [BilingualBlock(block: block, translation: "这组对照固定了预算。")], to: nil, paper: paper, root: directory)
        paper.htmlReading = html
        paper.translatedBlockCount = 1
        let version = try #require(html.readingNoteVersion(digest: paper.digest))
        let citation = LocalPassageCitation(
            paperID: paper.id, digest: paper.digest, contentVersion: version,
            anchors: [
                NoteAnchor(
                    key: block.id.uuidString, target: "source", text: block.text, start: 0, end: block.text.utf16.count)
            ],
            quote: block.text)
        let markdown = """
            # Budget comparison

            ## 怎样比较？

            复核 A \\* B 和 C &amp; D，记入末项。

            先检查两个实验的**计算预算**。

            \(citation.markdown(label: "核对原文"))

            > 现有对照支持哪种解释？

            1. 比较相同预算下的 $x^2$。
            2. 检查控制变量。

            - [x] 已核对数据
            - [ ] 补查分母
            - [ ] 确认表格

            | 条件 | 得分 |
            | --- | --- |
            | 等预算 | 42 |

            ```python
            average = hits / attempts
            ```

            跨行核对。\(String(repeating: "同样的分母与权重才允许我们直接比较总体均值。", count: 8))

            复核 A \\* B 和 C &amp; D，记入末项。
            """
        var summary = ReadingNote(paperID: paper.id, contentVersion: version, anchors: [], markdown: markdown)
        summary.placement = .documentEnd
        summary.citations = [citation]
        model.state.papers = [paper]
        model.state.readingNotes = [summary]
        model.select(paper.id)
        let coordinator = HTMLCoordinator(model: model)
        let web = coordinator.makeView()
        defer { coordinator.stop(web) }
        coordinator.update(web)
        try await noteWait {
            (try? await noteJS(
                web, "return document.querySelector('#reader + #reader-document-summary h1')?.textContent")) as? String
                == "Budget comparison"
        }
        #expect(
            try await noteJS(
                web,
                "return document.querySelectorAll('#reader > section').length===1 && !document.querySelector('.reader-note-card')"
            ) as? Bool == true)
        web.frame = CGRect(x: 0, y: 0, width: 700, height: 380)
        let verifyProse = """
            const note=document.querySelector('#reader-document-summary'),prose=note?.querySelector('.note-prose');
            return !!prose?.querySelector('h2') && !!prose.querySelector('blockquote p') && prose.querySelectorAll('ol li').length===2
                && !!prose.querySelector('math') && !!prose.querySelector('table td') && !!prose.querySelector('strong');
            """
        #expect(try await noteJS(web, verifyProse) as? Bool == true)
        #expect(
            try await noteJS(
                web,
                """
                const note=document.querySelector('#reader-document-summary .note-prose'),printed=document.querySelector('#reader section');
                const rect=note.getBoundingClientRect(),other=printed.getBoundingClientRect();
                return Math.abs(rect.left-other.left)<1 && Math.abs(rect.width-other.width)<1
                    && getComputedStyle(note).fontFamily===getComputedStyle(printed.querySelector('.translation')).fontFamily;
                """) as? Bool == true)
        for size in [nil, 19] as [Int?] {
            model.openReadingNote(summary)
            let standalone = StandaloneReadingNoteEditor(
                model: model, note: summary, summaryPDFFontSize: size
            ).makeCoordinator()
            let view = standalone.makeView()
            defer { standalone.stop() }
            view.frame = web.frame
            try await noteWait { (try? await noteJS(view, verifyProse)) as? Bool == true }
            #expect(
                try await noteJS(
                    view,
                    """
                    const p=document.querySelector('.note-prose');
                    return !p.closest('.reader-note-card') && parseFloat(getComputedStyle(p).fontSize)===size;
                    """, ["size": size ?? 17]) as? Bool == true)
            if size != nil {
                try await editSummaryByClick(in: view, model: model, note: summary, citation: citation)
                try await pasteAndUndoInSummary(in: view, model: model) {
                    standalone.updateCitationRequest(1, in: view)
                }
            }
            model.closeDocumentSummary()
        }
        let updated = try #require(model.currentDocumentSummary)
        coordinator.update(web)
        try await noteWait {
            (try? await noteJS(web, "return document.querySelector('#reader-document-summary p strong')?.textContent"))
                as? String == "计算单位预算"
        }
        try await editSummaryByClick(in: web, model: model, note: updated, citation: citation)
        #expect(model.presentedDocumentSummary == nil)
        #expect(model.currentDocumentSummary?.id == summary.id)
        model.deleteReadingNote(summary.id)
        coordinator.update(web)
        try await noteWait {
            (try? await noteJS(web, "return !document.querySelector('#reader-document-summary')")) as? Bool == true
        }
        await model.flushReadingNotes()
    }

    @MainActor private func editSummaryByClick(
        in web: WKWebView, model: ReaderModel, note: ReadingNote, citation: LocalPassageCitation
    ) async throws {
        _ = try await noteJS(
            web,
            """
            window.measureSummary = () => {
                const prose=document.querySelector('#reader-document-summary .note-prose');
                const bounds=r=>[r.x,r.y,r.width,r.height];
                const layout={scroll:[scrollX,scrollY],column:bounds(prose.getBoundingClientRect())};
                for (const selector of ['h1','h2','p','strong','a','blockquote','ul','ol','li','input','math','pre','code','table','th','td']) {
                    layout[selector]=[...prose.querySelectorAll(selector)].map(el=>{
                        const s=getComputedStyle(el);
                        return [bounds(el.getBoundingClientRect()),s.fontFamily,s.fontSize,s.fontWeight,s.lineHeight,s.color];
                    });
                }
                const wrapped=[...prose.children].find(el=>el.textContent.startsWith('跨行核对。'));
                const range=document.createRange();
                range.selectNodeContents(wrapped);
                layout.lineBoxes=[...range.getClientRects()].map(bounds);
                return layout;
            };
            window.changedSummaryLayout = previous => {
                const current=window.measureSummary();
                return Object.keys(previous).filter(key=>JSON.stringify(previous[key])!==JSON.stringify(current[key]));
            };
            """)
        try #require(try await noteJS(web, "return window.measureSummary().lineBoxes.length > 1") as? Bool == true)
        _ = try await noteJS(web, "document.querySelector('#reader-document-summary a[data-passage]').click()")
        try await noteWait {
            guard case .preview(let source, let target) = model.notePassageSheet else { return false }
            return source == note.id && target == citation.id
        }
        model.notePassageSheet = nil
        // A drag ends with a click. Keep its selection available for Copy.
        let selection = try await noteJS(
            web,
            """
            const prose=document.querySelector('#reader-document-summary .note-prose');
            const strong=prose.querySelector('p strong'), text=strong.firstChild;
            getSelection().setBaseAndExtent(text,0,text,2);
            strong.dispatchEvent(new MouseEvent('click',{bubbles:true,detail:1}));
            return getSelection().toString()==='计算' && !prose.hidden && strong.isConnected;
            """)
        try #require(selection as? Bool == true)
        // The first keystroke belongs exactly where the reader clicked, including inside Markdown formatting.
        let formatted = note.markdown.replacingOccurrences(of: "**计算", with: "**计算单位")
        try await insertAtSummaryCaret(in: web, model: model, selector: "p strong", after: "计算", expected: formatted)
        // Identical visible paragraphs include an escape and an entity that differ in length from their Markdown.
        // Only the last occurrence should change.
        let lastMatch = try #require(formatted.range(of: "记入末", options: .backwards))
        var lastParagraph = formatted
        lastParagraph.insert(contentsOf: "单位", at: lastMatch.upperBound)
        try await insertAtSummaryCaret(
            in: web, model: model, selector: ":scope > p:last-child", after: "记入末", expected: lastParagraph)
        #expect(model.currentDocumentSummary?.citations?.map(\.id) == [citation.id])
        // Inspecting a formula's source and leaving it untouched must restore its original typesetting.
        _ = try await noteJS(
            web,
            """
            const math=document.querySelector('#reader-document-summary math');
            window.formulaBeforeEditing=math.outerHTML;
            math.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));
            """)
        try await noteWait {
            (try? await noteJS(
                web, "return document.querySelector('.note-prose [data-summary-source]')?.textContent")) as? String
                == "$x^2$"
        }
        _ = try await noteJS(
            web,
            "document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}))"
        )
        try await noteWait {
            (try? await noteJS(
                web,
                "return document.querySelector('#reader-document-summary math')?.outerHTML===window.formulaBeforeEditing"
            )) as? Bool == true
        }
        #expect(model.currentDocumentSummary?.markdown == lastParagraph)
        for checked in [true, false] {
            _ = try await noteJS(web, "document.querySelectorAll('.note-prose li input[type=checkbox]')[1].click()")
            let expected =
                checked ? lastParagraph.replacingOccurrences(of: "[ ] 补查分母", with: "[x] 补查分母") : lastParagraph
            try await noteWait { model.currentDocumentSummary?.markdown == expected }
            try await noteWait {
                (try? await noteJS(
                    web,
                    "return [...document.querySelectorAll('.note-prose li input[type=checkbox]')].map(e=>e.checked)"
                )) as? [Bool] == [true, checked, false]
            }
        }
    }

    @MainActor private func insertAtSummaryCaret(
        in web: WKWebView, model: ReaderModel, selector: String, after prefix: String, expected: String
    ) async throws {
        _ = try await noteJS(
            web,
            """
            const target=document.querySelector('#reader-document-summary .note-prose').querySelector(selector);
            target.scrollIntoView({block:'center'});
            const text=target.firstChild, index=text.textContent.indexOf(prefix);
            if(index<0)throw Error('Missing target in rendered text');
            const offset=index+prefix.length,caret=document.createRange();
            caret.setStart(text,offset);caret.collapse(true);
            getSelection().setBaseAndExtent(text,offset,text,offset);
            const box=caret.getBoundingClientRect();
            window.layoutBeforeTyping=window.measureSummary();
            target.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,detail:1,
                clientX:box.left,clientY:box.top+box.height/2}));
            """, ["selector": selector, "prefix": prefix])
        try await noteWait {
            (try? await noteJS(
                web,
                "return document.activeElement.matches('#reader-document-summary .note-prose') && document.activeElement.isContentEditable"
            )) as? Bool == true
        }
        let differences = try await noteJS(web, "return window.changedSummaryLayout(window.layoutBeforeTyping)")
        #expect(try #require(differences as? [String]).isEmpty)
        try #require(try await noteJS(web, "return document.execCommand('insertText',false,'单位')") as? Bool == true)
        try await noteWait { model.currentDocumentSummary?.markdown == expected }
        _ = try await noteJS(
            web,
            """
            window.layoutBeforeFinish=window.measureSummary();
            document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{
                key:'Escape',code:'Escape',bubbles:true,cancelable:true}));
            """)
        try await noteWait {
            (try? await noteJS(
                web,
                "const p=document.querySelector('#reader-document-summary .note-prose'); return !p.isContentEditable && !!p.querySelector('strong')"
            ))
                as? Bool == true
        }
        let finishChanges = try await noteJS(web, "return window.changedSummaryLayout(window.layoutBeforeFinish)")
        #expect(try #require(finishChanges as? [String]).isEmpty)
    }

    @MainActor private func pasteAndUndoInSummary(
        in web: WKWebView, model: ReaderModel, openPicker: () -> Void
    ) async throws {
        let original = try #require(model.currentDocumentSummary?.markdown)
        let selected = (original as NSString).range(of: "复核", options: .backwards)
        _ = try await noteJS(
            web,
            """
            const p=document.querySelector('.note-prose > p:last-child'), text=p.firstChild;
            getSelection().setBaseAndExtent(text,0,text,2);
            """)
        openPicker()
        try await noteWait {
            if case .picker = model.notePassageSheet { return true }
            return false
        }
        guard case .picker(let draft) = model.notePassageSheet else { return }
        #expect(draft.markdown == original)
        #expect(draft.range == selected)
        model.notePassageSheet = nil

        let pasted = "\n\n## 新的复核问题"
        _ = try await noteJS(
            web,
            """
            const note=document.querySelector('.note-prose'), text=note.lastElementChild.lastChild;
            getSelection().setBaseAndExtent(text,text.length,text,text.length);
            const clipboard=new DataTransfer();
            clipboard.setData('text/plain',markdown);
            note.dispatchEvent(new ClipboardEvent('paste',{clipboardData:clipboard,bubbles:true,cancelable:true}));
            """, ["markdown": pasted])
        try await noteWait { model.currentDocumentSummary?.markdown == original + pasted }
        try await noteWait {
            (try? await noteJS(web, "return document.querySelector('.note-prose > h2:last-child')?.textContent"))
                as? String == "新的复核问题"
        }
        let staleInsertion = try await noteJS(
            web,
            "return window.summaryEditor.editor.insertPassage(original,from,to,'过期引用')",
            ["original": original, "from": draft.range.location, "to": NSMaxRange(draft.range)])
        #expect(staleInsertion as? Bool == false)
        _ = try await noteJS(
            web,
            """
            document.activeElement.dispatchEvent(new KeyboardEvent('keydown',{
                key:'z',code:'KeyZ',metaKey:true,bubbles:true,cancelable:true}));
            """)
        try await noteWait { model.currentDocumentSummary?.markdown == original }
        try await noteWait {
            (try? await noteJS(
                web,
                """
                const note=document.querySelector('.note-prose');
                return !note.querySelector('h2:last-child') && !!note.querySelector('table td') && !!note.querySelector('math');
                """)) as? Bool == true
        }
    }

    @Test @MainActor func sourceReflowMarkOpensOneNoteAcrossPublishedBlocks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try ReaderModel(root: root)
        await model.load()
        let blocks = ["Study A, repeated twice.", "Study B — repeated twice."].map {
            TextBlock(sourcePage: 0, text: $0)
        }
        var paper = Paper(
            title: "Inline fixture", digest: "fixture", originalPath: "unused.pdf", pageCount: 1,
            blocks: blocks, warnings: [], canReflow: true)
        paper.htmlReading = try await HTMLReadingStore().append(
            blocks.map { BilingualBlock(block: $0, translation: "译文。") }, to: nil, paper: paper, root: root)
        paper.translatedBlockCount = blocks.count
        model.state.papers = [paper]
        model.select(paper.id)
        let parts = zip(model.pageKeys, blocks).map {
            HTMLTextSelection(pageKey: $0.0, text: $0.1.text, start: 0, end: $0.1.text.utf16.count)
        }
        model.captureHTMLSelection(parts)
        model.performHTMLAnnotation(["color": "blue", "style": "underline", "legacy": []])
        try #require(
            model.currentHighlights.count == 2 && Set(model.currentHighlights.compactMap(\.strokeID)).count == 1)
        let coordinator = HTMLCoordinator(model: model)
        let web = coordinator.makeView()
        defer { coordinator.stop(web) }
        web.frame = CGRect(x: 0, y: 0, width: 800, height: 640)
        coordinator.update(web)
        try await noteWait {
            (try? await noteJS(web, "return window.paperSelection?.projectedMarks().length===2")) as? Bool == true
        }
        func click(_ key: String) async throws {
            _ = try await noteJS(
                web,
                """
                const p=document.getElementById('block-'+key).querySelector('p');
                const r=document.createRange();r.setStart(p.firstChild,1);r.setEnd(p.firstChild,2);
                const b=r.getClientRects()[0],pos={bubbles:true,clientX:b.left+1,clientY:b.top+1};
                p.dispatchEvent(new PointerEvent('pointerdown',pos));p.dispatchEvent(new MouseEvent('click',{...pos,detail:1}));
                """, ["key": key])
        }
        try await click(parts[1].pageKey)
        try await noteWait {
            (try? await noteJS(web, "return !!document.querySelector('.editing-live .note-editor')")) as? Bool == true
        }
        _ = try await noteJS(
            web,
            "const e=document.querySelector('.editing-live .note-editor');e.value='跨段笔记';e.dispatchEvent(new Event('input',{bubbles:true}));"
        )
        try await noteWait { model.currentReadingNotes.first?.markdown == "跨段笔记" }
        let saved = try #require(model.currentReadingNotes.first)
        #expect(saved.anchors.map(\.text) == blocks.map(\.text))
        _ = try await noteJS(web, "paperNotes.finish()")
        coordinator.update(web)
        try await click(parts[0].pageKey)
        try await noteWait {
            (try? await noteJS(
                web,
                "return document.querySelector('.editing-live')?.dataset.noteId===id && document.querySelector('.editing-live .note-editor')?.value==='跨段笔记'",
                ["id": saved.id.uuidString])) as? Bool == true
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func activeNoteSyntaxStaysEditableThroughLiveCompilation(summary: Bool) async throws {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(
            .init(
                source: HTMLNativeNoteEditorScript.source, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                in: .defaultClient))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 360), configuration: config)
        web.loadHTMLString("<main class='note-prose'></main>", baseURL: nil)
        try await noteWait { (try? await noteJS(web, "return !!window.PaperNoteEditor")) as? Bool == true }
        let renderer = NoteMarkdownRenderer()
        _ = try await noteJS(
            web,
            """
            window.host=document.querySelector('main'); window.saved='';
            if(summary){
                window.edit=PaperNoteEditor.attachSummary(host,text=>{saved=text},()=>{});
                edit.update('', ''); edit.editForCitation();
            }else{
                window.edit=PaperNoteEditor.create(host,'',text=>{saved=text},()=>{}); edit.focus();
            }
            """, ["summary": summary])
        func type(_ value: String) async throws {
            _ = try await noteJS(
                web,
                """
                for(const c of characters){
                    if(summary)document.execCommand('insertText',false,c);
                    else edit.view.dispatch(edit.view.state.replaceSelection(c));
                }
                """, ["characters": value, "summary": summary])
        }
        func compile(_ expected: String) async throws {
            #expect(try await noteJS(web, "return saved") as? String == expected)
            let html = try await renderer.renderReadingNote(expected, passageIDs: [], trackSourceRanges: summary)
            _ = try await noteJS(
                web, "if(summary)edit.update(saved,html);else edit.preview(saved,html);",
                ["summary": summary, "html": html])
        }
        try await type("#")
        try await compile("#")
        #expect(try await noteJS(web, "return host.textContent.includes('#')") as? Bool == true)
        try await type(" Heading")
        try await compile("# Heading")
        #expect(try await noteJS(web, "return host.textContent.includes('# Heading')") as? Bool == true)
        if summary {
            _ = try await noteJS(web, "edit.finish()")
            #expect(try await noteJS(web, "return host.querySelector('h1')?.textContent") as? String == "Heading")
            _ = try await noteJS(web, "edit.update('', '<p></p>');edit.editForCitation();")
        } else {
            _ = try await noteJS(
                web, "edit.view.dispatch(edit.view.state.replaceSelection('\\n'));return true")
            #expect(try await noteJS(web, "return !host.textContent.includes('#')") as? Bool == true)
            _ = try await noteJS(web, "edit.value='';edit.setSelectionRange(0,0);")
        }
        try await type(#"\("#)
        try await compile(#"\("#)
        #expect(try await noteJS(web, #"return host.textContent.includes('\\(')"#) as? Bool == true)
        let formula = #"\(x_1+\beta\)"#
        try await type(#"x_1+\beta\)"#)
        try await compile(formula)
        #expect(
            try await noteJS(web, "return host.textContent.includes(formula)", ["formula": formula]) as? Bool == true)
        try await type("!")
        try await compile(formula + "!")
        #expect(
            try await noteJS(web, "return host.querySelector('math')?.getAttribute('alttext')") as? String
                == #"x_1+\beta"#)
        if !summary {
            let source = #"`$ignored` $a$ and \(b\) and \[c\] and $$d$$."#
            _ = try await noteJS(
                web, "edit.value=source;edit.setSelectionRange(source.length,source.length)", ["source": source])
            let html = try await renderer.renderReadingNote(source, passageIDs: [])
            _ = try await noteJS(web, "edit.preview(source,html)", ["source": source, "html": html])
            #expect(
                try await noteJS(web, "return [...host.querySelectorAll('math')].map(m=>m.getAttribute('alttext'))")
                    as? [String] == ["a", "b", "c", "d"])
        }
        _ = try await noteJS(web, "edit.destroy()")
    }

    @MainActor private func noteJS(_ web: WKWebView, _ source: String, _ arguments: [String: Any] = [:]) async throws
        -> Any?
    {
        try await web.callAsyncJavaScript(source, arguments: arguments, in: nil, contentWorld: .defaultClient)
    }
    @MainActor private func noteWait(line: Int = #line, _ condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Note card condition not satisfied at caller line \(line)")
    }
#endif
