import Foundation

/// Runs only in WKContentWorld.defaultClient; paper HTML cannot invoke or replace this bridge.
enum HTMLReaderScript {
    static let source =
        HTMLSelectionScript.source + HTMLAnnotationMenuScript.source + WebCanvasSupport.noteBundleScript
        + HTMLImagePreviewScript.source + #"""
            (()=>{
              const send=v=>window.webkit.messageHandlers.reader.postMessage(v),root=document.getElementById('reader');
              if(!root)return;
              let lastKey=null,queued=false,refPeek=null,refPeekTimer=null;
              const visible=new Set();
              const report=()=>{
                queued=false;
                const candidates=[...visible].filter(e=>e.getBoundingClientRect().bottom>0).sort((a,b)=>Math.abs(a.getBoundingClientRect().top)-Math.abs(b.getBoundingClientRect().top));
                const key=candidates[0]?.dataset.key;
                if(key&&key!==lastKey){lastKey=key;send({kind:'position',key});}
              };
              const queue=()=>{if(!queued){queued=true;requestAnimationFrame(report);}};
              const observer=new IntersectionObserver(entries=>{for(const e of entries)e.isIntersecting?visible.add(e.target):visible.delete(e.target);queue();});
              const observe=()=>root.querySelectorAll(':scope > section').forEach(e=>observer.observe(e));
              observe();
              document.addEventListener('scroll',queue,{passive:true});
              document.addEventListener('error',ev=>{if(ev.target.tagName==='IMG')send({kind:'imageError'});},true);
              const hideRefPeek=()=>{clearTimeout(refPeekTimer);if(refPeek){refPeek.remove();refPeek=null;}};
              const showRefPeek=(link,target)=>{
                hideRefPeek();
                const clone=(target.closest?.('figure, table, li, .equation, p, section')||target).cloneNode(true);
                clone.querySelectorAll?.('[id]').forEach(e=>e.removeAttribute('id'));
                const box=document.createElement('div');box.id='pr-ref-peek';
                Object.assign(box.style,{position:'fixed',zIndex:'9999',maxWidth:'420px',maxHeight:'260px',overflow:'auto',padding:'10px 12px',borderRadius:'10px',background:'var(--paper-surface, #fffdf8)',color:'var(--paper-ink, #292822)',border:'1px solid var(--paper-line, #dfddd3)',boxShadow:'0 8px 24px rgba(0,0,0,0.14)',fontSize:'13px',lineHeight:'1.5'});
                box.appendChild(clone);document.body.appendChild(box);
                const r=link.getBoundingClientRect(),b=box.getBoundingClientRect();
                box.style.top=(r.bottom+8+b.height<=innerHeight?r.bottom+8:Math.max(8,r.top-b.height-8))+'px';
                box.style.left=Math.min(Math.max(8,r.left),Math.max(8,innerWidth-b.width-8))+'px';
                box.addEventListener('mouseenter',()=>clearTimeout(refPeekTimer));
                box.addEventListener('mouseleave',()=>{refPeekTimer=setTimeout(hideRefPeek,180);});
                refPeek=box;
              };
              document.addEventListener('click',ev=>{
                const link=ev.target.closest?.('a[href]');if(!link)return;ev.preventDefault();
                const href=link.getAttribute('href');
                if(href.startsWith('#')){hideRefPeek();const t=document.getElementById(href.slice(1));if(t)t.scrollIntoView({block:'center',behavior:'instant'});else send({kind:'missingLink'});}
                else send({kind:'externalLink',url:href});
              });
              document.addEventListener('mouseover',ev=>{
                const link=ev.target.closest?.('a[href^="#"]');if(!link||(refPeek&&refPeek.contains(link)))return;
                const id=link.getAttribute('href')?.slice(1),target=id&&document.getElementById(id);if(!target)return;
                clearTimeout(refPeekTimer);refPeekTimer=setTimeout(()=>showRefPeek(link,target),240);
              });
              document.addEventListener('mouseout',ev=>{if(!ev.target.closest?.('a[href^="#"]'))return;clearTimeout(refPeekTimer);refPeekTimer=setTimeout(hideRefPeek,180);});
              document.addEventListener('scroll',hideRefPeek,{passive:true});
              document.addEventListener('keydown',ev=>{if(ev.key==='Escape')hideRefPeek();});
              window.paperReader={
                append(html,expectedPaperID){
                  if(document.body.dataset.paperId!==expectedPaperID)return;
                  for(const e of new DOMParser().parseFromString(html,'text/html').body.children){
                    if(e.tagName!=='SECTION'||!e.dataset.key||document.getElementById(e.id))continue;
                    root.insertBefore(document.importNode(e,true),document.getElementById('translation-draft'));
                    const draft=document.getElementById('translation-draft');if(draft?.firstElementChild?.dataset.draftKey===e.dataset.key)draft.remove();
                  }
                  observe();window.paperSelection.refresh();
                },
                draft(html,expectedPaperID){
                  if(document.body.dataset.paperId!==expectedPaperID)return;
                  let draft=document.getElementById('translation-draft');
                  if(!html){draft?.remove();return;}
                  const parsed=new DOMParser().parseFromString(html,'text/html'),key=parsed.body.firstElementChild?.dataset.draftKey;
                  if(!key)return;
                  if(document.getElementById('block-'+key)){draft?.remove();return;}
                  if(!draft){draft=document.createElement('div');draft.id='translation-draft';root.appendChild(draft);}
                  draft.replaceChildren(...[...parsed.body.children].map(e=>document.importNode(e,true)));
                },
                jump(key){document.getElementById('block-'+key)?.scrollIntoView({block:'start',behavior:'instant'});},
                highlights(marks){window.paperSelection.highlights(marks);},
                clearSelection(){window.paperSelection.clear();}
              };
            })();
            """#
}
