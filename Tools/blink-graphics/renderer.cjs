const assert = require('node:assert/strict');
const received = [];
global.window = {};
global.hterm = {VT:{ESC:{},CC1:{},CSI:{}}};
global.BlinkGraphics = class {
  async command(body) {
    await new Promise(resolve => setImmediate(resolve));
    received.push(body);
  }
};
require('../../Resources/kitty-integration.js');
window.installKittyGraphics({vt:{}, interpret(){ throw Error('unexpected terminal input'); }});
const send = value => window.blinkMoshGraphics(Buffer.from(value).toString('base64'));
(async () => {
  const first = send('a=T,i=1,U=1,m=1,q=0;/wAA\n');
  await send('m=0;AAAA\nt=f;AAAA\na=t;bad\x1b[H\na=d,d=A\n');
  await first;
  assert.deepEqual(received,['a=T,i=1,U=1,m=1,q=2;/wAA','m=0,q=2;AAAA','a=d,d=A,q=2']);
  console.log('PASS ordering, quiet replies, reject file and escape frames');
})();
