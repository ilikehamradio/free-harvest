/* Run with Node, no dependencies or firmware changes. Execute the actual
 * dashboard helper in a VM, with deterministic browser clocks. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const html = fs.readFileSync(require('node:path').join(__dirname, '../main/www/index.html'), 'utf8');
const source = html.slice(html.indexOf('const TELEMETRY_MAX_AGE_MS'), html.indexOf('function hhmmss'));
const timing = vm.runInNewContext(source + '\nsampleTiming');
const state = {have_tel:true, usb_mounted:true, tel_age_ms:60000, receivedMono:1000, receivedWall:100000};
let t = timing(state, 1000, 100000);
assert.equal(t.elapsed(21540,true), 21600); // open six hours in
assert.equal(t.countdown(90,true),30);
assert.equal(t.countdown(10,true),0);
assert.equal(t.elapsed(21540,false),21540); // completion
assert.equal(t.elapsed(-1,true),null);
assert.equal(t.countdown(-1,true),null);
t = timing(state, 3000, 102000);
assert.equal(t.elapsed(21540,true),21602);
assert.equal(t.countdown(90,true),28);
assert.equal(timing({...state,tel_age_ms:76000},1000,100000).fresh,true);
assert.equal(timing({...state,tel_age_ms:91000},1000,100000).fresh,false);
assert.equal(timing({...state,usb_mounted:false},1000,100000).fresh,false);
assert.equal(timing(state,1000,120000).fresh,false); // suspended device or failed poll
assert.equal(timing(state,1000,120000).elapsed(21540,true),21540);
assert.equal(timing({...state,tel_age_ms:0},1000,100000).elapsed(1,true),1); // stage reset
console.log('Dashboard timing: 14 assertions passed');
