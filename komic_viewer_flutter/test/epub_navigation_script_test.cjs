// Exercise the actual injected script without an Android device or dependencies.
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const {runInNewContext} = require('node:vm');
const {test} = require('node:test');
const assert = require('node:assert/strict');
const source = readFileSync(join(__dirname, '../lib/services/epub_navigation.dart'), 'utf8');
const script = source.split("const epubNavigationScript = r'''")[1].split("''';")[0];

function reader(mode = 'horizontal-tb', extent = 2000) {
  const listeners = {}, messages = [];
  let time = 0, selection = '';
  const vertical = mode.startsWith('vertical');
  const el = {scrollWidth: 400 + (vertical ? extent : 0), scrollHeight: 600 + (vertical ? 0 : extent)};
  const context = {
    innerWidth:400, innerHeight:600, scrollX:0, scrollY:0,
    location:{href:'file:///book/chapter.xhtml'},
    performance:{now:() => time},
    getComputedStyle:() => ({writingMode:mode}),
    requestAnimationFrame:f => f(),
    KomicReader:{postMessage:s => messages.push(JSON.parse(s))},
    document:{body:{}, documentElement:el, scrollingElement:el,
      addEventListener:(name, fn) => {listeners[name]=fn;}},
    addEventListener:(name, fn) => {listeners[name]=fn;},
    getSelection:() => selection,
    scrollTo:({left,top}) => {context.scrollX=left; context.scrollY=top;},
  };
  context.window=context;
  runInNewContext(script, context);
  return {
    nav:context.komicNavigation, context, messages,
    advance:ms => {time+=ms;},
    select:value => {selection=value;},
    fire(name, fields={}) {
      const event={prevented:false, preventDefault(){this.prevented=true;}, ...fields};
      listeners[name](event);
      return event;
    },
    swipe(dx,dy) {
      this.fire('touchstart',{touches:[{clientX:200,clientY:300}],target:{}});
      this.fire('touchmove',{touches:[{clientX:200+dx,clientY:300+dy}]});
      this.fire('touchend',{touches:[],changedTouches:[{clientX:200+dx,clientY:300+dy}]});
    },
    turns:() => messages.filter(m => m.type==='turn').map(m => m.direction),
  };
}

test('horizontal and vertical text seek, turn and signal both chapter boundaries', () => {
  for(const mode of ['horizontal-tb','vertical-rl','vertical-lr']) {
    const r=reader(mode);
    assert.equal(r.nav.turn(-1),true);
    assert.equal(r.nav.turn(1),false);
    assert.ok(r.messages.at(-1).fraction>0);
    r.nav.seek(.5);
    assert.equal(r.messages.at(-1).fraction,.5);
    if(mode==='vertical-rl') assert.equal(r.context.scrollX,-1000);
    r.nav.seek(1);
    assert.equal(r.messages.at(-1).fraction,1);
    assert.equal(r.nav.turn(1),true);
    r.nav.seek(0);
    assert.equal(r.nav.turn(-1),true);
  }
});
test('a non-scrolling fixed page signals a chapter transition without NaN', () => {
  const r=reader('horizontal-tb',0);
  r.nav.seek(1);
  assert.equal(r.messages.at(-1).fraction,0);
  assert.equal(r.nav.turn(1),true);
  assert.equal(r.nav.turn(-1),true);
});
test('wheel supports pixel and line deltas, throttles bursts and preserves Ctrl zoom', () => {
  const r=reader();
  assert.equal(r.fire('wheel',{deltaY:120,deltaMode:0}).prevented,true);
  r.fire('wheel',{deltaY:120,deltaMode:0});
  assert.deepEqual(r.turns(),[1]);
  r.advance(200);
  r.fire('wheel',{deltaY:-3,deltaMode:1});
  assert.deepEqual(r.turns(),[1,-1]);
  assert.equal(r.fire('wheel',{deltaY:120,ctrlKey:true}).prevented,false);
  assert.deepEqual(r.turns(),[1,-1]);
});
test('swipe directions follow writing mode and ignore taps and perpendicular gestures', () => {
  for(const [mode,dx,dy] of [['horizontal-tb',0,-100],['vertical-rl',100,0],['vertical-lr',-100,0]]) {
    const r=reader(mode);
    r.swipe(dx,dy);
    r.swipe(-dx,-dy);
    r.swipe(2,2);
    r.swipe(dy,dx);
    assert.deepEqual(r.turns(),[1,-1]);
  }
});
test('pinch, cancellation, long press, selection and links do not turn pages', () => {
  const r=reader();
  const start=()=>r.fire('touchstart',{touches:[{clientX:0,clientY:200}],target:{}});
  const end=()=>r.fire('touchend',{touches:[],changedTouches:[{clientX:0,clientY:0}]});
  start(); r.fire('touchmove',{touches:[{},{}]}); end();
  start(); r.fire('touchcancel'); end();
  start(); r.advance(800); end();
  r.select('selected text'); r.swipe(0,-100); r.select('');
  r.fire('touchstart',{touches:[{clientX:0,clientY:200}],target:{closest:()=>({})}}); end();
  assert.deepEqual(r.turns(),[]);
});
test('scroll and layout changes publish progress with the document identity', () => {
  const r=reader();
  r.context.scrollY=500;
  r.fire('scroll');
  assert.equal(r.messages.at(-1).fraction,.25);
  assert.equal(r.messages.at(-1).href,'file:///book/chapter.xhtml');
  r.context.document.scrollingElement.scrollHeight=1600;
  r.fire('resize');
  assert.equal(r.messages.at(-1).fraction,.5);
});
