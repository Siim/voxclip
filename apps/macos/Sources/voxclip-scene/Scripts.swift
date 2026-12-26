// JavaScript the helper injects. Kept in one place so a reviewer can read every line that touches the page.
//
// No script is ever run with evaluateJavaScript or callAsyncJavaScript: WebKit runs those as if the person had clicked,
// which gives the page a user gesture (the clipboard, pickers, pointer lock, sound). Instead `loop` (an isolated world,
// main frame) asks the helper for one job at a time through a reply-capable message handler that exists only in that
// world, and `bridge` (page world) runs the page's own `ready`, `init` and `seek` when `loop` hands it a job.

enum Scripts {
    /// Content-Security-Policy sent with every HTML and SVG document. Only the scene's own files; no frames, workers,
    /// forms, plugins or base changes. 'unsafe-eval' stays because pages may build SVG/paths with Function; nothing it
    /// could fetch exists.
    static let csp = "default-src 'none'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; media-src 'none'; connect-src 'self'; frame-src 'none'; child-src 'none'; worker-src 'none'; object-src 'none'; manifest-src 'none'; base-uri 'none'; form-action 'none'"

    /// Content rule list: block every load that is not `scene:`.
    static let blockAllRules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^scene:"},"action":{"type":"ignore-previous-rules"}}]"#

    /// Runs first in every frame, page world. WebRTC gets past CSP and content rules (the renderer proof), so it is removed before
    /// any page script runs. The device and sound APIs go too: a scene never needs them, and some could raise a prompt.
    static let harden = """
    (()=>{const kill=(o,k)=>{if(!o)return;try{delete o[k]}catch(e){}try{Object.defineProperty(o,k,{value:undefined,configurable:false,writable:false})}catch(e){}};
    for(const k of ['RTCPeerConnection','webkitRTCPeerConnection','RTCDataChannel','RTCRtpSender','RTCRtpReceiver','RTCRtpTransceiver','RTCIceCandidate','RTCSessionDescription','RTCDtlsTransport','RTCIceTransport','RTCSctpTransport','RTCCertificate','RTCEncodedAudioFrame','RTCEncodedVideoFrame','RTCRtpScriptTransform','RTCDTMFSender','RTCStatsReport','RTCTrackEvent','RTCPeerConnectionIceEvent','RTCDataChannelEvent'])kill(window,k);
    for(const k of ['Notification','PaymentRequest','ApplePaySession','SpeechRecognition','webkitSpeechRecognition','speechSynthesis','SpeechSynthesisUtterance','MediaRecorder','EventSource','WebSocket','WebTransport','BroadcastChannel','SharedWorker'])kill(window,k);
    const N=window.Navigator&&Navigator.prototype;for(const k of ['mediaDevices','geolocation','clipboard','share','canShare','credentials','serviceWorker','getUserMedia','webkitGetUserMedia','sendBeacon','permissions','locks','storage','wakeLock','xr','mediaSession'])kill(N,k);})();
    """

    /// Isolated world, every frame: records what CSP refused, for the checker. DOM events reach every world.
    static let violations = """
    globalThis.__vxViolations=[];document.addEventListener('securitypolicyviolation',e=>{if(__vxViolations.length<200)__vxViolations.push((e.effectiveDirective||e.violatedDirective)+' '+String(e.blockedURI||'').slice(0,120))},true);
    """

    /// Check mode only, page world, main frame: counts what the page does that the contract forbids, by phase.
    /// Loads of the scene's own files (scene:) are allowed and not counted.
    static let instrument = """
    (()=>{const st={phase:'load',c:{}};const add=k=>{st.c[k]=(st.c[k]||0)+1;const p=k+'@'+st.phase;st.c[p]=(st.c[p]||0)+1};
    Object.defineProperty(window,'__vxCheck',{value:st,configurable:false,enumerable:false,writable:false});
    const wrap=(o,k,n,when)=>{const f=o&&o[k];if(typeof f!=='function')return;try{Object.defineProperty(o,k,{value:function(...a){if(!when||when(a))add(n);return f.apply(this,a)},configurable:true,writable:true})}catch(e){}};
    const outside=a=>{try{return new URL(String(a[0]&&a[0].url||a[0]),location.href).protocol!=='scene:'}catch(e){return true}};
    const outside2=a=>outside([a[1]]);
    wrap(window,'setTimeout','timer');wrap(window,'setInterval','timer');wrap(window,'requestIdleCallback','timer');
    wrap(window,'requestAnimationFrame','raf');wrap(Date,'now','clock');wrap(performance,'now','clock');wrap(Math,'random','random');
    wrap(window,'fetch','network',outside);wrap(window.XMLHttpRequest&&XMLHttpRequest.prototype,'open','network',outside2);wrap(Element.prototype,'animate','animate');
    wrap(window.Storage&&Storage.prototype,'setItem','storage');wrap(window.indexedDB,'open','storage');
    try{const d=Object.getOwnPropertyDescriptor(Document.prototype,'cookie');Object.defineProperty(Document.prototype,'cookie',{get(){return d.get.call(this)},set(v){add('storage');return d.set.call(this,v)},configurable:true})}catch(e){}
    try{const D=Date;window.Date=new Proxy(D,{construct(t,a,nt){if(!a.length)add('clock');return Reflect.construct(t,a,nt)},apply(t,th,a){add('clock');return Reflect.apply(t,th,a)}})}catch(e){}})();
    """

