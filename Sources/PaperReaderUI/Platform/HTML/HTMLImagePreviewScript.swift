import Foundation

/// Ephemeral image presentation; original nodes and persisted reading geometry remain intact.
enum HTMLImagePreviewScript {
    static let source = #"""
        (()=>{
          const style=document.createElement('style');style.textContent=`
            #reader-image-preview{position:fixed;z-index:10000;inset:0;margin:0;padding:0;border:0;width:100vw;height:100dvh;max-width:none;max-height:none;background:transparent;overflow:hidden;color:#faf8f3;overscroll-behavior:contain;contain:layout style}
            #reader-image-preview .preview-backdrop{position:absolute;inset:0;background:rgba(23,21,19,.64);-webkit-backdrop-filter:blur(8px);backdrop-filter:blur(8px);opacity:0;will-change:opacity;transform:translateZ(0)}
            #reader-image-preview .preview-image{position:absolute;margin:0;padding:0;border:0;max-width:none;max-height:none;object-fit:contain;background:white;transform-origin:0 0;will-change:transform;box-shadow:0 12px 48px #0004;cursor:zoom-out;user-select:none;-webkit-user-select:none}
            #reader-image-preview .preview-tools{position:absolute;z-index:1;top:max(16px,env(safe-area-inset-top));right:max(20px,env(safe-area-inset-right));display:flex;gap:10px;opacity:0}
            #reader-image-preview button{float:none;border:1px solid #ffffff35;border-radius:10px;background:#faf8f3;color:#544338;padding:9px 15px;font:500 14px/1.3 system-ui;cursor:pointer}
            #reader-image-preview .preview-title{position:absolute;top:max(23px,env(safe-area-inset-top));left:16px;max-width:24%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:white;font:600 15px/1.35 system-ui}
            #reader-image-preview .preview-viewport{position:absolute;inset:68px 12px 12px;overflow:auto;overscroll-behavior:contain;touch-action:pan-x pan-y;border-radius:4px}
            #reader-image-preview .preview-plane{display:grid;place-items:center;min-width:100%;width:max-content;min-height:100%}
            #reader-image-preview .preview-plane>.preview-image{position:static;display:block}
            #reader-image-preview[data-details] .preview-tools{right:max(12px,env(safe-area-inset-right));gap:6px}
            #reader-image-preview[data-details] button{min-height:44px;padding:6px 10px}
            #reader-image-preview[data-details]:not([data-zoomed]) .preview-image{cursor:zoom-in}
            @media(max-width:380px){#reader-image-preview .preview-title{max-width:18%;left:8px}#reader-image-preview[data-details] button{padding:6px}}
            @media(max-width:320px){#reader-image-preview .preview-title{display:none}}
            #reader-image-preview button:hover{background:#e9dfd0}#reader-image-preview button:focus-visible{outline:3px solid #e6b68e;outline-offset:3px}
          `;document.head.append(style);
          let active=null,gesture=null;
          const reduced=()=>matchMedia('(prefers-reduced-motion:reduce)').matches;
          const stop=s=>{for(const a of s.animations)a.cancel();s.animations=[];};
          const settle=s=>{s.large.style.transform='none';s.shade.style.opacity='1';s.tools.style.opacity='1';};
          const animate=(s,node,frames,duration)=>{
            const a=node.animate(frames,{duration,easing:'cubic-bezier(.22,.75,.25,1)',fill:'both'});s.animations.push(a);
            return new Promise(resolve=>{const t=setTimeout(resolve,duration+60);a.finished.then(()=>{clearTimeout(t);resolve();},()=>{clearTimeout(t);resolve();});});
          };
          const draw=(s,width,height)=>{
            s.large.style.width=width+'px';s.large.style.height=height+'px';
            const png=s.detail&&s.source.currentSrc.startsWith('data:image/png;');
            const density=Math.min(devicePixelRatio||1,4096/Math.max(width,height),png?s.source.naturalWidth/width:Infinity);
            s.large.width=Math.max(1,Math.ceil(width*density));s.large.height=Math.max(1,Math.ceil(height*density));
            const ctx=s.large.getContext('2d');ctx.fillStyle='#fff';ctx.fillRect(0,0,s.large.width,s.large.height);ctx.drawImage(s.source,0,0,s.large.width,s.large.height);
          };
          const fittedBox=s=>{
            const ratio=s.source.naturalWidth/s.source.naturalHeight,width=Math.max(1,Math.min(innerWidth-40,(innerHeight-112)*ratio)),height=width/ratio;
            return {left:(innerWidth-width)/2,top:72+(innerHeight-88-height)/2,width,height};
          };
          const fit=s=>{const box=fittedBox(s);s.box=box;s.large.style.left=box.left+'px';s.large.style.top=box.top+'px';draw(s,box.width,box.height);};
          const zoom=(s,enabled,point)=>{
            if(!s.detail||s.closing)return;
            stop(s);settle(s);s.zoomed=enabled;s.dialog.toggleAttribute('data-zoomed',enabled);s.viewport.hidden=!enabled;
            s.detail.setAttribute('aria-pressed',String(enabled));s.detail.textContent=enabled?'适合窗口':'放大细节';
            if(enabled){
              const width=Math.max(s.box.width*2,Math.min(s.source.naturalWidth,4096)),height=width*s.source.naturalHeight/s.source.naturalWidth;
              s.plane.append(s.large);draw(s,width,height);
              s.viewport.scrollLeft=point?width*point.x-s.viewport.clientWidth/2:0;s.viewport.scrollTop=point?height*point.y-s.viewport.clientHeight/2:0;
            }else{s.dialog.insertBefore(s.large,s.tools);fit(s);}
          };
          const fromRect=(r,b)=>'translate('+(r.left-b.left)+'px,'+(r.top-b.top)+'px) scale('+(r.width/b.width)+','+(r.height/b.height)+')';
          const dispose=s=>{if(active!==s)return;active=null;stop(s);s.events.abort();s.source.style.visibility=s.visibility;s.dialog.remove();if(s.focus?.isConnected)s.focus.focus({preventScroll:true});};
          const close=async(quote=false)=>{
            const s=active;if(!s||s.closing)return;s.closing=true;
            const current=getComputedStyle(s.large).transform,opacity=getComputedStyle(s.shade).opacity;stop(s);
            const r=s.source.getBoundingClientRect(),canReturn=s.source.isConnected&&r.width>0&&r.height>0&&r.bottom>0&&r.top<innerHeight;
            if(!reduced()&&s.dialog.isConnected&&!s.zoomed){
              await Promise.all([
                animate(s,s.large,[{transform:current,opacity:1},{transform:canReturn?fromRect(r,s.box):current,opacity:canReturn?1:0}],170),
                animate(s,s.shade,[{opacity},{opacity:0}],170),
                animate(s,s.tools,[{opacity:getComputedStyle(s.tools).opacity},{opacity:0}],110)
              ]);
            }
            if(active!==s)return;dispose(s);if(quote&&s.source.isConnected)s.action(s.source);
          };
          const open=async(source,settings={})=>{
            if(!source.complete||!source.naturalWidth||!source.naturalHeight||active?.source===source)return;
            if(active)dispose(active);
            const started=performance.now(),mk=(t,c)=>{const e=document.createElement(t);if(c)e.className=c;return e;};
            const dialog=mk('div');dialog.id='reader-image-preview';dialog.setAttribute('role','dialog');dialog.setAttribute('aria-modal','true');dialog.setAttribute('aria-label',settings.title||'图片预览');dialog.tabIndex=-1;
            const shade=mk('div','preview-backdrop'),large=mk('canvas','preview-image'),tools=mk('div','preview-tools');
            large.setAttribute('role','img');large.setAttribute('aria-label',settings.title||source.alt||'论文图片');large.imageSource=source;
            const quote=mk('button'),dismiss=mk('button');quote.textContent=settings.actionLabel||'引用图片';quote.type='button';
            dismiss.textContent='关闭';dismiss.type='button';dismiss.setAttribute('aria-label','关闭放大图片');
            tools.append(quote,dismiss);dialog.append(shade,large,tools);
            const s={source,dialog,shade,large,tools,visibility:source.style.visibility,focus:settings.opener||document.activeElement,action:settings.onAction||(image=>window.paperSelection?.selectObject(image)),events:new AbortController(),animations:[],closing:false};active=s;
            if(settings.details){
              dialog.setAttribute('data-details','');
              if(settings.title){const title=mk('span','preview-title');title.textContent=settings.title;dialog.append(title);}
              const detail=mk('button');detail.type='button';detail.textContent='放大细节';detail.setAttribute('aria-pressed','false');tools.prepend(detail);
              const viewport=mk('div','preview-viewport'),plane=mk('div','preview-plane');viewport.hidden=true;viewport.append(plane);
              dialog.insertBefore(viewport,tools);Object.assign(s,{detail,viewport,plane,zoomed:false});
            }
            const origin=source.getBoundingClientRect();if(origin.width<=0||origin.height<=0){dispose(s);return;}
            fit(s);dialog.dataset.state='open';source.style.visibility='hidden';document.body.append(dialog);
            const opts={signal:s.events.signal};
            dismiss.addEventListener('click',()=>close(),opts);quote.addEventListener('click',()=>close(true),opts);
            s.detail?.addEventListener('click',()=>zoom(s,!s.zoomed),opts);
            dialog.addEventListener('click',ev=>{
              if(ev.detail&&gesture?.moved)return;
              if(ev.target===large&&s.detail){const r=large.getBoundingClientRect();zoom(s,!s.zoomed,{x:(ev.clientX-r.left)/r.width,y:(ev.clientY-r.top)/r.height});}
              else if([shade,large,dialog,s.viewport,s.plane].includes(ev.target))close();
            },opts);
            dialog.addEventListener('pointermove',ev=>ev.stopPropagation(),opts);
            for(const type of ['wheel','touchmove'])dialog.addEventListener(type,ev=>{if(!s.zoomed||!s.viewport.contains(ev.target))ev.preventDefault();ev.stopPropagation();},{...opts,passive:false});
            window.addEventListener('resize',()=>{
              if(s.closing)return;stop(s);
              if(s.zoomed){const v=s.viewport.getBoundingClientRect(),img=s.large.getBoundingClientRect();s.box=fittedBox(s);zoom(s,true,{x:(v.left+v.width/2-img.left)/img.width,y:(v.top+v.height/2-img.top)/img.height});}
              else fit(s);
              settle(s);
            },opts);
            let prepared=0;const setup=performance.now()-started;
            requestAnimationFrame(()=>{window.webkit?.messageHandlers?.reader?.postMessage({kind:'imagePreviewTiming',setup,prepared,frame:performance.now()-started});if(active===s&&!s.closing&&(!s.detail||!dialog.contains(document.activeElement)))dismiss.focus({preventScroll:true});});
            if(reduced()){s.shade.style.opacity='1';s.tools.style.opacity='1';return;}
            const opening=Promise.all([animate(s,large,[{transform:fromRect(origin,s.box)},{transform:'none'}],230),animate(s,shade,[{opacity:0},{opacity:1}],230),animate(s,tools,[{opacity:0},{opacity:1}],170)]);
            prepared=performance.now()-started;await opening;
            if(active===s&&!s.closing){settle(s);stop(s);}
          };
          const moved=ev=>Math.hypot(ev.clientX-gesture.x,ev.clientY-gesture.y)>4;
          document.addEventListener('pointerdown',ev=>{gesture={x:ev.clientX,y:ev.clientY,moved:false};},true);
          document.addEventListener('pointermove',ev=>{if(gesture&&ev.buttons&&moved(ev))gesture.moved=true;},true);
          document.addEventListener('click',ev=>{
            const image=ev.target.closest?.('#reader img');if(!image||ev.button!==0)return;
            if(ev.detail&&gesture&&(gesture.moved||moved(ev)))return;
            ev.preventDefault();ev.stopImmediatePropagation();open(image);
          },true);
          const navKeys=['ArrowLeft','ArrowRight','ArrowUp','ArrowDown','PageUp','PageDown','Home','End'];
          document.addEventListener('keydown',ev=>{
            if(!active)return;
            if(ev.key==='Escape'){ev.preventDefault();ev.stopImmediatePropagation();close();}
            else if(ev.key==='Tab'){ev.preventDefault();const btns=[...active.tools.querySelectorAll('button')],i=btns.indexOf(document.activeElement);btns[(i+(ev.shiftKey?-1:1)+btns.length)%btns.length].focus({preventScroll:true});}
            else if(active.zoomed&&navKeys.includes(ev.key)){
              ev.preventDefault();ev.stopImmediatePropagation();const p=active.viewport;
              if(ev.key==='Home')p.scrollTo(0,0);else if(ev.key==='End')p.scrollTo(p.scrollWidth,p.scrollHeight);
              else p.scrollBy(ev.key==='ArrowRight'?48:ev.key==='ArrowLeft'?-48:0,{ArrowDown:48,ArrowUp:-48,PageDown:p.clientHeight*.85,PageUp:-p.clientHeight*.85}[ev.key]||0);
            }else if(navKeys.includes(ev.key)||(ev.key===' '&&!active.tools.contains(document.activeElement)))ev.preventDefault();
          },true);
          window.paperImagePreview={open,close};
        })();
        """#
}
