/* Run with Node, no dependencies or firmware changes. Execute the actual
 * dashboard helper in a VM, with deterministic browser clocks. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const html = fs.readFileSync(require('node:path').join(__dirname, '../main/www/index.html'), 'utf8');
const source = html.slice(html.indexOf('const TELEMETRY_MAX_AGE_MS'), html.indexOf('function hhmmss'));
const timing = vm.runInNewContext(source + '\nsampleTiming');
const state = {link:"up", have_tel:true, usb_mounted:true, tel_age_ms:60000, receivedMono:1000, receivedWall:100000};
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

/* Exercise the actual dashboard renderer with a minimal DOM and fixed clocks.
 * The two captured values are from a 6.3.667160 dryer reporting status 47;
 * the batch clock advances while phase_s is frozen. No identity fields needed. */
const helpers = html.slice(html.indexOf('const TELEMETRY_MAX_AGE_MS'), html.indexOf('function note'));
const paint = html.slice(html.indexOf('function paintDash(st)'), html.indexOf('/* ---------- state polling ---------- */'));
const nodes = {};
const $ = k => nodes[k] ??= {style:{setProperty(){}}, dataset:{}};
const render = vm.runInNewContext(helpers + paint + '\npaintDash', {
  $, performance:{now:()=>1000}, Date:{now:()=>100000},
  fmtTU:String, fmtT:String, artFor:()=>"", paintVacuum:()=>{},
  PHASE:new Proxy({}, {get:()=>({head:"",body:"",opts:[]})}),
  lastState:null, COMPLETE_HELP:""
});
const base = {link:"up",have_tel:true,usb_mounted:true,wifi:"connected",
  receivedMono:1000,receivedWall:100000,tel_age_ms:1195,phase:9,
  phase_label:"Final dry",stat_type:6,phase_clock_ok:false,phase_s:63583,
  elapsed_s:81530,phase_pct:1,temp_f:121,vacuum_ok:true,vacuum_um:153};
let checks = 0;
function check(changes,value,label){
  render({...base,...changes});
  assert.equal(nodes["#ringval"].textContent,value);
  assert.equal(nodes["#ringlab"].textContent,label);
  checks += 2;
}
check({}, "22:38:51","batch elapsed");
check({elapsed_s:81506,tel_age_ms:1522},"22:38:27","batch elapsed");
check({phase_clock_ok:true,phase_s:60},"1:01","stage elapsed");
check({phase:8,phase_label:"Drying"},"22:38:51","batch elapsed");
check({elapsed_s:-1},"—","time unknown");
check({elapsed_s:0},"0:01","batch elapsed");
check({tel_age_ms:91000},"22:38:50","batch elapsed");
check({link:"down"},"22:38:50","batch elapsed");
check({usb_mounted:false},"22:38:50","batch elapsed");
check({receivedWall:80000},"22:38:50","batch elapsed");
check({phase_clock_ok:true,phase_s:60,link:"down"},"1:00","stage elapsed");
check({phase:10,phase_label:"Batch complete"},"Done","venting");
check({phase:1,phase_label:"Ready"},"Ready","idle");
check({phase:2,prep_s:90},"1:29","until load");
check({phase:11,purge_on:true,purge_s:90},"1:29","pump purge");
check({phase:7,phase_pct:83},"83%","stage progress");
assert.equal(nodes["#m-elapsed"].textContent,"22:38:51"); checks++;
check({have_tel:false},"…","Final dry");
console.log("Dashboard fallback:",checks,"assertions passed");