    /// Page world, main frame, document start: runs the page's own functions when `loop` hands over a job through an
    /// attribute on <html> and a `vx:job` event, and answers with `vx:done`. Everything it uses is captured before any
    /// page script runs. A page that fakes or blocks these events only spoils its own frames, which the checker reports.
    static let bridge = """
    (()=>{const W=window,de=()=>document.documentElement,on=EventTarget.prototype.addEventListener,fire=EventTarget.prototype.dispatchEvent,
    get=Element.prototype.getAttribute,set=Element.prototype.setAttribute,rm=Element.prototype.removeAttribute,P=JSON.parse,S=JSON.stringify,E=Event,Er=Error;
    const C=Symbol();const contract=c=>{const e=new Er(c);e[C]=c;return e};
    on.call(W,'vx:job',async()=>{const el=de(),t=get.call(el,'data-vx-job');if(t===null)return;rm.call(el,'data-vx-job');
    const j=P(t);let out;
    try{const s=W.scene,ck=W.__vxCheck;
    if(j.kind==='init'){
    if(!s||typeof s!=='object')throw contract('noScene');
    if(typeof s.seek!=='function')throw contract('noSeek');
    if(typeof s.init!=='function')throw contract('noInit');
    if(!s.ready||typeof s.ready.then!=='function')throw contract('noReady');
    if(ck)ck.phase='ready';await s.ready;if(ck)ck.phase='init';await s.init(j.data,j.info);if(ck)ck.phase='idle';out={ok:true}}
    else if(j.kind==='seek'){if(ck)ck.phase='seek';await s.seek(j.n);if(ck)ck.phase='idle';out={ok:true}}
    else if(j.kind==='counters'){out={ok:true,value:ck?S(ck.c):'null'}}
    else out={ok:false,error:'unknown job'}}
    catch(e){out=e&&e[C]?{ok:false,code:e[C]}:{ok:false,error:String(e&&e.message||e).slice(0,500),line:(e&&e.line)|0}}
    set.call(de(),'data-vx-done',S(out));fire.call(W,new E('vx:done'))},true)})();
    """

