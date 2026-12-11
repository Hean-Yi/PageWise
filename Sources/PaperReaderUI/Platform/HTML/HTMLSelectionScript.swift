import Foundation

/// Language-scoped text ranges and shared objects, without rewriting published text.
enum HTMLSelectionScript {
    static let rangeClip = #"""
        function clipRange(range,node){
          const c=document.createRange();c.selectNodeContents(node);
          if(range.compareBoundaryPoints(Range.START_TO_START,c)>0)c.setStart(range.startContainer,range.startOffset);
          if(range.compareBoundaryPoints(Range.END_TO_END,c)<0)c.setEnd(range.endContainer,range.endOffset);
          return c;
        }
        """#

    /// One rectangle per visual run. The native selection range stays available to the keyboard and clipboard.
    static let textInk = #"""
        function appendTextInk(pixels,range,color,underline=false){
          for(const r of range.getClientRects()){
            if(r.width<=.01||r.height<=0)continue;
            const p=document.createElement('span');
            Object.assign(p.style,{position:'absolute',left:(r.left+scrollX)+'px',width:r.width+'px',top:((underline?r.bottom-2:r.top)+scrollY)+'px'});
            if(underline)p.style.borderBottom='2px solid '+color;else{p.style.height=r.height+'px';p.style.background=color;}
            pixels.append(p);
          }
        }
        """#

    static let textFragments = #"""
        const lineRanges=range=>{
          if(range.startContainer!==range.endContainer||range.startContainer.nodeType!==3)return [range];
          const measured=[...range.getClientRects()].filter(b=>b.width>.01&&b.height>0);if(measured.length<=1)return measured.length?[range]:[];
          const node=range.startContainer,end=range.endOffset,result=[];
          const boxAt=offset=>{const r=document.createRange();r.setStart(node,offset);r.setEnd(node,Math.min(end,offset+1));return [...r.getClientRects()].filter(b=>b.width>.01&&b.height>0).at(-1);};
          let start=range.startOffset;
          while(start<end){
            const first=boxAt(start);if(!first){start++;continue;}
            let low=start+1,high=end;
            while(low<high){const mid=(low+high)>>1,box=boxAt(mid);if(box&&box.top>first.top+2)high=mid;else low=mid+1;}
            const fragment=document.createRange();fragment.setStart(node,start);fragment.setEnd(node,low);result.push(fragment);start=low;
          }
          return result;
        };
        const excludingRanges=(ranges,lifted)=>!lifted.length?ranges:ranges.flatMap(range=>{
          if(range.startContainer!==range.endContainer)return [range];
          let spans=[[range.startOffset,range.endOffset]];
          for(const cut of lifted){if(cut.startContainer!==range.startContainer)continue;
            spans=spans.flatMap(([a,b])=>cut.endOffset<=a||cut.startOffset>=b?[[a,b]]:[[a,Math.max(a,cut.startOffset)],[Math.min(b,cut.endOffset),b]].filter(([s,e])=>e>s));
          }
          return spans.map(([a,b])=>{const r=document.createRange();r.setStart(range.startContainer,a);r.setEnd(range.endContainer,b);return r;});
        });
        """#

    static let source = #"""
        (()=>{
          const root=document.getElementById('reader');if(!root)return;
          const send=value=>window.webkit.messageHandlers.reader.postMessage(value);
          const objects=block=>[...block.querySelectorAll('img,svg,table,math,.paper-equation')]
            .filter(e=>!e.parentElement.closest('svg,table,math,.paper-equation')&&!e.closest('.pending'))
            .filter(e=>!e.matches('table')||e.textContent.trim()||e.querySelector('img,svg,math'));
          const objectFor=(element,block)=>objects(block).find(e=>e===element||e.contains(element));
          const language=node=>{
            const e=node?.nodeType===1?node:node?.parentElement;if(!e||!root.contains(e)||e.closest('.pending'))return null;
            const block=e.closest('section[data-key]');if(!block)return null;
            const object=objectFor(e,block);if(object&&!object.closest('p,figcaption,.translation'))return null;
            return e.closest('.translation')?'translation':'source';
          };
          const nodes=(element,target='legacy')=>{
            const result=[],shared=objects(element),walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);let node;
            while(node=walker.nextNode()){
              const parent=node.parentElement;
              if(target==='legacy'||(target==='legacy-source'&&!parent.closest('.translation'))){result.push(node);continue;}
              if(parent.closest('.pending')||shared.some(e=>e===parent||e.contains(parent)))continue;
              if((parent.closest('.translation')?'translation':'source')===target)result.push(node);
            }
            return result;
          };
          const slices=(textNodes,start,end)=>{
            let offset=0;const ranges=[];
            for(const node of textNodes){
              const next=offset+node.length;
              if(end>offset&&start<next){const r=document.createRange();r.setStart(node,Math.max(0,start-offset));r.setEnd(node,Math.min(node.length,end-offset));if(r.toString().trim())ranges.push(r);}
              offset=next;
            }
            return ranges;
          };
          \#(rangeClip)
          const intersection=(range,node)=>{if(!range.intersectsNode(node))return null;const c=clipRange(range,node);return c.collapsed?null:c;};
          const label=(element,index)=>{
            if(element.matches('img,svg'))return '[图片 '+(index+1)+']';
            if(element.matches('table:not(.paper-equation)')){
              const rows=[...element.rows].map(row=>[...row.cells].map(cell=>(cell.textContent.replace(/\s+/g,' ').trim()||(cell.querySelector('img,svg')?'[图片]':''))).join('\t'));
              return '[表格] '+(element.caption?element.caption.textContent.trim()+'\n':'')+rows.join('\n');
            }
            const tex=element.querySelector('annotation[encoding="application/x-tex"]');
            return '[公式] '+(element.getAttribute('alttext')||tex?.textContent||nodes(element).map(n=>n.data.trim()).join(''));
          };
          let parts=[],savedMarks=[],lifted=[];const entriesByLayer=new Map();
          \#(textFragments)
          const visibleRanges=ranges=>excludingRanges(ranges,lifted);
          const colors=Object.fromEntries(Object.entries(\#(HTMLAnnotationMenuScript.colors)).map(([name,[,hex]])=>[name,hex]));
          const style=document.createElement('style');
          style.textContent='#reader{position:relative;z-index:1}html.reading-range::selection,html.reading-range body::selection,#reader::selection,#reader ::selection{background:transparent;color:inherit}::highlight(reader-selection){background:transparent;color:inherit}[data-reader-selected]{outline:2px solid #424953!important;outline-offset:2px}[data-reader-saved]{outline:2px solid #c9a331;outline-offset:2px}';
          for(const [color,hex] of Object.entries(colors))for(const kind of ['highlight','underline']){
            const name=color==='yellow'&&kind==='highlight'?'saved':'saved-'+color+'-'+kind;
            style.textContent+='::highlight('+name+'){background:transparent;'+(kind==='highlight'?'color:#292e2e':'')+'}[data-reader-saved="'+color+'-'+kind+'"]{'+(kind==='highlight'?'outline:2px solid '+hex:'outline:none;box-shadow:0 3px 0 '+hex)+'}';
          }
          if(CSS.highlights)document.head.append(style);
          const mkLayer=(id,z)=>{const l=document.createElement('div');l.id=id;l.setAttribute('aria-hidden','true');l.style.cssText='position:absolute;left:0;top:0;width:100%;height:0;pointer-events:none;z-index:'+z;document.body.append(l);return l;};
          const backgrounds=new Map([['saved',mkLayer('reader-annotation-backgrounds',0)],['reader-selection',mkLayer('reader-selection-backgrounds',0)]]);
          const underlineLayer=mkLayer('reader-annotation-lines',1);
          \#(textInk)
          const paintEntry=entry=>{
            const {range,highlight,container,color,kind}=entry,visible=visibleRanges([range]);
            for(const f of entry.fragments)highlight.delete(f);
            entry.fragments=visible.flatMap(lineRanges);
            for(const f of entry.fragments)highlight.add(f);
            const pixels=document.createDocumentFragment(),isLine=kind==='underline';
            for(const f of isLine?visible:entry.fragments)appendTextInk(pixels,f,color,isLine);
            container.replaceChildren(pixels);
          };
          const visitOverlaps=(ranges,visit)=>{
            for(const index of entriesByLayer.values())for(const cut of ranges)for(const entry of index.get(cut.startContainer)||[]){
              const mark=entry.range,start=Math.max(cut.startOffset,mark.startOffset),end=Math.min(cut.endOffset,mark.endOffset);
              if(start<end)visit(entry,start,end);
            }
          };
          const liftRanges=ranges=>{const changed=new Set();visitOverlaps([...lifted,...ranges],e=>changed.add(e));lifted=ranges;for(const e of changed)paintEntry(e);};
          const render=(marks,name,attribute)=>{
            backgrounds.get(name)?.replaceChildren();if(name==='saved')underlineLayer.replaceChildren();
            root.querySelectorAll('['+attribute+']').forEach(e=>e.removeAttribute(attribute));
            const index=new Map();entriesByLayer.set(name,index);if(!CSS.highlights)return;
            const groups=new Map();
            for(const mark of marks){
              const block=document.getElementById('block-'+mark.key);if(!block)continue;
              const color=colors[mark.color]?mark.color:'yellow',kind=mark.style==='underline'?'underline':'highlight';
              const group=name==='saved'&&!(color==='yellow'&&kind==='highlight')?'saved-'+color+'-'+kind:name;
              if(!groups.has(group))groups.set(group,[]);
              const ranges=groups.get(group);
              if(mark.target?.startsWith('object:')){const i=Number(mark.target.slice(7)),e=objects(block)[i];if(e&&label(e,i)===mark.text)e.setAttribute(attribute,color+'-'+kind);continue;}
              const target=mark.target||(mark.sourceOnly?'legacy-source':'legacy'),source=nodes(block,target),text=source.map(n=>n.data).join('');
              const [start,end]=mark.range||[mark.start,mark.end];if(text.slice(start,end)!==mark.text)continue;
              ranges.push(...slices(source,start,end));
              if(!mark.target&&mark.sourceOnly){const translated=block.querySelector(':scope > .translation:not(.pending)');if(translated)ranges.push(...slices(nodes(translated),0,translated.textContent.length));}
            }
            if(name==='saved')for(const key of [...CSS.highlights.keys()])if(key==='saved'||key.startsWith('saved-'))CSS.highlights.delete(key);
            if(!groups.has(name))groups.set(name,[]);
            for(const [group,ranges] of groups){
              const selected=name==='reader-selection',kind=group.endsWith('-underline')?'underline':'highlight';
              const color=selected?'rgba(35,42,50,.22)':colors[group==='saved'?'yellow':group.split('-')[1]];
              const layer=kind==='underline'?underlineLayer:backgrounds.get(name),batch=document.createDocumentFragment();
              const highlight=new Highlight();highlight.priority=selected?100:0;
              for(const range of ranges){
                const container=document.createElement('div'),entry={range,container,highlight,fragments:[],kind,color,selected},node=range.startContainer;
                if(!index.has(node))index.set(node,[]);index.get(node).push(entry);paintEntry(entry);batch.append(container);
              }
              layer.append(batch);CSS.highlights.set(group,highlight);
            }
          };
          const paint=()=>render(parts,'reader-selection','data-reader-selected');
          const publish=()=>{paint();send({kind:'selection',parts});window.paperAnnotationMenu?.selectionChanged();};
          const update=()=>{
            const selection=getSelection();
            document.documentElement.classList.toggle('reading-range',!!(CSS.highlights&&selection&&!selection.isCollapsed&&root.contains(selection.anchorNode)));
            if(window.paperNotes?.preservingSelection()||(selection?.isCollapsed&&window.paperAnnotationMenu?.preservingSelection()))return;
            parts=[];
            if(selection&&!selection.isCollapsed&&selection.rangeCount){
              const range=selection.getRangeAt(0),chosen=language(selection.anchorNode)||language(selection.focusNode)||'source';
              for(const block of root.querySelectorAll(':scope > section[data-key]')){
                if(!range.intersectsNode(block))continue;
                const textNodes=nodes(block,chosen),text=textNodes.map(n=>n.data).join(''),entries=[];let offset=0;
                for(const node of textNodes){
                  const clipped=intersection(range,node);
                  if(clipped){const start=offset+(clipped.startContainer===node?clipped.startOffset:0),end=offset+(clipped.endContainer===node?clipped.endOffset:node.length);if(end>start)entries.push({node,target:chosen,start,end,text:text.slice(start,end)});}
                  offset+=node.length;
                }
                objects(block).forEach((element,index)=>{
                  const inline=element.matches('math')&&element.getAttribute('display')!=='block'&&!!element.closest('p,figcaption,.translation')&&!element.closest('.paper-equation');
                  const owner=element.closest('.translation')?'translation':'source',extent=document.createRange();extent.selectNode(element);
                  const overlaps=range.compareBoundaryPoints(Range.END_TO_START,extent)<0&&range.compareBoundaryPoints(Range.START_TO_END,extent)>0;
                  if((inline&&owner!==chosen)||!overlaps)return;
                  const value=label(element,index);entries.push({node:element,target:'object:'+index,start:0,end:value.length,text:value});
                });
                entries.sort((a,b)=>a.node.compareDocumentPosition(b.node)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1);
                const merged=[];
                for(const entry of entries){const last=merged[merged.length-1];if(last&&last.target===entry.target&&last.end===entry.start){last.end=entry.end;last.text+=entry.text;}else merged.push({...entry});}
                for(const entry of merged)if(entry.text.trim())parts.push({key:block.dataset.key,target:entry.target,start:entry.start,end:entry.end,text:entry.text,highlightStart:entry.start,highlightEnd:entry.end});
              }
            }
            publish();
          };
          const copyText=()=>{
            let result='',key=null;
            for(const part of parts){if(key!==null&&key!==part.key)result+='\n\n';result+=part.target.startsWith('object:')?' '+part.text+' ':part.text;key=part.key;}
            return result.trim();
          };
          document.addEventListener('selectionchange',update);
          document.addEventListener('dragstart',ev=>{if(ev.target.closest?.('#reader img'))ev.preventDefault();});
          document.addEventListener('copy',ev=>{
            if(document.activeElement?.closest('.reader-note-card,#reader-document-summary')||document.getElementById('reader-document-summary')?.contains(getSelection()?.anchorNode))return;
            if(!parts.length||!ev.clipboardData)return;
            ev.clipboardData.setData('text/plain',copyText());ev.preventDefault();
          });
          const projected=mark=>{
            if(mark.target)return [{target:mark.target,range:mark.range,text:mark.text}];
            const block=document.getElementById('block-'+mark.key);if(!block)return [];
            const legacy=nodes(block,mark.sourceOnly?'legacy-source':'legacy');if(legacy.map(n=>n.data).join('').slice(...mark.range)!==mark.text)return [];
            const ranges=slices(legacy,...mark.range);
            if(mark.sourceOnly){const tr=block.querySelector(':scope > .translation:not(.pending)');if(tr){const r=document.createRange();r.selectNodeContents(tr);ranges.push(r);}}
            const result=[];
            for(const target of ['source','translation']){
              let offset=0;
              for(const node of nodes(block,target)){
                for(const range of ranges){
                  const clipped=intersection(range,node);if(!clipped||!clipped.toString().trim())continue;
                  const start=offset+(clipped.startContainer===node?clipped.startOffset:0),end=offset+(clipped.endContainer===node?clipped.endOffset:node.length),last=result[result.length-1];
                  if(last&&last.target===target&&last.range[1]===start){last.range[1]=end;last.text+=clipped.toString();}
                  else result.push({target,range:[start,end],text:clipped.toString()});
                }
                offset+=node.length;
              }
            }
            objects(block).forEach((element,index)=>{if(ranges.some(r=>r.intersectsNode(element))){const text=label(element,index);result.push({target:'object:'+index,range:[0,text.length],text});}});
            return result;
          };
          const repaint=()=>{render(savedMarks,'saved','data-reader-saved');paint();};
          window.addEventListener('resize',repaint);new ResizeObserver(repaint).observe(root);document.fonts?.ready.then(repaint);
          const rangesFor=part=>{
            const block=document.getElementById('block-'+part.key);if(!block)return [];
            if(part.target?.startsWith('object:')){const i=Number(part.target.slice(7)),e=objects(block)[i];if(!e||label(e,i)!==part.text)return [];const r=document.createRange();r.selectNode(e);return [r];}
            const source=nodes(block,part.target),text=source.map(n=>n.data).join('');
            return text.slice(part.start,part.end)===part.text?slices(source,part.start,part.end):[];
          };
          window.paperSelection={
            liftPaint(ranges){const res=[];visitOverlaps(ranges,({range:m,color,kind,selected},s,e)=>{const r=document.createRange();r.setStart(m.startContainer,s);r.setEnd(m.startContainer,e);res.push({range:r,color,kind,selected});});return res.sort((a,b)=>Number(a.selected)-Number(b.selected));},
            liftRanges,highlights(marks){savedMarks=marks;render(marks,'saved','data-reader-saved');window.paperAnnotationMenu?.refresh();window.paperNotes?.layout();},
            refresh:repaint,clear(){getSelection()?.removeAllRanges();parts=[];paint();window.paperAnnotationMenu?.hide();},
            selectObject(element){const r=document.createRange();r.selectNode(element);const s=getSelection();s.removeAllRanges();s.addRange(r);update();},
            copyText,lineRanges,rangesFor,
            restore(anchors){parts=anchors.filter(a=>rangesFor(a).length).map(a=>({...a,highlightStart:a.start,highlightEnd:a.end}));publish();},
            parts:()=>parts,projectedMarks:()=>savedMarks.map(mark=>({...mark,parts:projected(mark)})),
            selectionBounds(){const rs=[];for(const p of parts){const b=document.getElementById('block-'+p.key);if(!b)continue;if(p.target.startsWith('object:')){const e=objects(b)[Number(p.target.slice(7))];if(e)rs.push(e.getBoundingClientRect());}else for(const r of slices(nodes(b,p.target),p.start,p.end))rs.push(...r.getClientRects());}return rs.filter(r=>r.bottom>0&&r.top<innerHeight);}
          };
        })();
        """#
}
