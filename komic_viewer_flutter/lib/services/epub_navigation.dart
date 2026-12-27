/// A chapter and its scroll fraction; chapters have equal weight in the slider.
class EpubPosition {
  final int chapter;
  final double fraction;
  const EpubPosition(this.chapter, this.fraction);

  factory EpubPosition.fromProgress(double progress, int chapterCount) {
    if (chapterCount < 1 || !progress.isFinite) {
      throw ArgumentError(
        'A finite progress and at least one chapter are required',
      );
    }
    final scaled = progress.clamp(0.0, 1.0) * chapterCount;
    final chapter = scaled.floor().clamp(0, chapterCount - 1);
    return EpubPosition(chapter, scaled - chapter);
  }

  double progress(int chapterCount) =>
      ((chapter + fraction) / chapterCount).clamp(0.0, 1.0);
}

// Runs in the book document through the host API. Book scripts remain blocked by CSP.
const epubNavigationScript = r'''
(() => {
  if (window.komicNavigation) { window.komicNavigation.report(); return; }
  const metrics = () => {
    const mode = getComputedStyle(document.body || document.documentElement).writingMode;
    const vertical = mode.startsWith('vertical');
    const el = document.scrollingElement || document.documentElement;
    return {vertical, reverse: mode === 'vertical-rl',
      position: vertical ? Math.abs(scrollX) : scrollY,
      extent: Math.max(0, vertical ? el.scrollWidth-innerWidth : el.scrollHeight-innerHeight),
      step: (vertical ? innerWidth : innerHeight)*0.85};
  };
  const send = (message) => KomicReader.postMessage(JSON.stringify({...message, href:location.href}));
  const report = () => {
    const m=metrics();
    send({type:'position', fraction:m.extent>0?Math.max(0,Math.min(1,m.position/m.extent)):0});
  };
  const moveTo = (position) => {
    const m=metrics();
    position=Math.max(0,Math.min(m.extent,position));
    window.scrollTo({left:m.vertical?position*(m.reverse?-1:1):0,
      top:m.vertical?0:position,behavior:'instant'});
    report();
  };
  window.komicNavigation = {
    report,
    seek: (fraction) => moveTo(metrics().extent*Math.max(0,Math.min(1,fraction))),
    turn: (direction) => {
      const m=metrics();
      const boundary=direction>0?m.position>=m.extent-2:m.position<=2;
      if(!boundary) moveTo(m.position+direction*m.step);
      return boundary;
    }
  };
  let pending=false;
  const scheduleReport=() => {
    if(pending) return; pending=true;
    requestAnimationFrame(() => {pending=false; report();});
  };
  window.addEventListener('scroll', scheduleReport);
  window.addEventListener('resize', scheduleReport);
  document.addEventListener('load', scheduleReport, true);
  let accumulated=0, lastWheel=0, lastTurn=-Infinity;
  document.addEventListener('wheel', e => {
    if(e.ctrlKey || !e.deltaY) return;
    e.preventDefault();
    const now=performance.now();
    if(now-lastWheel>180 || Math.sign(accumulated)!==Math.sign(e.deltaY)) accumulated=0;
    lastWheel=now;
    accumulated+=e.deltaY*(e.deltaMode===1?16:e.deltaMode===2?innerHeight:1);
    if(Math.abs(accumulated)>=40 && now-lastTurn>=140) {
      send({type:'turn',direction:accumulated>0?1:-1});
      accumulated=0; lastTurn=now;
    }
  }, {passive:false});
  let touch=null;
  const hasSelection=() => String(window.getSelection?.() || '').length>0;
  document.addEventListener('touchstart', e => {
    touch=null;
    if(e.touches.length!==1 || hasSelection() ||
       e.target.closest?.('a,button,input,select,textarea,[contenteditable]')) return;
    const m=metrics();
    touch={x:e.touches[0].clientX,y:e.touches[0].clientY,
      vertical:m.vertical,reverse:m.reverse,time:performance.now()};
  }, {passive:true});
  document.addEventListener('touchmove', e => {
    if(!touch) return;
    if(e.touches.length!==1 || hasSelection() || performance.now()-touch.time>700) {touch=null; return;}
    const dx=e.touches[0].clientX-touch.x, dy=e.touches[0].clientY-touch.y;
    const primary=touch.vertical?dx:dy, cross=touch.vertical?dy:dx;
    if(Math.abs(primary)>10 && Math.abs(primary)>Math.abs(cross)) e.preventDefault();
    else if(Math.abs(cross)>10) touch=null;
  }, {passive:false});
  document.addEventListener('touchend', e => {
    const start=touch; touch=null;
    if(!start || e.touches.length || !e.changedTouches.length || hasSelection()) return;
    const dx=e.changedTouches[0].clientX-start.x, dy=e.changedTouches[0].clientY-start.y;
    const primary=start.vertical?dx:dy, cross=start.vertical?dy:dx;
    if(Math.abs(primary)<40 || Math.abs(primary)<=Math.abs(cross) || performance.now()-start.time>700) return;
    e.preventDefault();
    send({type:'turn',direction:(start.vertical && start.reverse?primary:-primary)>0?1:-1});
  }, {passive:false});
  document.addEventListener('touchcancel', () => {touch=null;});
  report();
})();
''';