    /// Isolated world, main frame, document start: asks the helper for jobs, one at a time, for as long as the page lives.
    static let loop = """
    (()=>{const H=window.webkit.messageHandlers.vx,de=()=>document.documentElement;
    const desc=e=>e.tagName.toLowerCase()+(e.id?'#'+e.id:'')+(e.classList&&e.classList.length?'.'+[...e.classList].slice(0,2).join('.'):'');
    const page=job=>new Promise(res=>{const el=de();const done=()=>{removeEventListener('vx:done',done,true);const t=el.getAttribute('data-vx-done');el.removeAttribute('data-vx-done');
      let r;try{r=JSON.parse(t)}catch(e){r=null}res(r&&typeof r==='object'?r:{ok:false,code:'meddled'})};
      addEventListener('vx:done',done,true);el.setAttribute('data-vx-job',JSON.stringify(job));dispatchEvent(new Event('vx:job'))});
    let style=null;
    const show=j=>{if(!style||!style.isConnected){style=document.createElement('style');(document.head||de()).appendChild(style)}
      style.textContent=j.css;if(j.check===false)return{ok:true};const t0=performance.now(),cs=getComputedStyle(de());
      if(cs.backgroundColor!==j.expect||cs.backgroundImage!=='none')return{ok:false,code:'background'};
      if(j.layer!==null)for(const r of document.querySelectorAll('[data-layer]')){if(r.getAttribute('data-layer')===j.layer)continue;const c=getComputedStyle(r);
        if(c.visibility!=='hidden'||c.opacity!=='0')return{ok:false,code:'layerShows',el:desc(r)}}
      return{ok:true,checkMs:performance.now()-t0}};
    const mat=el=>{let m=new DOMMatrix();for(let a=el;a&&a.nodeType===1;a=a.parentElement){const cs=getComputedStyle(a);
      let t=new DOMMatrix(cs.transform&&cs.transform!=='none'?cs.transform:undefined);
      if(cs.scale&&cs.scale!=='none'){const p=cs.scale.split(' ').map(parseFloat);t=t.multiply(new DOMMatrix().scale(p[0],p.length>1?p[1]:p[0]))}
      if(cs.rotate&&cs.rotate!=='none'){const v=parseFloat(cs.rotate);if(!isNaN(v))t=t.multiply(new DOMMatrix().rotate(v))}
      m=t.multiply(m)}return m};
    const probe=()=>{const W=innerWidth,H=innerHeight;
      const out={w:W,h:H,docW:de().scrollWidth,docH:de().scrollHeight,roots:[],outsideRoots:[],texts:[],media:[],blend:[],anims:0,running:0,
        violations:(globalThis.__vxViolations||[]).slice(0,50),fonts:[]};
      for(const r of document.querySelectorAll('[data-layer]')){const cs=getComputedStyle(r),b=r.getBoundingClientRect();
        out.roots.push({layer:r.getAttribute('data-layer'),isolation:cs.isolation,x:b.x,y:b.y,w:b.width,h:b.height,el:desc(r),nested:!!(r.parentElement&&r.parentElement.closest('[data-layer]')),kids:r.childElementCount+(r.textContent.trim()?1:0)})}
      for(const e of document.querySelectorAll('video,audio,iframe,object,embed'))out.media.push(desc(e));
      let n=0;for(const e of document.querySelectorAll('*')){if(++n>20000)break;const cs=getComputedStyle(e);
        if(cs.mixBlendMode!=='normal'||(cs.backdropFilter&&cs.backdropFilter!=='none')||(cs.webkitBackdropFilter&&cs.webkitBackdropFilter!=='none'))out.blend.push(desc(e))}
      try{const a=document.getAnimations();out.anims=a.length;out.running=a.filter(x=>x.playState==='running').length}catch(e){}
      try{for(const f of document.fonts)if(f.status!=='loaded')out.fonts.push(f.family+' '+f.status)}catch(e){}
      const tw=document.createTreeWalker(document.body||de(),NodeFilter.SHOW_TEXT);let t,count=0;
      while((t=tw.nextNode())&&count<2000){const s=t.textContent.replace(/\\s+/g,' ').trim();if(!s)continue;const el=t.parentElement;if(!el||el.closest('script,style,noscript,template,title'))continue;
        if(el.checkVisibility&&!el.checkVisibility({opacityProperty:true,visibilityProperty:true}))continue;
        let op=1;for(let a=el;a;a=a.parentElement){op*=parseFloat(getComputedStyle(a).opacity);if(!(op>=0.02))break}if(!(op>=0.02))continue;
        const range=document.createRange();range.selectNodeContents(t);const rs=[...range.getClientRects()].filter(r=>r.width>0&&r.height>0);if(!rs.length)continue;
        let x0=1e9,y0=1e9,x1=-1e9,y1=-1e9;for(const r of rs){x0=Math.min(x0,r.left);y0=Math.min(y0,r.top);x1=Math.max(x1,r.right);y1=Math.max(y1,r.bottom)}
        const fs=parseFloat(getComputedStyle(el).fontSize)||0,m=mat(el),px=fs*Math.hypot(m.c,m.d);
        let clipped=false;for(let a=el;a&&a!==document.body&&a!==de();a=a.parentElement){const c=getComputedStyle(a);
          if(c.overflowX!=='visible'||c.overflowY!=='visible'){const ab=a.getBoundingClientRect();if(x1>ab.right+1||x0<ab.left-1||y1>ab.bottom+1||y0<ab.top-1){clipped=true;break}}}
        const root=el.closest('[data-layer]');
        out.texts.push({text:s.slice(0,100),x0,y0,x1,y1,px,clipped,layer:root?root.getAttribute('data-layer'):null,el:desc(el)});count++}
      for(const e of document.querySelectorAll('canvas,img,svg'))if(!e.closest('[data-layer]')&&!e.closest('svg svg'))out.outsideRoots.push(desc(e));
      return JSON.stringify(out)};
    const run=async j=>{try{switch(j.kind){
      case 'page':return await page(j.job);
      case 'show':return show(j);
      case 'probe':{const s=probe();return s.length>2000000?{ok:true,truncated:true,value:'{}'}:{ok:true,value:s}}
      case 'burn':{const t=performance.now();let x=0;while(performance.now()-t<j.ms)x++;return{ok:true}}
      default:return{ok:false,error:'unknown job'}}}catch(e){return{ok:false,error:String(e&&e.message||e).slice(0,500)}}};
    (async()=>{let r={hello:true};for(;;){let j;try{j=await H.postMessage(r)}catch(e){return}r=await run(j)}})()})();
    """

    /// The background behind the whole page and which layer roots are hidden: a stylesheet, so the page's own inline
    /// styles stay untouched (`show` checks the computed result and refuses pages whose CSS overrides it).
    /// `layer` nil: every root visible; "": every root hidden (paint outside the layers).
    static func css(layer: String?, background: String) -> String {
        var s = "html{background:\(background)!important}"
        if let layer { s += "[data-layer]:not([data-layer=\"\(layer)\"]){visibility:hidden!important;opacity:0!important}" }
        return s
    }

    /// What `getComputedStyle(html).backgroundColor` reports for the backgrounds the helper uses.
    static func computed(_ background: String) -> String {
        switch background {
        case "#000": return "rgb(0, 0, 0)"
        case "#fff": return "rgb(255, 255, 255)"
        case "transparent": return "rgba(0, 0, 0, 0)"
        default:
            let h = background.dropFirst()
            guard h.count == 6, let v = Int(h, radix: 16) else { return background }
            return "rgb(\(v >> 16), \((v >> 8) & 255), \(v & 255))"
        }
    }
}
