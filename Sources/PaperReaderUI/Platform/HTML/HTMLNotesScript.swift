import SwiftUI

enum HTMLNotesScript {
    /// Only application-owned drawing instructions enter the reader's script.
    private static func iconPath(_ path: Path) -> String {
        func pt(_ p: CGPoint) -> String { "\(p.x) \(p.y)" }
        var cmds: [String] = []
        func append(_ element: Path.Element) {
            switch element {
            case .move(let to): cmds.append("M\(pt(to))")
            case .line(let to): cmds.append("L\(pt(to))")
            case .quadCurve(let to, let c): cmds.append("Q\(pt(c)) \(pt(to))")
            case .curve(let to, let c1, let c2): cmds.append("C\(pt(c1)) \(pt(c2)) \(pt(to))")
            case .closeSubpath: cmds.append("Z")
            }
        }
        path.forEach(append)
        return cmds.joined(separator: " ")
    }

    private static func iconSVG(_ glyph: ReaderIcon.Glyph) -> String {
        func tf(_ p: ReaderIconInkPose) -> String {
            "translate(\(p.x)px,\(p.y)px) rotate(\(p.degrees)deg) scale(\(p.scaleX),\(p.scaleY))"
        }
        func poses(_ hover: ReaderIconInkPose, _ press: ReaderIconInkPose) -> String {
            "--ink-hover:\(tf(hover));--ink-press:\(tf(press));transform-origin:\(hover.pivotX)px \(hover.pivotY)px"
        }
        let motion = poses(glyph.inkPose(for: .hovered), glyph.inkPose(for: .pressed))
        var movingPlate = #"<path class="ink-plate ink-motion" style="\#(motion)" d="\#(iconPath(glyph.inkPlate))"/>"#
        if glyph == .delete {
            let rim = ReaderIcon.Glyph.wastebasketRim
            movingPlate =
                #"<svg width="24" height="\#(rim)" viewBox="0 0 24 \#(rim)" overflow="hidden">\#(movingPlate)</svg>"#
        }
        let outlineMotion =
            glyph == .citation
            ? #"class="ink-motion" style="\#(poses(ReaderIcon.Glyph.secondQuotationPose(for: .hovered), ReaderIcon.Glyph.secondQuotationPose(for: .pressed)))""#
            : ""
        return """
            <svg aria-hidden="true" focusable="false" width="16" height="16" viewBox="0 0 24 24">\(movingPlate)<path \(outlineMotion) d="\(iconPath(glyph.drawing))" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="square" stroke-linejoin="round"/></svg>
            """
    }

