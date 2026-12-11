import PaperReaderKit

extension PDFSentenceTextCanvas {
    static let document = WebCanvasSupport.htmlDocument(
        viewport: "width=device-width,initial-scale=1,viewport-fit=cover",
        csp: "default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'",
        style: """
            :root{color-scheme:light dark;--paper:#fffdf8;--ink:#292822;--en:#504d46;--active:#f2dfd2;--focus:#9f503a;--pdf-note-yellow:#eacb6d5c;--pdf-note-red:#f5aaa67d;--pdf-note-blue:#b5d5f884;--pdf-note-green:#b7db9e80;--pdf-note-purple:#cbb7ed80}
            @media(prefers-color-scheme:dark){:root{--paper:#2c2b26;--ink:#f0eee7;--en:#c9c4b9;--active:#594038;--focus:#e8a086}}
            *{box-sizing:border-box}body{margin:0;background:var(--paper);color:var(--ink);font:var(--zh-size,16px)/1.7 \(ReadingPageTypography.pdfChinese)}
            main{position:relative;z-index:1;max-width:45rem;margin:auto;padding:19px clamp(18px,4vw,38px) 60px;overflow-wrap:anywhere}
            p{margin:0 0 1em}.en{display:none}.paragraph main{\(ReadingPageTypography.pdfColumn)}.paragraph main>*+*{margin-top:1.7em}
            figure{margin:0}.paragraph figure+section{margin-top:.8em}
            figure button{display:block;max-width:100%;padding:0;border:0;background:none;color:var(--focus);cursor:pointer;font:inherit}
            figure button:focus-visible{outline:2px solid var(--focus);outline-offset:3px}
            figure img{display:block;max-width:100%;height:auto;margin:auto}
            figure button:has(img){width:100%;cursor:zoom-in}figure button:not(:has(img)){font-size:.9em;text-decoration:underline;text-underline-offset:.2em}
            .paragraph p{margin:0}.paragraph p[lang="en"]{font:1.06em/1.55 Georgia,"Times New Roman",serif;color:var(--en)}
            .paragraph .en{display:inline}.paragraph p[lang="zh-Hans"]{margin-top:.45em;line-height:1.8}
            .source-text{color:var(--en);line-height:1.6}.source-text h3{color:var(--ink);font:600 1.12em/1.4 Georgia,serif;margin:0 0 .65em}
            .source-text.byline{font:.92em/1.6 -apple-system,sans-serif}.source-text.byline p{white-space:pre-line}.source-text.byline p+p{margin-top:.25em}
            .source-text.author-cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,15rem),1fr));gap:.9em 1.6em;align-items:start}
            .source-text.author-cards p+p{margin:0}.author-cards p::first-line{color:var(--ink);font-weight:600}
            .source-text.prose{font:1.06em/1.55 Georgia,"Times New Roman",serif}.source-text.references{font:1em/1.55 Georgia,serif}
            .source-text.references p{margin:0 0 .65em;padding-inline-start:1.3em;text-indent:-1.3em}
            [data-selecting="zh"] .source-line,[data-selecting="zh"] .en,[data-selecting="en"] .zh{-webkit-user-select:none;user-select:none}
            .pending{color:var(--en);font:.8em/1.6 -apple-system,sans-serif;margin-inline:.2em;-webkit-user-select:none;user-select:none}
            .paragraph.continuous main{padding-top:0}.continuous main>.source-page{display:flow-root;margin:0;overflow-anchor:none}
            .page-body>*+*{margin-top:1.7em}.untranslated .page-body section>p[lang="zh-Hans"]{display:none}
            .page-marker{display:flex;align-items:center;gap:.8em;margin:2.4em 0 1.4em;color:var(--en);font:500 .75em/1.5 -apple-system,sans-serif}
            .page-marker:after{content:"";height:1px;background:currentColor;opacity:.2;flex:1}
            ::highlight(pdf-reading-notes){background-color:var(--pdf-note-yellow);text-decoration:underline #ab7752}
            \(AnnotationColor.allCases.map { "::highlight(pdf-\($0.rawValue)-highlight){background-color:\($0.hex);color:#292e2e}::highlight(pdf-\($0.rawValue)-underline){text-decoration:underline \($0.hex) 2px}" }.joined(separator: "\n"))
            ::highlight(pdf-notes-red){background-color:var(--pdf-note-red);text-decoration:underline #d4807a}
            ::highlight(pdf-notes-blue){background-color:var(--pdf-note-blue);text-decoration:underline #7ca3d0}
            ::highlight(pdf-notes-green){background-color:var(--pdf-note-green);text-decoration:underline #7ca663}
            ::highlight(pdf-notes-purple){background-color:var(--pdf-note-purple);text-decoration:underline #9880b6}
            .sentence-note{display:inline-flex;vertical-align:super;align-items:center;justify-content:center;border:0;color:var(--accent,#a55537);background:transparent;font:13px system-ui;cursor:pointer;padding:0 .2em}
            .sentence-note::before{content:'✎'}
            .page-note,.page-loading{color:var(--en);font:.82em/1.65 -apple-system,sans-serif}.page-body>.page-note{margin:0 0 1.2em}
            .reading-table{width:max-content;min-width:100%;max-width:max(100%,calc(100vw - 2.5rem));margin-inline-start:50%;transform:translateX(-50%)}
            .table-scroll{max-width:100%;overflow-x:auto;overscroll-behavior-x:contain}.table-scroll:focus-visible{outline:2px solid var(--focus);outline-offset:2px}
            .table-tools{display:flex;align-items:center;gap:.4em;padding-bottom:.3rem;min-height:2.2rem}
            .reading-table .table-tools button{min-height:28px;padding:.15rem .35rem;border-radius:.3rem;text-decoration:none;color:var(--en);font:500 .8rem/1.3 -apple-system,sans-serif}
            .table-tools .table-title{margin-inline-end:auto}.table-tools button:hover{background:var(--active)}
            .table-tools .table-step{min-width:28px;font-size:1.1rem}.table-tools button:disabled{opacity:.36;cursor:default}.table-tools button[hidden]{display:none}
            @media(pointer:coarse){.table-tools button{min-width:44px;min-height:44px!important}}
            .reading-table table{width:100%;border-collapse:collapse;text-align:start;font-size:.93em;line-height:1.45;font-variant-numeric:tabular-nums}
            .reading-table :is(caption,figcaption){text-align:start;padding-bottom:.5rem}.reading-table :is(caption,figcaption) button{color:var(--en);font-size:.9em;text-decoration:none}
            .reading-table :is(th,td){padding:.44em .7em;text-align:start;vertical-align:top;overflow-wrap:normal}
            .reading-table thead{border-block:1px solid var(--en)}.reading-table tbody tr{border-bottom:1px solid color-mix(in srgb,var(--en) 22%,transparent)}.reading-table tbody tr:last-child{border-bottom:1px solid var(--en)}
            .source-table{position:relative;container-type:inline-size;width:100%}.source-table>img{width:100%;pointer-events:none;-webkit-user-select:none;user-select:none}
            .source-table table{position:absolute;inset:0;display:block;height:100%}.source-table :is(thead,tbody,tr){display:block;border:none!important}
            .source-table :is(th,td){position:absolute;box-sizing:border-box;display:block;overflow:hidden;padding:0;white-space:nowrap;cursor:text;color:transparent;font-family:Georgia,serif;font-weight:normal;line-height:1}
            .source-table :is(th,td)>span{display:inline-block;transform-origin:left center}
            .page-supplement summary{width:fit-content;color:var(--en);font-size:.85em;cursor:pointer}.page-supplement[open] summary{margin-bottom:.6em}
            .page-source{border:0;background:none;color:var(--focus);padding:0;cursor:pointer;font:inherit;text-decoration:underline;text-underline-offset:.2em}
            ::selection{background:rgba(160,125,89,.30)}
            html.reading-range::selection,html.reading-range body::selection,html.reading-range main::selection,html.reading-range main ::selection{background:transparent;color:inherit}
            #pdf-text-selection{position:absolute;inset:0 auto auto 0;width:0;height:0;pointer-events:none}
            """,
        body: #"<main id="reader" aria-label="本页段落译文"></main>"#)

    static let script = #"""
        (()=>{
          const main=document.querySelector('main'),pairs=new Map();
          let figures=[],lastSelection='[[],[]]',paragraphMode=false,inlineNoteRanges=new WeakMap(),flow=null,lifted=[];
          const el=(tag,cls)=>{const e=document.createElement(tag);if(cls)e.className=cls;return e;};
          const post=event=>{if(flow){event.paper=flow.paper;event.revision=flow.revision;}window.webkit.messageHandlers.sentence.postMessage(event);};
          const send=(action,id)=>post({action,id});
          const sideOf=node=>node?.closest('.en,.source-line')?'en':'zh';
          window.addEventListener('scroll',scheduleViewport,{passive:true});

          // Semantic & source-crop tables
          function setCellRuns(cell,runs){
            if(!runs?.length)return;cell.dataset.plain=cell.textContent;cell.replaceChildren();
            for(const run of runs){
              let text=document.createTextNode(run.text);const tags=[];
              if(run.baseline==='superscript')tags.push('sup');if(run.baseline==='subscript')tags.push('sub');
              if(run.bold)tags.push('strong');if(run.italic)tags.push('em');
              for(const tag of tags){const w=el(tag);w.append(text);text=w;}
              cell.append(text);
            }
          }
          function makeTable(data,label){
            const table=el('table');table.setAttribute('aria-label',label);table.lang='en';
            const grouped=data.headerRows?.length,headers=grouped?data.headerRows:[data.header.map((text,column)=>({text,column}))];
            if(grouped)for(const t of headers[0]){const g=el('colgroup');g.span=t.columnSpan;table.append(g);}
            const head=table.createTHead();
            for(const titles of headers){
              const row=head.insertRow();
              for(const t of titles){
                const c=el('th');c.colSpan=t.columnSpan||1;c.rowSpan=t.rowSpan||1;
                c.scope=c.colSpan>1?'colgroup':'col';c.dataset.column=t.column;c.textContent=t.text;setCellRuns(c,t.runs);row.append(c);
              }
            }
            const body=table.createTBody();
            for(const values of data.rows){const row=body.insertRow();for(const v of values)row.insertCell().textContent=v;}
            for(const s of data.styledCells){if(grouped&&s.row===0)continue;const row=s.row===0?head.rows[0]:body.rows[s.row-1];if(row?.cells[s.column])setCellRuns(row.cells[s.column],s.runs);}
            return table;
          }
          function makeSourceTable(table,item){
            const source=el('div','source-table'),image=el('img');source.style.minWidth=(item.sourceWidth/10)+'em';
            image.alt='';image.draggable=false;image.width=item.width;image.height=item.height;
            const measure=el('canvas').getContext('2d');measure.font='100px Georgia';
            for(const [r,row] of Array.from(table.rows).entries()){
              for(const [c,cell] of Array.from(row.cells).entries()){
                const [left,top,width,height]=item.table.cellBounds[r][c],text=el('span');
                text.textContent=cell.textContent;cell.replaceChildren(text);
                const hW=height*item.height/item.width;
                Object.assign(cell.style,{left:(left*100)+'%',top:(top*100)+'%',width:(width*100)+'%',height:(height*100)+'%',fontSize:(hW*100)+'cqw'});
                const measured=measure.measureText(text.textContent).width;if(measured>0)text.style.transform='scaleX('+(100*width/(hW*measured))+')';
              }
            }
            image.addEventListener('error',()=>{
              for(const cell of table.querySelectorAll('th,td')){cell.removeAttribute('style');cell.firstChild.style.removeProperty('transform');cell.textContent=cell.dataset.plain??cell.textContent;}
              source.replaceWith(table);
            },{once:true});
            image.src='data:image/png;base64,'+item.png;source.append(image,table);return source;
          }
          function showReadingTable(figure,item,title){
            const table=makeTable(item.table,item.label),tools=el('figcaption','table-tools'),scroller=el('div','table-scroll');
            title.textContent=item.label;title.className='table-title';tools.append(title);
            for(const [step,label,mark] of [[-1,'向左查看列','‹'],[1,'向右查看列','›']]){
              const a=el('button','table-step');a.type='button';a.dataset.step=step;a.hidden=true;a.title=label;a.setAttribute('aria-label',label);a.textContent=mark;
              a.addEventListener('click',()=>scroller.scrollBy({left:step*scroller.clientWidth*.75,behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'instant':'smooth'}));
              tools.append(a);
            }
            const copy=el('button');copy.type='button';copy.textContent='复制表格';copy.dataset.copyTable=item.id;
            copy.setAttribute('aria-live','polite');copy.title='复制整张表，保留行列';copy.addEventListener('click',()=>send('copyTable',item.id));
            tools.append(copy);scroller.append(item.table.cellBounds&&item.png?makeSourceTable(table,item):table);
            figure.append(tools,scroller);scroller.addEventListener('scroll',()=>updateTableWidth(scroller),{passive:true});
          }
          function tableCopied(id,copied){
            const b=main.querySelector('[data-copy-table="'+CSS.escape(id)+'"]');if(!b)return;
            b.textContent=copied?'已复制':'复制失败';clearTimeout(b.resetLabel);b.resetLabel=setTimeout(()=>{b.textContent='复制表格';},1800);
          }
          function updateTableWidth(scroller){
            const limit=scroller.scrollWidth-scroller.clientWidth,wide=limit>2;
            for(const a of scroller.previousElementSibling.querySelectorAll('.table-step')){
              a.hidden=!wide;a.setAttribute('aria-hidden',String(!wide));
              a.disabled=Number(a.dataset.step)<0?scroller.scrollLeft<1:scroller.scrollLeft>=limit-1;
            }
            if(wide){scroller.tabIndex=0;scroller.setAttribute('role','region');scroller.setAttribute('aria-label',scroller.querySelector('table').getAttribute('aria-label')+'，横向滚动');}
            else{scroller.removeAttribute('tabindex');scroller.removeAttribute('role');scroller.removeAttribute('aria-label');}
          }
          const updateTableWidths=()=>{for(const s of main.querySelectorAll('.table-scroll'))updateTableWidth(s);};
          new ResizeObserver(updateTableWidths).observe(main);
          function copyTableCells(range){
            const common=range.commonAncestorContainer,element=common.nodeType===Node.TEXT_NODE?common.parentElement:common,table=element.closest?.('.reading-table table');
            if(!table)return null;
            const lines=[];let first=Infinity,last=-1;
            for(const row of table.rows){
              const fields=[];
              for(const cell of row.cells){
                if(!range.intersectsNode(cell))continue;
                const part=clipRange(range,cell).toString();if(!part&&cell.textContent)continue;
                const col=Number(cell.dataset.column??cell.cellIndex),complete=part===cell.textContent;
                first=Math.min(first,col);last=Math.max(last,col+(complete?cell.colSpan-1:0));
                fields[col]=complete?(cell.dataset.plain??part):part;
              }
              if(fields.length)lines.push(fields);
            }
            return lines.length?lines.map(f=>Array.from({length:last-first+1},(_,i)=>{const v=f[first+i]??'';return /["\t\r\n]/.test(v)?'"'+v.replaceAll('"','""')+'"':v;}).join('\t')).join('\n'):null;
          }

          \#(HTMLSelectionScript.rangeClip)
          \#(HTMLSelectionScript.textInk)
          \#(HTMLSelectionScript.textFragments)
          const selectionInk=el('div');selectionInk.id='pdf-text-selection';selectionInk.setAttribute('aria-hidden','true');document.body.append(selectionInk);
          function selectedPieces(){
            const selection=getSelection();if(!selection.rangeCount||selection.isCollapsed)return [];
            const anchor=selection.anchorNode,start=anchor.nodeType===Node.TEXT_NODE?anchor.parentElement:anchor;if(!main.contains(start))return [];
            const anchorText=start.closest('.en,.zh,.source-line'),language=anchorText?sideOf(anchorText):main.dataset.selecting||sideOf(start);
            const range=selection.getRangeAt(0),pieces=[],selector=language==='en'?'.en,.source-line':'.zh';
            for(const text of main.querySelectorAll(selector)){
              const node=text.firstChild;if(node?.nodeType!==Node.TEXT_NODE||!range.intersectsNode(node))continue;
              const clipped=clipRange(range,node);
              if(!clipped.collapsed)pieces.push({id:text.dataset.sentence,group:text.dataset.sourceGroup,range:clipped,language});
            }
            return pieces;
          }
          function paintSelection(pieces){
            document.documentElement.classList.toggle('reading-range',pieces.length>0);
            const pixels=document.createDocumentFragment();
            for(const range of excludingRanges(pieces.map(p=>p.range),lifted))appendTextInk(pixels,range,'rgba(160,125,89,.30)');
            selectionInk.replaceChildren(pixels);
          }
          const refreshSelectionInk=()=>{if(offeredBounds.length)paintSelection(offeredBounds.map(range=>({range})));};

          // Selection menu & shared note-card bridge
          \#(HTMLAnnotationMenuScript.install)
          \#(HTMLAnnotationMenuScript.appearance)
          let offeredParts=[],offeredBounds=[],projectedInk=[];
          function annotationParts(pieces){
            if(!pieces.length||pieces.some(p=>!pairs.get(p.id)?.anchorable))return [];
            const range=getSelection().getRangeAt(0);
            for(const block of main.querySelectorAll('figure,.source-text'))if(range.intersectsNode(block))return [];
            return pieces.map(p=>({id:p.id,language:p.language,start:p.range.startOffset,end:p.range.endOffset,text:p.range.toString()})).filter(p=>p.text.trim());
          }
          function rememberSelection(parts,pieces){offeredParts=parts;offeredBounds=pieces.map(p=>p.range.cloneRange());}
          function selectionBounds(){
            const visible=offeredBounds.flatMap(r=>[...r.getClientRects()]).filter(r=>r.width&&r.height&&r.right>0&&r.left<innerWidth&&r.bottom>0&&r.top<innerHeight);
            const s=getSelection(),r=s.rangeCount&&s.getRangeAt(0);
            return r&&r.startContainer===s.focusNode&&r.startOffset===s.focusOffset?visible.reverse():visible;
          }
          function act(tool,options={}){if(offeredParts.length)post({action:'annotate',tool,pieces:offeredParts,...options});}
          const tools=installAnnotationMenu({
            appearance:()=>annotationAppearance(offeredParts.map(p=>({key:p.id,target:p.language,range:[p.start,p.end]})),projectedInk),
            bounds:selectionBounds,hasSelection:()=>offeredParts.length>0,editing:()=>window.paperNotes?.editing(),
            apply:(color,style,remove)=>act('mark',{color,style,remove}),addNote:()=>{act('note');tools.hide();},addBookmark:()=>act('bookmark')
          });
          window.paperAnnotationMenu=tools;
          const highlightColors=Object.fromEntries(Object.entries(\#(HTMLAnnotationMenuScript.colors)).map(([name,[,hex]])=>[name,hex]));
          function rangesFor(anchor){
            const lang=anchor.target==='translation'?'zh':anchor.target==='source'?'en':null,span=pairs.get(anchor.key)?.[lang],node=span?.firstChild;
            if(!span?.isConnected||node?.nodeType!==Node.TEXT_NODE||anchor.start<0||anchor.end<=anchor.start||anchor.end>node.length||node.substringData(anchor.start,anchor.end-anchor.start)!==anchor.text)return [];
            const r=document.createRange();r.setStart(node,anchor.start);r.setEnd(node,anchor.end);return [r];
          }
          function overlappingInk(ranges,visit){
            for(const cut of ranges)for(const entry of inlineNoteRanges.get(cut.startContainer.parentElement)||[]){
              if(entry.shared)continue;
              const {range}=entry,start=Math.max(cut.startOffset,range.startOffset),end=Math.min(cut.endOffset,range.endOffset);
              if(start<end)visit(entry,start,end);
            }
          }
          function clippedRange(range,start,end){const p=range.cloneRange();p.setStart(range.startContainer,start);p.setEnd(range.endContainer,end);return p;}
          window.paperSelection={
            rangesFor,lineRanges,sectionKey:a=>pairs.get(a.key)?.sectionKey,beginNote:()=>act('note'),projectedMarks:()=>[],
            restore(anchors){
              const parts=[],pieces=[];
              for(const a of anchors){const [r]=rangesFor(a);if(!r)continue;parts.push({id:a.key,language:a.target==='translation'?'zh':'en',start:a.start,end:a.end,text:a.text});pieces.push({range:r});}
              rememberSelection(parts,pieces);paintSelection(pieces);
            },
            clear(){getSelection().removeAllRanges();rememberSelection([],[]);paintSelection([]);tools.hide();lastSelection='[[],[]]';post({action:'selection',ids:[],pieces:[]});},
            editingChanged(id,open){window.webkit.messageHandlers.reader.postMessage({kind:open?'noteEdit':'noteClose',id,paperID:document.body.dataset.paperId});},
            liftPaint(ranges){
              const paints=[];
              overlappingInk(ranges,(e,s,end)=>paints.push({range:clippedRange(e.range,s,end),color:e.color,kind:e.kind}));
              for(const cut of ranges)for(const r of offeredBounds)if(r.startContainer===cut.startContainer){
                const s=Math.max(cut.startOffset,r.startOffset),e=Math.min(cut.endOffset,r.endOffset);
                if(s<e)paints.push({range:clippedRange(r,s,e),color:'rgba(160,125,89,.30)',kind:'highlight',selected:true});
              }
              return paints;
            },
            liftRanges(ranges){
              const changed=new Set();overlappingInk([...lifted,...ranges],e=>changed.add(e));lifted=ranges;
              for(const e of changed){const g=CSS.highlights?.get(e.name);if(!g)continue;for(const f of e.fragments)g.delete(f);e.fragments=excludingRanges([e.range],lifted);for(const f of e.fragments)g.add(f);}
              refreshSelectionInk();
            }
          };

          new ResizeObserver(refreshSelectionInk).observe(main);document.fonts?.addEventListener('loadingdone',refreshSelectionInk);
          main.addEventListener('pointerdown',ev=>{const t=ev.target.closest('.en,.zh,.source-line');if(t)main.dataset.selecting=sideOf(t);else delete main.dataset.selecting;});
          document.addEventListener('selectionchange',()=>{
            if(window.paperNotes?.preservingSelection()||(getSelection().isCollapsed&&tools.preservingSelection()))return;
            const pieces=selectedPieces();paintSelection(pieces);
            const ids=pieces.map(p=>p.id).filter(Boolean),parts=annotationParts(pieces),sig=JSON.stringify([ids,parts]);
            if(sig!==lastSelection){lastSelection=sig;rememberSelection(parts,pieces);post({action:'selection',ids,pieces:parts});tools.selectionChanged();}
          });
          document.addEventListener('copy',ev=>{
            const sel=getSelection();
            if(ev.clipboardData&&sel.rangeCount&&!sel.isCollapsed){const cells=copyTableCells(sel.getRangeAt(0));if(cells!==null){ev.clipboardData.setData('text/plain',cells);ev.preventDefault();return;}}
            const pieces=selectedPieces();if(!pieces.length||!ev.clipboardData)return;
            let plain='',paragraph;
            for(const p of pieces){const next=p.group??pairs.get(p.id).group;if(paragraph&&paragraph!==next)plain+='\n\n';else if(plain&&p.language==='en')plain+=' ';plain+=p.range.toString();paragraph=next;}
            ev.clipboardData.setData('text/plain',plain);ev.preventDefault();
          });
          main.addEventListener('click',e=>{
            const note=e.target.closest('[data-reading-note]');if(note){send('note',note.dataset.readingNote);return;}
            if(e.detail===1&&getSelection().isCollapsed){
              const hit=inlineNoteRanges.get(e.target.closest('.en,.zh'))?.find(({range})=>[...range.getClientRects()].some(r=>r.left<=e.clientX&&e.clientX<=r.right&&r.top<=e.clientY&&e.clientY<=r.bottom));
              if(hit){if(hit.shared)window.paperNotes.open(hit.id,true,false);else send(hit.action,hit.id);return;}
            }
            const source=e.target.closest('[data-original]');if(source){post({action:'original',page:Number(source.dataset.original)});return;}
            const figure=e.target.closest('[data-illustration]');
            if(figure&&(e.detail===0||getSelection().isCollapsed)){
              const image=figure.dataset.preview&&figure.querySelector('img');
              if(image?.naturalWidth){const id=figure.dataset.illustration;window.paperImagePreview.open(image,{title:figure.dataset.preview,details:true,opener:figure,actionLabel:'查看原页',onAction:()=>send('illustration',id)});return;}
              send('illustration',figure.dataset.illustration);
            }
          });

          function setChildren(parent,nodes){
            const keep=new Set(nodes);for(const c of [...parent.childNodes])if(!keep.has(c))c.remove();
            for(const [i,node] of nodes.entries())if(parent.childNodes[i]!==node)parent.insertBefore(node,parent.childNodes[i]||null);
          }
          function makePair(id){
            const span=name=>{const n=el('span',name);n.dataset.sentence=id;return n;};
            const groupSpan=span('pair'),en=span('en'),zh=span('zh'),pending=el('span','pending');
            groupSpan.id=id;en.lang='en';zh.lang='zh-Hans';pending.textContent='待译';
            return {groupSpan,en,zh,pending,space:document.createTextNode(' ')};
          }
          function makeGroup(id){
            const g=el(paragraphMode?'section':'p');g.dataset.group=id;g.dataset.key=id;
            if(paragraphMode)for(const lang of ['en','zh-Hans']){const p=el('p');p.lang=lang;g.append(p);}
            return g;
          }
          function makeFigure(item){
            if(item.originalKind){
              const node=el('section','source-text '+item.originalKind);
              if(item.originalKind==='byline'&&item.paragraphs.length>1&&item.paragraphs.every(p=>p.includes('\n')))node.classList.add('author-cards');
              node.lang='en';node.setAttribute('aria-label',item.label||'参考文献续页');
              if(item.originalKind==='references'&&item.label){const h=el('h3','source-line');h.textContent=item.label;h.dataset.sourceGroup=item.id+'-title';node.append(h);}
              for(const [i,v] of item.paragraphs.entries()){const p=el('p','source-line');p.textContent=v;p.dataset.sourceGroup=item.id+'-'+i;node.append(p);}
              return {id:item.id,before:item.before,node};
            }
            const node=el('figure'),button=el('button');button.type='button';button.dataset.illustration=item.id;
            const action=item.presentation==='originalPage'||item.presentation==='supplement'?'打开原 PDF':'在原页查看'+item.label;
            button.setAttribute('aria-label',action);
            if(item.table){try{node.className='reading-table';showReadingTable(node,item,button);return {id:item.id,before:item.before,node};}catch{node.className='';node.replaceChildren();button.replaceChildren();}}
            if(item.png){
              const image=el('img');image.alt=item.label;image.draggable=false;
              if(item.width>0&&item.height>0){image.width=item.width;image.height=item.height;}
              const previewLabel='放大'+item.label;button.dataset.preview=item.label;button.setAttribute('aria-label',previewLabel);
              image.addEventListener('error',()=>{delete button.dataset.preview;button.textContent=action;button.setAttribute('aria-label',action);button.title=action;},{once:true});
              if(item.sourceWidth)image.style.width=(item.sourceWidth/10)+'em';
              image.src='data:image/png;base64,'+item.png;button.append(image);button.title=previewLabel;
            }else button.textContent=action;
            if(item.presentation==='supplement'){const d=el('details','page-supplement'),s=el('summary');s.textContent=item.label;d.append(s,button);node.append(d);}
            else node.append(button);
            return {id:item.id,before:item.before,node};
          }
          function renderRows(root,rows,pageFigures,changingStructure,note=null){
            const previous=changingStructure?new Map():new Map([...root.querySelectorAll('[data-group]')].map(p=>[p.dataset.group,p]));
            const groups=new Map(),beforeSentence=new Map();
            for(const item of pageFigures){if(!beforeSentence.has(item.before))beforeSentence.set(item.before,[]);beforeSentence.get(item.before).push(item.node);}
            let groupKey,priorParagraph;
            for(const row of rows){
              if(row.paragraph!==priorParagraph||beforeSentence.has(row.id)){groupKey=groups.has(row.paragraph)?row.paragraph+':'+row.id:row.paragraph;groups.set(groupKey,[]);priorParagraph=row.paragraph;}
              let pair=pairs.get(row.id);if(!pair||changingStructure){pair=pair||makePair(row.id);pairs.set(row.id,pair);}
              pair.group=row.paragraph;pair.sectionKey=groupKey;pair.anchorable=!!row.anchorable;
              if(pair.en.textContent!==row.en)pair.en.textContent=row.en;if(pair.zh.textContent!==row.zh)pair.zh.textContent=row.zh;
              groups.get(groupKey).push(pair);
            }
            const blocks=note?[note]:[];
            for(const [id,members] of groups){
              const anchor=members[0].en.dataset.sentence;if(beforeSentence.has(anchor)){blocks.push(...beforeSentence.get(anchor));beforeSentence.delete(anchor);}
              const group=previous.get(id)||makeGroup(id);
              if(paragraphMode){
                const english=[],chinese=[];let gap=false;
                for(const pair of members){if(english.length)english.push(pair.space);english.push(pair.en);if(pair.zh.textContent)chinese.push(pair.zh);else if(!gap)chinese.push(pair.pending);gap=!pair.zh.textContent;}
                setChildren(group.firstChild,english);setChildren(group.lastChild,chinese);
              }else{for(const pair of members)setChildren(pair.groupSpan,[pair.en,pair.zh]);setChildren(group,members.map(p=>p.groupSpan));}
              blocks.push(group);
            }
            for(const remaining of beforeSentence.values())blocks.push(...remaining);
            setChildren(root,blocks);
          }

          // Continuous paragraph window flow
          function newFlow(paper,count){
            const articles=[],fragment=document.createDocumentFragment();
            for(let index=0;index<count;index++){
              const section=el('article','source-page'),title=el('h2','page-marker'),body=el('div','page-body');
              section.dataset.page=index;title.textContent='原页 '+(index+1);section.append(title,body);fragment.append(section);
              articles.push({section,body,figures:[],ids:[]});
            }
            main.replaceChildren(fragment);main.setAttribute('aria-label','全文英汉段落对照');document.body.className='paragraph continuous';
            return {paper,articles,revision:null,loaded:new Set(),frame:0,previousPage:-1,ignoredY:null};
          }
          function shell(page){
            if(page.loaded){const m=page.section.getBoundingClientRect().height;if(m>0)page.height=m;}
            if(page.section.classList.contains('untranslated')){page.section.classList.remove('untranslated');page.section.firstChild.textContent='原页 '+(Number(page.section.dataset.page)+1);}
            page.section.style.minHeight=page.height?page.height+'px':'max(48rem,100vh)';
            const pending=el('p','page-loading');pending.textContent='正在读取本页…';page.body.replaceChildren(pending);
            for(const id of page.ids)pairs.delete(id);page.ids=[];page.figures=[];page.note=null;page.loaded=false;
          }
          function fillPage(page,update){
            if(update.figures)page.figures=update.figures.map(makeFigure);
            page.section.style.removeProperty('min-height');
            const ids=update.rows.map(r=>r.id),untranslated=ids.length>0&&!update.rows.some(r=>r.zh);
            page.section.classList.toggle('untranslated',untranslated);
            const marker='原页 '+(update.index+1)+(untranslated?' · 暂无译文':'');
            if(page.section.firstChild.textContent!==marker)page.section.firstChild.textContent=marker;
            const keep=new Set(ids);for(const id of page.ids)if(!keep.has(id))pairs.delete(id);page.ids=ids;
            if(update.notice||(!ids.length&&!page.figures.length)){
              const fallback=!ids.length&&!page.figures.length,note=page.note||el('p'),message=update.notice||'本页暂无可重排的文字。';
              if(note.dataset.message!==message||!!note.querySelector('button')!==fallback){
                note.className='page-note';note.dataset.message=message;note.textContent=message;
                if(fallback){const b=el('button','page-source');b.type='button';b.textContent='查看原页';b.dataset.original=update.index;b.setAttribute('aria-label','查看原页 '+(update.index+1));note.append(' ',b);}
              }
              page.note=note;
            }else page.note=null;
            renderRows(page.body,update.rows,page.figures,false,page.note);page.loaded=true;
          }
          function readingPage(){
            if(!flow?.articles.length)return null;
            const line=Math.min(innerHeight*.2,112),pages=flow.articles;let low=0,high=pages.length-1;
            while(low<high){const mid=(low+high+1)>>1;if(pages[mid].section.getBoundingClientRect().top<=line)low=mid;else high=mid-1;}
            if(scrollY>0&&scrollY+innerHeight>=document.documentElement.scrollHeight-2)return pages[pages.length-1];
            return pages[low];
          }
          function anchorAt(page){
            const line=Math.min(innerHeight*.2,112);
            for(const e of page.section.querySelectorAll('.page-marker,.page-note,figure,.source-line,.en,.zh')){const r=e.getBoundingClientRect();if(r.height&&r.bottom>line&&r.top<innerHeight)return {element:e,top:r.top};}
            const r=page.section.getBoundingClientRect();return {page,fraction:Math.max(0,Math.min(1,(line-r.top)/Math.max(1,r.height))),line};
          }
          function restorePlace(anchor){
            if(!anchor)return;
            if(anchor.element?.isConnected)window.scrollBy(0,anchor.element.getBoundingClientRect().top-anchor.top);
            else if(anchor.page){const r=anchor.page.section.getBoundingClientRect();window.scrollBy(0,r.top+r.height*anchor.fraction-anchor.line);}
          }
          function reportViewport(){
            if(!flow)return;flow.frame=0;if(flow.ignoredY!==null&&Math.abs(flow.ignoredY-scrollY)<1)return;flow.ignoredY=null;
            const page=readingPage();if(!page)return;const index=Number(page.section.dataset.page);
            if(index!==flow.previousPage){flow.previousPage=index;post({action:'viewport',page:index});}
          }
          function scheduleViewport(){if(flow&&!flow.frame)flow.frame=setTimeout(reportViewport,45);}
          function pageWindow(paper,count,updates,removed,target,revision,size,element){
            const reset=!flow||flow.paper!==paper||flow.articles.length!==count;
            if(reset){if(flow)clearTimeout(flow.frame);pairs.clear();figures=[];paragraphMode=true;flow=newFlow(paper,count);for(const p of flow.articles)shell(p);}
            const jump=reset||revision!==flow.revision,oldPage=readingPage(),anchor=(!jump&&oldPage)?anchorAt(oldPage):null,startY=scrollY;
            const pendingWheel=!jump&&flow.frame&&(flow.ignoredY===null||Math.abs(flow.ignoredY-startY)>=1);
            flow.revision=revision;document.documentElement.style.setProperty('--zh-size',size+'px');
            for(const i of removed){if(flow.articles[i])shell(flow.articles[i]);flow.loaded.delete(i);}
            for(const u of updates){const p=flow.articles[u.index];if(!p)continue;fillPage(p,u);flow.loaded.add(u.index);}
            if(jump)flow.outlineRevealed=false;
            const canReveal=jump||(flow.previousPage===target&&flow.ignoredY!==null&&Math.abs(startY-flow.ignoredY)<1),page=flow.articles[target];
            const heading=element&&!flow.outlineRevealed&&canReveal&&page&&(pairs.get(element)?.en||page.figures.find(f=>f.id===element)?.node);
            if(jump||heading){const node=heading||page?.section;if(node)node.scrollIntoView({block:'start',inline:'nearest'});flow.outlineRevealed=!!heading;flow.previousPage=target;flow.ignoredY=scrollY;}
            else{restorePlace(anchor);if(!pendingWheel&&startY!==scrollY)flow.ignoredY=scrollY;}
          }

          window.sentenceReader={
            pageWindow,tableCopied,
            markNotes(marks,highlights=[],inlineEditor=false){
              const colors={yellow:'pdf-reading-notes',red:'pdf-notes-red',blue:'pdf-notes-blue',green:'pdf-notes-green',purple:'pdf-notes-purple'};
              const ink=new Map(Object.values(colors).map(n=>[n,[]]));
              for(const c of Object.keys(\#(HTMLAnnotationMenuScript.colors)))for(const s of ['highlight','underline'])ink.set('pdf-'+c+'-'+s,[]);
              projectedInk=[];inlineNoteRanges=new WeakMap();
              const lastButton=new Map(),located=new Set(marks.filter(m=>m.ranges.length).map(m=>m.note));
              for(const b of main.querySelectorAll('[data-reading-note]'))b.remove();
              for(const [index,mark] of [...marks,...highlights].entries()){
                const isHighlight=index>=marks.length,language=mark.language||'en',span=pairs.get(mark.sentence)?.[language],text=span?.firstChild;
                if(!span?.isConnected||text?.nodeType!==Node.TEXT_NODE)continue;
                for(const [start,end] of mark.ranges){
                  if(start<0||end<=start||end>text.length)continue;
                  const range=document.createRange();range.setStart(text,start);range.setEnd(text,end);
                  if(!inlineNoteRanges.has(span))inlineNoteRanges.set(span,[]);
                  const hits=inlineNoteRanges.get(span);
                  if(!isHighlight&&inlineEditor){hits.push({id:mark.note,range,shared:true});continue;}
                  const color=mark.color||'yellow',style=mark.style||'highlight',name=isHighlight?'pdf-'+color+'-'+style:colors[color]??colors.yellow;
                  ink.get(name)?.push(range);
                  if(isHighlight)projectedInk.push({key:mark.sentence,target:language,range:[start,end],color,style});
                  hits.push({id:mark.note,range,name,color:isHighlight?highlightColors[color]:'var(--pdf-note-'+color+')',kind:isHighlight?style:'highlight',fragments:[range],action:isHighlight?'openHighlight':'note'});
                }
                if(!isHighlight&&paragraphMode&&(!inlineEditor||!located.has(mark.note))){
                  const b=el('button','sentence-note');b.type='button';b.dataset.readingNote=mark.note;b.setAttribute('aria-label','打开阅读笔记');b.title='打开阅读笔记';
                  (lastButton.get(span)??span).after(b);lastButton.set(span,b);
                }
              }
              if(window.CSS?.highlights)for(const [name,ranges] of ink)CSS.highlights.set(name,new Highlight(...ranges));
              window.paperNoteLayout?.invalidate();window.paperNotes?.layout();tools.refresh();
            },
            render(rows,layout,items){
              const changingStructure=paragraphMode!==(layout==='paragraph');
              if(flow){flow=null;figures=[];main.replaceChildren();}
              const sel=getSelection(),{anchorNode,anchorOffset,focusNode,focusOffset}=sel;
              paragraphMode=layout==='paragraph';document.body.className=layout;
              main.setAttribute('aria-label',paragraphMode?'本页段落对照':'本页段落译文');
              if(items)figures=items.map(makeFigure);
              const incoming=new Set(rows.map(r=>r.id));for(const id of pairs.keys())if(!incoming.has(id))pairs.delete(id);
              renderRows(main,rows,figures,changingStructure);
              if(changingStructure&&anchorNode?.nodeType===Node.TEXT_NODE&&focusNode?.nodeType===Node.TEXT_NODE&&anchorNode.isConnected&&focusNode.isConnected&&anchorNode.parentElement.getClientRects().length&&focusNode.parentElement.getClientRects().length){
                sel.setBaseAndExtent(anchorNode,anchorOffset,focusNode,focusOffset);
              }
            },
            show(fontSize){document.documentElement.style.setProperty('--zh-size',fontSize+'px');updateTableWidths();}
          };
        })();
        """#
}