    static let source = #"""
        (()=>{
          const root=document.getElementById('reader'),selection=window.paperSelection,ns='http://www.w3.org/2000/svg';
          const reduced=()=>matchMedia('(prefers-reduced-motion:reduce)').matches;
          const el=(tag,cls,attrs)=>{const e=document.createElement(tag);if(cls)e.className=cls;if(attrs)for(const [k,v] of Object.entries(attrs))e.setAttribute(k,v);return e;};
          const svgEl=(tag,attrs={})=>{const e=document.createElementNS(ns,tag);for(const [k,v] of Object.entries(attrs))e.setAttribute(k,v);return e;};

          // 1. Active text paint lift (document geometry stays immutable)
          const liftHost=el('div','',{'aria-hidden':'true'});liftHost.id='reader-note-lift';document.body.append(liftHost);
          let lifted=null,liftTimer=null,masked=[];
          const clearWaves=()=>{for(const w of masked)w.removeAttribute('mask');masked=[];document.getElementById('note-wave-cutouts')?.remove();};
          const clearLift=()=>{clearTimeout(liftTimer);liftTimer=null;if(!lifted)return;lifted.animation?.cancel();lifted=null;liftHost.replaceChildren();CSS.highlights?.delete('note-lift');selection.liftRanges([]);clearWaves();};
          const liftBoxes=range=>selection.lineRanges(range).flatMap(r=>[...r.getClientRects()]).filter(r=>r.width>.01&&r.height>0);
          const paintBox=(r,kind,color)=>{const e=el('i',kind);Object.assign(e.style,{left:r.left+'px',top:(r.top+scrollY)+'px',width:r.width+'px',height:r.height+'px',background:color});return e;};
          const clipWaves=(svg,wavesNear)=>{
            if(!lifted)return;clearWaves();
            const h=document.documentElement.scrollHeight+20,defs=svgEl('defs',{id:'note-wave-cutouts'});
            const mask=svgEl('mask',{id:'note-wave-stationary',maskUnits:'userSpaceOnUse',x:0,y:0,width:'100%',height:h});
            mask.append(svgEl('rect',{width:'100%',height:h,fill:'white'}));
            const clip=svgEl('clipPath',{id:'note-wave-moving',clipPathUnits:'userSpaceOnUse'});
            for(const r of lifted.rects){const cut=svgEl('rect',{x:r.left,y:r.top,width:r.width,height:r.height+10});clip.append(cut.cloneNode());cut.setAttribute('fill','black');mask.append(cut);}
            defs.append(mask,clip);svg.append(defs);
            lifted.group.querySelector('svg')?.remove();
            const moving=svgEl('svg'),clipped=svgEl('g',{'clip-path':'url(#note-wave-moving)'});
            moving.classList.add('note-lift-waves');moving.append(clipped);
            for(const p of wavesNear(lifted.rects)){clipped.append(p.cloneNode(true));p.setAttribute('mask','url(#note-wave-stationary)');masked.push(p);}
            lifted.group.append(moving);
          };
          const updateLift=(active,svg,wavesNear)=>{
            const isReduced=reduced();
            if(!active){
              if(!lifted)return;
              if(isReduced){clearLift();return;}
              if(masked.some(p=>!p.isConnected))clipWaves(svg,wavesNear);
              if(liftTimer)return;
              lifted.group.querySelectorAll('.note-lift-selection').forEach(e=>e.remove());
              const from=getComputedStyle(lifted.group).transform;lifted.animation?.cancel();
              lifted.animation=lifted.group.animate([{transform:from},{transform:'translateY(0)'}],{duration:160,fill:'forwards',easing:'ease-out'});
              liftTimer=setTimeout(clearLift,170);return;
            }
            const ranges=active.anchors.filter(a=>!a.target.startsWith('object:')).flatMap(a=>selection.rangesFor(a));
            if(!CSS.highlights||!ranges.length||ranges.some(r=>r.startContainer!==r.endContainer||r.startContainer.nodeType!==3)||ranges.reduce((n,r)=>n+r.toString().length,0)>2000){clearLift();return;}
            const key=JSON.stringify(active.anchors),same=lifted?.key===key&&!liftTimer;
            if(!same)clearLift();
            const paints=selection.liftPaint(ranges),rects=ranges.flatMap(liftBoxes).map(r=>({left:r.left,top:r.top+scrollY,width:r.width,height:r.height}));
            const lines=new Set(rects.map(r=>Math.round(r.top/2))),dy=lines.size>1?-1:-2;
            if(!same){const group=el('div','note-lift-group');liftHost.append(group);lifted={key,group,rects,dy};}
            const group=lifted.group;lifted.rects=rects;lifted.dy=dy;group.replaceChildren();group.style.transform='translateY('+(isReduced?0:dy)+'px)';
            for(const p of paints)if(p.kind==='highlight')for(const r of liftBoxes(p.range))group.append(paintBox(r,p.selected?'note-lift-selection':'note-lift-highlight',p.color));
            for(const range of ranges){
              const node=range.startContainer,css=getComputedStyle(node.parentElement),inks=paints.filter(p=>!p.selected&&p.kind==='highlight'&&p.range.startContainer===node);
              for(const line of selection.lineRanges(range)){
                const cuts=new Set([line.startOffset,line.endOffset]);
                for(const {range:ink} of inks)for(const offset of [ink.startOffset,ink.endOffset])if(offset>line.startOffset&&offset<line.endOffset)cuts.add(offset);
                const spaces=css.textAlign==='justify'?/[\t\r\n\f ]+/g:/[\t\r\n\f]+| {2,}/g;
                for(const gap of line.toString().matchAll(spaces)){const s=line.startOffset+gap.index;cuts.add(s);cuts.add(s+gap[0].length);}
                const offsets=[...cuts].sort((a,b)=>a-b);
                for(let i=1;i<offsets.length;i++){
                  const start=offsets[i-1],end=offsets[i],run=document.createRange();run.setStart(node,start);run.setEnd(node,end);
                  const box=[...run.getClientRects()].find(r=>r.width>.01&&r.height>0);if(!box)continue;
                  const color=inks.some(p=>start<p.range.endOffset&&end>p.range.startOffset)?'#292e2e':css.color;
                  const span=el('span','note-lift-text');
                  span.textContent=css.whiteSpace.startsWith('pre')?run.toString():run.toString().replace(/[\t\r\n\f ]+/g,' ');
                  Object.assign(span.style,{left:box.left+'px',top:(box.top+scrollY)+'px',fontFamily:css.fontFamily,fontSize:css.fontSize,fontWeight:css.fontWeight,fontStyle:css.fontStyle,fontVariant:css.fontVariant,lineHeight:box.height+'px',color,letterSpacing:css.letterSpacing,wordSpacing:css.wordSpacing});group.append(span);
                }
              }
            }
            for(const p of paints)if(p.kind==='underline')for(const r of liftBoxes(p.range)){const line=paintBox(r,'note-lift-underline',p.color);line.style.top=(r.bottom+scrollY-2)+'px';line.style.height='2px';group.append(line);}
            selection.liftRanges(ranges);const hidden=new Highlight(...ranges);hidden.priority=200;CSS.highlights.set('note-lift',hidden);clipWaves(svg,wavesNear);
            if(!same&&!isReduced)lifted.animation=group.animate([{transform:'translateY(0)'},{transform:'translateY('+dy+'px)'}],{duration:180,easing:'cubic-bezier(.2,.7,.2,1)'});
          };
          window.paperNoteLift={update:updateLift,clear:clearLift};

          // 2. Margin placement, wavy underlines, connector curves & hover bridge
          const svg=svgEl('svg',{id:'reader-note-decoration',width:'100%',height:'100%','aria-hidden':'true'});document.body.append(svg);
          const stationary=svgEl('g'),links=svgEl('g');svg.append(stationary,links);
          const svgPath=(d,kind,parent)=>{const p=svgEl('path',{d,class:kind});parent.append(p);return p;};
          let hitCache=new WeakMap(),connection=null,waveLines=[];
          const hitRects=anchors=>{
            if(!hitCache.has(anchors)){
              const lines=anchors.flatMap(a=>selection.rangesFor(a).flatMap(r=>a.target.startsWith('object:')?[r.getBoundingClientRect()]:[...r.getClientRects()]));
              hitCache.set(anchors,lines.filter(r=>r.width>0&&r.height>0).map(r=>({left:r.left,right:r.right,width:r.width,height:r.height,top:r.top+scrollY,bottom:r.bottom+scrollY})));
            }
            return hitCache.get(anchors);
          };
          const rects=anchors=>hitRects(anchors).map(r=>({...r,top:r.top-scrollY,bottom:r.bottom-scrollY}));
          const visible=r=>r.bottom>0&&r.top<innerHeight;
          const intersects=(a,b)=>a.left<b.right+12&&a.right+12>b.left&&a.top<b.bottom+12&&a.bottom+12>b.top;
          const place=(anchors,requestedHeight,sidebar,occupied,offscreen=false)=>{
            const all=rects(anchors),rs=offscreen?all:all.filter(visible);if(!rs.length)return null;
            const anchor=rs[0],content=root.querySelector('section')?.getBoundingClientRect()||root.getBoundingClientRect();
            const cap=Math.max(80,Math.min(420,innerHeight-32));
            const heightFor=width=>Math.min(typeof requestedHeight==='function'?requestedHeight(width):requestedHeight,cap);
            if(!sidebar){
              for(const side of ['right','left']){
                const available=side==='right'?innerWidth-content.right-28:content.left-28;if(available<220)continue;
                const width=Math.min(320,available),left=side==='right'?content.right+12:content.left-width-12;
                const minTop=offscreen?16-scrollY:16,maxBottom=offscreen?document.documentElement.scrollHeight-scrollY-16:innerHeight-16;
                const height=heightFor(width),origin=anchor.top;
                const candidates=[Math.max(minTop,Math.min(origin,maxBottom-height)),minTop,...occupied.flatMap(o=>[o.bottom+12,o.top-height-12])];
                const options=candidates.map(top=>({left,top,width,height,right:left+width,bottom:top+height,side,anchor})).filter(r=>r.top>=minTop&&r.bottom<=maxBottom&&!occupied.some(o=>intersects(r,o))).sort((a,b)=>Math.abs(a.top-origin)-Math.abs(b.top-origin));
                if(options.length)return options[0];
              }
            }
            if(offscreen)return null;
            const width=Math.min(440,innerWidth-32),last=rs[rs.length-1];let height=heightFor(width);
            const below=innerHeight-last.bottom-28,above=anchor.top-28;let top;
            if(below>=height)top=last.bottom+12;
            else if(above>=height)top=anchor.top-height-12;
            else if(below>=above){height=Math.max(0,below);top=last.bottom+12;}
            else{height=Math.max(0,above);top=16;}
            if(height<120){height=Math.min(cap,Math.max(120,innerHeight-anchor.bottom-28));top=anchor.bottom+12;if(top+height>innerHeight-16){height=Math.max(100,anchor.top-28);top=16;}}
            return {left:Math.max(16,Math.min(innerWidth-width-16,(anchor.left+anchor.right-width)/2)),top,width,height,side:'floating',anchor};
          };
          const updateConnection=()=>{
            if(!connection)return;
            const {a,b,from,reverse,line,mask,reveal,startDot,endDot}=connection;
            const vis=visible({top:a.top-scrollY,bottom:a.bottom-scrollY})?'visible':'hidden';line.style.visibility=vis;startDot.style.visibility=vis;endDot.style.visibility=vis;
            const cardTop=b.top+(b.fixed?scrollY:0),floating=b.side==='floating';
            const to=floating?{x:Math.max(b.left+16,Math.min(b.left+b.width-16,from.x)),y:connection.below?cardTop:cardTop+b.height}:{x:b.side==='right'?b.left:b.left+b.width,y:cardTop+b.height/2-b.liftOffset},mid=(from.x+to.x)/2;
            connection.end={x:to.x,y:to.y-scrollY};
            const curve=(p,q)=>'M '+p.x+' '+p.y+' C '+mid+' '+p.y+', '+mid+' '+q.y+', '+q.x+' '+q.y;
            const d=floating?'M '+from.x+' '+from.y+' C '+from.x+' '+((from.y+to.y)/2)+', '+to.x+' '+((from.y+to.y)/2)+', '+to.x+' '+to.y:reverse?curve(to,from):curve(from,to);
            line.setAttribute('d',d);reveal.setAttribute('d',d);
            startDot.setAttribute('cx',from.x);startDot.setAttribute('cy',from.y);endDot.setAttribute('cx',to.x);endDot.setAttribute('cy',to.y);
            mask.setAttribute('x',Math.min(from.x,to.x)-5);mask.setAttribute('y',Math.min(from.y,to.y)-5);mask.setAttribute('width',Math.abs(to.x-from.x)+10);mask.setAttribute('height',Math.abs(to.y-from.y)+10);
          };
          const rebuildWaves=notes=>{
            stationary.replaceChildren();waveLines=[];const seen=new Set();
            for(const note of notes){if(!note.markdown.trim())continue;for(const r of hitRects(note.anchors)){
              const key=[r.left,r.top,r.width].join(':');if(seen.has(key))continue;seen.add(key);
              let seed=2166136261;for(const c of note.id+':'+key.split(':').slice(2).join(':'))seed=Math.imul(seed^c.charCodeAt(0),16777619);
              const rand=()=>{seed^=seed<<13;seed^=seed>>>17;seed^=seed<<5;return (seed>>>0)/4294967296;};
              const pts=[{x:r.left,y:r.bottom+4}];let x=r.left,sign=1;
              while(x<r.right){x=Math.min(r.right,x+4+rand()*3);const taper=Math.min(1,(r.right-x)/8,(x-r.left)/8);pts.push({x,y:r.bottom+4+sign*(.8+rand()*1.4)*taper+(rand()-.5)*.5});sign*=-1;}
              let d='M '+pts[0].x+' '+pts[0].y;
              for(let i=0;i<pts.length-1;i++){const a=pts[Math.max(0,i-1)],b=pts[i],c=pts[i+1],e=pts[Math.min(pts.length-1,i+2)];d+=' C '+(b.x+(c.x-a.x)/6)+' '+(b.y+(c.y-a.y)/6)+', '+(c.x-(e.x-b.x)/6)+' '+(c.y-(e.y-b.y)/6)+', '+c.x+' '+c.y;}
              waveLines.push({r,wave:svgPath(d,'note-wave',stationary)});
            }}
            waveLines.sort((a,b)=>a.r.bottom-b.r.bottom);
          };
          const wavesNear=rs=>{
            const found=new Set();
            for(const r of rs){
              let low=0,high=waveLines.length;
              while(low<high){const mid=(low+high)>>>1;if(waveLines[mid].r.bottom+6<r.top)low=mid+1;else high=mid;}
              for(let i=low;i<waveLines.length;i++){const {r:b,wave}=waveLines[i];if(b.bottom+2>r.top+r.height+10)break;if(b.right>r.left&&b.left<r.left+r.width)found.add(wave);}
            }
            return found;
          };
          const decorate=(active,card,reverse,entrance=false)=>{
            connection=null;links.replaceChildren();window.paperNoteLift.update(active,svg,wavesNear);if(!active)return;
            const rs=rects(active.anchors).filter(visible);if(!rs.length||!card||(card.side==='floating'&&!entrance))return;
            const rect=rs[0],a={left:rect.left,right:rect.right,top:rect.top+scrollY,bottom:rect.bottom+scrollY},b={...card,top:card.top+(card.fixed?0:scrollY),liftOffset:card.fixed&&!reduced()?2:0};
            const below=card.top>=rect.bottom;
            const from=b.side==='floating'?{x:Math.max(a.left,Math.min(a.right,card.left+card.width/2)),y:below?a.bottom+4:a.top-4}:{x:b.side==='right'?a.right+2:a.left-2,y:(a.top+a.bottom)/2};
            const mask=svgEl('mask',{id:'note-link-mask',maskUnits:'userSpaceOnUse'}),reveal=svgEl('path',{class:'note-link-reveal',pathLength:'1'});
            if(entrance)reveal.style.animationDuration='120ms';mask.append(reveal);links.append(mask);
            const line=svgPath('','note-link',links);line.setAttribute('mask','url(#note-link-mask)');
            const dot=(kind,r)=>{const c=svgEl('circle',{class:kind,r});links.append(c);return c;};
            connection={id:active.id,below,a,b,from,reverse,line,mask,reveal,startDot:dot('note-link-start',2),endDot:dot('note-link-end',3)};updateConnection();
          };
          const inBridge=(anchors,box,x,y)=>{
            if(!box)return false;y+=scrollY;
            return hitRects(anchors).some(a=>{
              if(a.bottom<scrollY||a.top>scrollY+innerHeight)return false;
              let low=0,high=1;
              const clip=(s,e)=>{if(s<0&&e<0)return false;if(s<0)low=Math.max(low,-s/(e-s));if(e<0)high=Math.min(high,s/(s-e));return low<=high;};
              const pad=6;
              return clip(x-a.left+pad,x-box.left+pad)&&clip(a.right-x+pad,box.right-x+pad)&&clip(y-a.top+pad,y-box.top+pad)&&clip(a.bottom-y+pad,box.bottom-y+pad);
            });
          };
          const layout=window.paperNoteLayout={
            invalidate(){hitCache=new WeakMap();},
            reverse(v){if(connection&&connection.reverse!==v){connection.reverse=v;updateConnection();}},
            connectionEnd:()=>connection?.end,
            endEntrance(id){if(connection?.id===id&&connection.b.side==='floating'){links.replaceChildren();connection=null;}},
            rects,visible,place,rebuildWaves,decorate,inBridge,scrolled:updateConnection,
            hit(anchors,x,y,precise=false){y+=scrollY;return hitRects(anchors).some(r=>x>=r.left&&x<=r.right&&(y>=r.top&&y<=r.bottom||!precise&&y>=r.bottom+2&&y<=r.bottom+6));}
          };

          // 3. Note cards, overlap picker & closing document summary
          const menu=document.getElementById('annotation-menu'),layer=el('div');layer.id='reader-note-layer';document.body.append(layer);
          const records=new Map();let active=null,editing=null,sidebar=true,reverse=false,queued=false,restingDirty=true,displayed=null,pointer=null,lastStatus='已保存';
          const send=v=>window.webkit.messageHandlers.reader.postMessage({...v,paperID:document.body.dataset.paperId});
          const normalize=a=>a.map(p=>({key:p.key,target:p.target,text:p.text,start:p.start??p.range?.[0],end:p.end??p.range?.[1]}));
          const same=(a,b)=>JSON.stringify(normalize(a))===JSON.stringify(normalize(b));
          const body=e=>{if(e.html){e.content.innerHTML=e.html;e.content.style.whiteSpace='normal';}else{e.content.textContent=e.markdown||'点击添加笔记';e.content.style.whiteSpace='pre-wrap';}e.summary.textContent=e.html?[...e.content.children].map(n=>n.textContent).join(' '):e.markdown||'点击添加笔记';};
          const undock=()=>{if(menu.classList.contains('note-docked')){document.body.append(menu);menu.classList.remove('note-docked');menu.hidden=true;}};
          const flush=()=>send({kind:'noteFlush'});
          const store=e=>{e.markdown=e.input.value;e.html='';e.status.textContent='保存中…';send({kind:'noteChange',id:e.id,anchors:e.anchors,markdown:e.markdown});};
          const finish=()=>{
            closeChoices();
            const e=records.get(editing);if(e){e.emergeAnimation?.cancel();e.entrance=false;if(e.input.value!==e.markdown)store(e);e.card.classList.remove('editing-live');e.input.classList.add('note-hidden');e.footer.classList.add('note-hidden');e.content.classList.remove('note-hidden');e.tabs.classList.add('note-hidden');body(e);flush();}
            if(e?.card.contains(document.activeElement))document.activeElement.blur();
            if(e)selection.editingChanged?.(e.id,false);
            editing=null;active=null;undock();selection.clear();
            if(e&&!e.markdown.trim()&&!e.persisted){e.editor?.destroy();e.card.remove();records.delete(e.id);}schedule();
          };
          const activate=(id,edit=false,backwards=false)=>{
            if(editing&&editing!==id){if(!edit)return;finish();}
            const e=records.get(id);if(!e)return;
            if(choiceOwner&&choiceOwner!==e)closeChoices();
            if(!edit&&active===id){reverse=backwards;layout.reverse(backwards);return;}
            active=id;e.previewBox=null;reverse=backwards;
            if(edit){
              e.entrance=editing!==id;if(e.entrance)selection.editingChanged?.(id,true);e.needsFocus=true;editing=id;e.tabs.classList.remove('note-hidden');e.footer.classList.remove('note-hidden');e.card.classList.add('editing-live');e.input.classList.remove('note-hidden');e.content.classList.add('note-hidden');
              selection.restore(e.anchors);menu.classList.add('note-docked');e.card.prepend(menu);menu.hidden=false;window.paperAnnotationMenu.refresh();
              if(!e.editor)e.editor=PaperNoteEditor.create(e.input,e.markdown,()=>store(e),finish);
              e.input.value=e.markdown;if(e.html)e.editor.preview(e.markdown,e.html);e.input.focus({preventScroll:true});
            }
            schedule(false);
          };
          const leave=()=>{cancelCrossing();if(active&&!editing){active=null;schedule(false);}};
          const button=(text,handler,label=text)=>{const b=el('button','',{'aria-label':label});b.type='button';b.textContent=text;b.onclick=ev=>{ev.stopPropagation();handler();};return b;};
          const choices=el('div','',{role:'menu','aria-label':'重叠笔记'});choices.id='reader-note-choices';choices.popover='manual';
          let choiceOwner=null;
          const closeChoices=(refocus=false)=>{if(!choiceOwner)return;const trigger=choiceOwner.choices;choiceOwner=null;trigger.setAttribute('aria-expanded','false');if(choices.matches(':popover-open'))choices.hidePopover();if(refocus)trigger.focus({preventScroll:true});};
          choices.addEventListener('beforetoggle',ev=>{if(ev.newState==='closed'&&choiceOwner){choiceOwner.choices.setAttribute('aria-expanded','false');choiceOwner=null;}});
          const focusChoice=row=>{row.focus({preventScroll:true});if(row.offsetTop<choices.scrollTop)choices.scrollTop=row.offsetTop;else if(row.offsetTop+row.offsetHeight>choices.scrollTop+choices.clientHeight)choices.scrollTop=row.offsetTop+row.offsetHeight-choices.clientHeight;};
          const openChoices=e=>{
            if(choiceOwner===e){closeChoices(true);return;}closeChoices();
            const candidates=(e.choiceIDs||[]).map(id=>records.get(id)).filter(Boolean);if(candidates.length<2)return;
            const rows=candidates.map((item,i)=>{
              const title=(i+1)+' · '+(item.dimensionTitle||'笔记'),excerpt=item.summary.textContent.replace(/\s+/g,' ').trim().slice(0,75);
              const row=button(title,()=>{const edit=!!editing;closeChoices();activate(item.id,edit,true);if(!edit){item.focusChoices=true;schedule(false);}},excerpt?title+'，'+excerpt:title);
              row.setAttribute('role','menuitemradio');row.setAttribute('aria-checked',String(item.id===e.id));row.tabIndex=-1;
              if(excerpt){const small=el('small');small.textContent=excerpt;row.append(small);}return row;
            });
            choices.replaceChildren(...rows);e.card.append(choices);choiceOwner=e;e.choices.setAttribute('aria-expanded','true');
            choices.style.removeProperty('max-height');choices.showPopover();
            const anchor=e.choices.getBoundingClientRect(),box=choices.getBoundingClientRect(),gap=6,edge=8;
            const below=innerHeight-anchor.bottom-edge-gap,above=anchor.top-edge-gap,down=box.height<=below||below>=above,height=Math.max(1,Math.min(box.height,down?below:above));
            choices.style.maxHeight=height+'px';choices.style.left=Math.max(edge,Math.min(anchor.left,innerWidth-box.width-edge))+'px';choices.style.top=(down?anchor.bottom+gap:anchor.top-gap-height)+'px';
            focusChoice(rows[candidates.indexOf(e)]);
          };
          choices.addEventListener('keydown',ev=>{
            const rows=[...choices.children],index=rows.indexOf(document.activeElement);
            if(ev.key==='Escape'){ev.preventDefault();ev.stopPropagation();closeChoices(true);return;}
            if(ev.key==='Tab'){closeChoices(true);return;}
            if(ev.key==='Enter'||ev.key===' '){ev.preventDefault();ev.stopPropagation();rows[index]?.click();return;}
            const next={ArrowDown:(index+1)%rows.length,ArrowUp:(index-1+rows.length)%rows.length,Home:0,End:rows.length-1}[ev.key];
            if(next!==undefined){ev.preventDefault();ev.stopPropagation();focusChoice(rows[next]);}
          });
          const choiceTrigger=e=>{
            const b=button('',()=>openChoices(e),'切换重叠笔记');b.className='note-choice-trigger note-hidden';
            b.setAttribute('aria-haspopup','menu');b.setAttribute('aria-expanded','false');b.setAttribute('aria-controls',choices.id);
            b.onkeydown=ev=>{if(ev.key==='ArrowDown'||ev.key==='ArrowUp'){ev.preventDefault();openChoices(e);}};return b;
          };
          const icons={source:'\#(iconSVG(.source))',citation:'\#(iconSVG(.citation))',delete:'\#(iconSVG(.delete))'};
          const iconButton=(icon,label,handler)=>{
            let releases=[];const cancelRelease=()=>{for(const a of releases)a.cancel();releases=[];};
            const b=button('',()=>{cancelRelease();if(!reduced())releases=layers.map(l=>l.animate([{transform:'var(--ink-press)'},{transform:'var(--ink-rest, none)'}],{duration:190,easing:'cubic-bezier(.2,.8,.3,1)'}));handler();},label);
            b.title=label;b.className='note-icon-button';b.innerHTML=icons[icon];
            const layers=[...b.querySelectorAll('.ink-motion')];
            b.onpointerdown=cancelRelease;b.onkeydown=ev=>{if(ev.key===' '||ev.key==='Enter'){cancelRelease();b.dataset.keyPress='';}};
            b.onkeyup=b.onblur=()=>{delete b.dataset.keyPress;};return b;
          };
          const scrollToAnchor=anchors=>{const first=anchors[0],target=selection.rangesFor(first)[0];(document.getElementById('block-'+first.key)||target?.startContainer?.parentElement)?.scrollIntoView({block:'center',inline:'nearest'});};
          const make=note=>{
            const e={...note,persisted:false};e.card=el('article','reader-note-card',{'aria-label':e.dimensionTitle||'阅读笔记'});e.card.hidden=true;e.card.dataset.noteId=e.id;e.card.tabIndex=0;
            const header=el('header'),title=el('strong');title.textContent=e.dimensionTitle||'笔记';header.append(title);
            e.choices=choiceTrigger(e);e.tabs=el('span','note-hidden');e.tabs.textContent='Markdown';header.append(e.choices,e.tabs);
            header.append(iconButton('source','定位笔记原文',()=>{scrollToAnchor(e.anchors);schedule();}));
            header.append(iconButton('delete','删除笔记',()=>{const id=e.id;finish();send({kind:'noteDelete',id});e.editor?.destroy();e.card.remove();records.delete(id);showUndo();schedule();}));
            e.input=el('div','note-editor note-hidden');
            e.input.oninput=ev=>{if(ev.target===e.input)store(e);};
            e.input.onkeydown=ev=>{if((ev.metaKey||ev.ctrlKey)&&ev.key==='Enter'){ev.preventDefault();finish();}if(ev.key==='Escape'){ev.preventDefault();ev.stopPropagation();finish();}};
            e.summary=el('div','note-summary');e.content=el('div','note-content',{'aria-label':'笔记预览'});
            PaperNoteEditor.bindPassages(e.card,passage=>send({kind:'notePreviewPassage',id:e.id,passage}));
            e.footer=el('footer','note-hidden');e.status=el('button');e.status.type='button';e.status.textContent=lastStatus;e.status.onclick=flush;
            const insert=iconButton('citation','引用阅读笔记',()=>{if(editing===e.id&&e.editor)send({kind:'noteInsertPassage',id:e.id,anchors:e.anchors,markdown:e.input.value,from:e.editor.selectionStart,to:e.editor.selectionEnd});});
            const done=button('完成',finish);done.className='note-done';e.footer.append(e.status,insert,done);e.card.append(header,e.input,e.content,e.summary,e.footer);
            e.card.addEventListener('mouseenter',()=>{cancelCrossing();if(!choiceOwner&&!editing&&(active!==e.id||!reverse))activate(e.id,false,true);});
            e.card.addEventListener('focusin',()=>{if(!editing&&(active!==e.id||!reverse))activate(e.id,false,true);});
            e.card.addEventListener('click',ev=>{if(ev.target.closest('button,.note-editor,a,summary,#reader-note-choices,#annotation-menu'))return;if(editing!==e.id)activate(e.id,true,true);});
            e.card.addEventListener('keydown',ev=>{if(ev.target===e.card&&(ev.key==='Enter'||ev.key===' ')){ev.preventDefault();activate(e.id,true,true);}});
            body(e);layer.append(e.card);records.set(e.id,e);return e;
          };
          const showUndo=()=>{let b=document.getElementById('reader-note-undo');if(!b){b=button('笔记已删除 · 撤销',()=>{send({kind:'noteUndo'});b.remove();});b.id='reader-note-undo';document.body.append(b);}};
          const bySection=new Map(),sectionKey=a=>selection.sectionKey?.(a)??a.key;
          const show=(e,pos,documentTop)=>{
            e.card.hidden=!pos;if(!pos)return;
            e.card.classList.toggle('compact',pos.height<300);e.card.dataset.placement=pos.side;
            e.card.classList.toggle('at-top',pos.clip==='top');e.card.classList.toggle('at-bottom',pos.clip==='bottom');
            Object.assign(e.card.style,{position:pos.fixed?'fixed':'absolute',left:pos.left+'px',top:documentTop+'px',width:pos.width+'px',height:pos.height+'px',maxHeight:pos.height+'px'});
          };
          const restoreSlot=e=>{e.previewBox=null;e.card.classList.remove('active');show(e,e.slot,e.slot?.top);};
          const arrangeSlots=()=>{
            bySection.clear();const occupied=[];
            const index=new Map([...root.querySelectorAll('[data-key]')].map((s,i)=>[s.dataset.key,i]));
            const items=[...records.values()].sort((a,b)=>(index.get(sectionKey(a.anchors[0]))??Infinity)-(index.get(sectionKey(b.anchors[0]))??Infinity));
            for(const e of items){
              for(const key of new Set(e.anchors.map(sectionKey))){if(!bySection.has(key))bySection.set(key,[]);bySection.get(key).push(e);}
              const slot=sidebar?null:layout.place(e.anchors,168,false,occupied,true);
              if(slot)occupied.push(slot);
              e.slot=slot?{...slot,top:slot.top+scrollY}:null;
              if(e.id!==active)restoreSlot(e);
            }
            layout.rebuildWaves(items);
          };
          const arrange=()=>{
            queued=false;const entry=records.get(active);
            if(restingDirty){restingDirty=false;arrangeSlots();}
            else if(displayed&&displayed!==entry)restoreSlot(displayed);
            displayed=entry;let pos=null;
            if(entry){
              const e=entry,isEditor=editing===e.id;e.card.classList.add('active');
              const measure=w=>{e.card.hidden=false;e.card.style.width=w+'px';e.card.style.height='auto';e.card.style.maxHeight='none';return Math.max(e.slot?168:100,e.card.offsetHeight);};
              const slot=e.slot,top=slot?slot.top-scrollY:0;
              if(!isEditor&&slot&&top<innerHeight&&top+slot.height>0){
                const clipped=top<0||top+slot.height>innerHeight,height=Math.min(measure(slot.width),420,clipped?innerHeight:innerHeight-top);
                pos={...slot,top:clipped?Math.max(0,Math.min(top,innerHeight-height)):top,height,clip:clipped?(top<0?'top':'bottom'):null};
              }else{
                pos=layout.place(e.anchors,isEditor?420:measure,sidebar,[]);
                if(!pos&&isEditor)pos={left:Math.max(16,innerWidth-366),top:16,width:350,height:Math.min(420,innerHeight-32),side:'floating'};
              }
              if(pos){
                pos.fixed=isEditor;const documentTop=pos.top+(isEditor?0:scrollY);show(e,pos,documentTop);
                e.previewBox=isEditor?null:{left:pos.left,top:documentTop,right:pos.left+pos.width,bottom:documentTop+pos.height,side:pos.side};
              }else{restoreSlot(e);active=null;displayed=null;}
            }
            const opening=!!entry?.entrance;layout.decorate(displayed,pos,opening?false:reverse,opening);
            if(opening&&pos){entry.entrance=false;emerge(entry,pos);}
            if(entry?.needsFocus&&pos){entry.needsFocus=false;entry.input.focus({preventScroll:true});}
            if(entry?.focusChoices&&pos){entry.focusChoices=false;entry.choices.focus({preventScroll:true});}
            const crossing=pendingCrossing;pendingCrossing=null;
            if(crossing&&entry?.id===crossing.id&&!editing)cross(entry,crossing.x,crossing.y,crossing.previous);
          };
          const emerge=(e,pos)=>{
            e.emergeAnimation?.cancel();if(reduced()){layout.endEntrance(e.id);return;}
            const point=layout.connectionEnd(),floating=pos.side==='floating';
            const x=point?point.x-pos.left:pos.width/2,y=point?point.y-pos.top:0;
            e.card.style.transformOrigin=Math.max(0,Math.min(pos.width,x))+'px '+Math.max(0,Math.min(pos.height,y))+'px';
            e.card.style.willChange='transform,opacity';
            const animation=e.card.animate([
              {transform:'translateY(-2px) scale('+(floating?'.12,.08':'.88,.76')+')',opacity:floating?0:.85,offset:0},
              {transform:'translateY(-2px) scale(1.035,.975)',opacity:1,offset:.55},
              {transform:'translateY(-2px) scale(.988,1.015)',opacity:1,offset:.79},
              {transform:'translateY(-2px) scale(1,1)',opacity:1,offset:1}
            ],{duration:360,delay:floating?80:40,fill:'backwards',easing:'cubic-bezier(.22,.7,.25,1)'});
            e.emergeAnimation=animation;animation.id='note-emerge';
            const release=()=>{if(e.emergeAnimation!==animation)return;e.card.style.willChange='';e.card.style.transformOrigin='';e.emergeAnimation=null;layout.endEntrance(e.id);};
            animation.finished.then(release,release);
          };
          function schedule(full=true){if(full)restingDirty=true;if(queued)return;queued=true;const run=()=>{cancelAnimationFrame(frame);clearTimeout(timer);arrange();};const frame=requestAnimationFrame(run),timer=setTimeout(run,32);}
          const begin=()=>{
            const anchors=normalize(selection.parts());if(!anchors.length)return;
            const e=[...records.values()].find(item=>same(item.anchors,anchors))||make({id:crypto.randomUUID().toUpperCase(),anchors,markdown:'',html:''});activate(e.id,true);
          };
          const hits=(target,x,y,precise=false)=>(bySection.get(target.closest?.('[data-key]')?.dataset.key)||[]).filter(e=>layout.hit(e.anchors,x,y,precise));
          const setChoices=matches=>{
            const ids=matches.map(e=>e.id);
            for(const [index,e] of matches.entries()){
              if(e.choiceIDs?.length===ids.length&&ids.every((id,i)=>e.choiceIDs[i]===id))continue;
              e.choiceIDs=ids;e.choices.classList.toggle('note-hidden',ids.length<2);
              e.choices.textContent=(index+1)+' / '+ids.length;e.choices.setAttribute('aria-label','切换重叠笔记，当前第 '+(index+1)+' 条，共 '+ids.length+' 条');
            }
          };
          document.addEventListener('pointerdown',ev=>{
            if(choiceOwner&&!choices.contains(ev.target)&&!choiceOwner.choices.contains(ev.target))closeChoices();
            pointer={x:ev.clientX,y:ev.clientY,note:active};
            if(appendixEditor?.editor&&!appendix.contains(ev.target))appendixEditor.finish();
            if(ev.target.closest('.reader-note-card,#annotation-menu'))return;
            if(editing)finish();
          },true);
          root.addEventListener('click',ev=>{
            if(!pointer||Math.hypot(ev.clientX-pointer.x,ev.clientY-pointer.y)>4||!getSelection().isCollapsed)return;
            if(restingDirty){restingDirty=false;arrangeSlots();}
            let matches=hits(ev.target,ev.clientX,ev.clientY,true);if(!matches.length)matches=hits(ev.target,ev.clientX,ev.clientY);
            setChoices(matches);
            if(matches.length){ev.preventDefault();ev.stopImmediatePropagation();activate((matches.find(e=>e.id===pointer.note)||matches[0]).id,true);return;}
            const marks=selection.projectedMarks();
            for(const mark of marks){
              const parts=normalize(mark.parts.map(p=>({...p,key:mark.key}))),hit=parts.find(p=>layout.hit([p],ev.clientX,ev.clientY,true));if(!hit)continue;
              const stroke=mark.stroke?marks.filter(m=>m.stroke===mark.stroke):[mark];
              const anchors=stroke.flatMap(m=>normalize(m.parts.map(p=>({...p,key:m.key}))).filter(p=>m.target||p.target===hit.target));
              ev.preventDefault();ev.stopImmediatePropagation();
              const e=[...records.values()].find(item=>same(item.anchors,anchors))||make({id:crypto.randomUUID().toUpperCase(),anchors,markdown:'',html:''});activate(e.id,true);return;
            }
          },true);
          let pendingCrossing=null,crossingTimer=null,lastPoint=null,scrollCheck=false;
          const cancelCrossing=()=>{clearTimeout(crossingTimer);crossingTimer=null;pendingCrossing=null;};
          const cross=(e,x,y,prev)=>{
            if(!layout.inBridge(e.anchors,e.previewBox,x,y)){leave();return;}
            if(e.previewBox?.side==='floating')return;
            const dir=(e.previewBox.side==='right'?1:-1)*(reverse?-1:1);
            if(prev&&(x-prev.x)*dir<-2){leave();return;}
            if(!crossingTimer||prev&&(x-prev.x)*dir>0){clearTimeout(crossingTimer);crossingTimer=setTimeout(leave,160);}
          };
          const track=(target,x,y,prev,scrolled=false)=>{
            const card=target?.closest?.('.reader-note-card');
            if(card){cancelCrossing();if(active!==card.dataset.noteId||!reverse)activate(card.dataset.noteId,false,true);return;}
            const matches=target?hits(target,x,y):[];
            if(matches.length){cancelCrossing();const e=matches.find(m=>m.id===active)||matches[0];setChoices(matches);if(active!==e.id)activate(e.id);else if(reverse){reverse=false;layout.reverse(false);}return;}
            const e=records.get(active);if(!e||scrolled){leave();return;}
            if(!e.previewBox&&queued){pendingCrossing={id:e.id,x,y,previous:prev};return;}
            cross(e,x,y,prev);
          };
          document.addEventListener('pointermove',ev=>{if(choiceOwner||editing||appendixEditor?.editor||ev.buttons||ev.pointerType==='touch')return;const x=ev.clientX,y=ev.clientY,prev=lastPoint;lastPoint={x,y};track(ev.target,x,y,prev);});
          document.addEventListener('mouseleave',()=>{lastPoint=null;if(!choiceOwner)leave();});
          document.addEventListener('keydown',ev=>{if(ev.key==='Escape'&&active)finish();});
          let resizeTimer=null;
          const resized=()=>{clearTimeout(resizeTimer);resizeTimer=null;closeChoices();layout.invalidate();schedule();};
          const onResize=()=>{closeChoices();layout.invalidate();if(!records.size&&!active)return;clearTimeout(resizeTimer);resizeTimer=setTimeout(()=>{resizeTimer=null;schedule();},48);};
          window.addEventListener('resize',onResize);
          document.addEventListener('scroll',()=>{
            closeChoices();layout.scrolled();
            if(lastPoint&&!editing&&!scrollCheck){scrollCheck=true;requestAnimationFrame(()=>{scrollCheck=false;if(!lastPoint||editing)return;const {x,y}=lastPoint;track(document.elementFromPoint(x,y),x,y,null,true);});}
          },{passive:true});
          new ResizeObserver(onResize).observe(root);document.fonts?.ready.then(resized);document.fonts?.addEventListener('loadingdone',resized);

          let appendix=null,appendixEditor=null;
          const summary=(id,source,html)=>{
            if(appendix&&appendix.dataset.noteId!==id){appendixEditor.destroy();appendix.remove();appendix=null;appendixEditor=null;}
            if(!id)return;
            if(!appendix){
              appendix=el('article','',{'aria-label':'文末总结'});appendix.id='reader-document-summary';appendix.lang='zh-Hans';appendix.dataset.noteId=id;
              const head=el('header'),title=el('strong'),tools=el('span');title.textContent='文末总结';
              const retry=button('保存失败，重试',flush,'重试保存阅读笔记');retry.hidden=!lastStatus.startsWith('保存失败');
              tools.append(retry,iconButton('citation','引用阅读笔记',()=>{const e=appendixEditor.editForCitation();if(e)send({kind:'noteInsertPassage',id,anchors:[],markdown:e.value,from:e.selectionStart,to:e.selectionEnd});}));
              head.append(title,tools);const prose=el('div','note-prose');appendix.append(head,prose);root.after(appendix);
              appendixEditor=PaperNoteEditor.attachSummary(prose,markdown=>send({kind:'noteChange',id,anchors:[],markdown}),a=>{if(!a)flush();});
              PaperNoteEditor.bindPassages(appendix,passage=>send({kind:'notePreviewPassage',id,passage}));
            }
            appendixEditor.update(source,html);
          };
          window.paperNotes={
            summary,
            openDraft(note){if(!note.anchors?.some(a=>selection.rangesFor(a).length))return;const e=records.get(note.id)||make(note);if(editing!==e.id)activate(e.id,true);},
            begin:selection.beginNote??begin,editing:()=>!!editing||!!appendixEditor?.editor,preservingSelection:()=>!!editing||!!appendixEditor?.editor,
            sidebar(open){if(sidebar!==open){sidebar=open;resized();}},
            sync(notes){
              let changed=false;const ids=new Set(notes.map(n=>n.id));
              for(const [id,e] of records)if(e.persisted&&!ids.has(id)&&editing!==id){e.editor?.destroy();e.card.remove();records.delete(id);changed=true;}
              for(const note of notes){let e=records.get(note.id);if(!e){e=make(note);changed=true;}e.persisted=true;
                if(e.anchors!==note.anchors&&!same(e.anchors,note.anchors)){e.anchors=note.anchors;changed=true;}
                if(editing===e.id)continue;
                if(e.markdown!==note.markdown||(note.html&&note.html!==e.html)){e.markdown=note.markdown;e.html=note.html||'';body(e);changed=true;}
              }if(changed)schedule();
            },
            preview(id,source,html){if(appendix?.dataset.noteId===id){appendixEditor.update(source,html);return;}const e=records.get(id);if(!e||e.markdown!==source)return;e.html=html;e.content.style.whiteSpace='normal';body(e);e.editor?.preview(source,html);if(active===id&&!editing)schedule(false);},
            previewError(id){const e=records.get(id);if(e){e.content.textContent=e.markdown;e.status.textContent='预览失败，源码已保留';}},
            saved(status){lastStatus=status;for(const e of records.values())e.status.textContent=status;const retry=appendix?.querySelector('button[aria-label="重试保存阅读笔记"]');if(retry)retry.hidden=!status.startsWith('保存失败');},
            insertPassage(id,source,from,to,markdown){return appendix?.dataset.noteId===id?appendixEditor.editor?.insertPassage(source,from,to,markdown):editing===id&&records.get(id)?.editor?.insertPassage(source,from,to,markdown);},
            open(id,edit,reveal=true){const e=records.get(id);if(!e)return false;if(reveal)scrollToAnchor(e.anchors);activate(id,edit);return true;},
            reset(){
              if(editing)finish();else selection.clear();closeChoices();cancelCrossing();
              for(const e of records.values()){e.emergeAnimation?.cancel();e.editor?.destroy();e.card.remove();}
              records.clear();bySection.clear();active=null;displayed=null;pointer=null;lastPoint=null;
              document.getElementById('reader-note-undo')?.remove();window.paperNoteLift.clear();layout.invalidate();schedule();
            },
            finish,layout:schedule
          };
        })();
        """#
}
