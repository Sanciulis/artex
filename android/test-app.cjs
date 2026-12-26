// Drives the companion app's page in Chromium with a fake native bridge.
//   node android/test-app.cjs [SCREENSHOT_DIR]     (needs Playwright)
const path = require('path');
const assert = require('assert');
const { chromium } = require('playwright');
const page = 'file://' + path.join(__dirname, 'app/assets/index.html');
const shots_dir = process.argv[2];

const base={version:"v0.3.32-failsafe.3-2ec2de1c526a",state:"running",step:0,error:"",memory_mb:412,available_mb:1290,free_gb:51,generated_password:true,key_set:false,provider:"",model:"",base_url:"",autostart:true,wakelock:false,memory_limit_mb:"2560",context_k:"32"};
const shot = (p, name) => shots_dir ? p.screenshot({ path: path.join(shots_dir, name + '.png') }) : null;
(async()=>{const b=await chromium.launch();const errs=[];
const open=async(st,h=780,locale='pt-BR')=>{const c=await b.newContext({viewport:{width:393,height:h},deviceScaleFactor:1,locale});const p=await c.newPage();p.on('pageerror',e=>errs.push(e.message));
await p.addInitScript(st=>{window.S=st;window.calls=[];window.copied=null;window.ArtexNative={call(id,cmd,inp){calls.push([cmd,inp]);let r=[0,'[artex] ok\n'];if(cmd==='ui-status')r=st.code?[st.code,st.out||'']:[0,JSON.stringify(S)];if(cmd==='ui-password')r=[0,'Gerada123456\n'];if(cmd==='ui-logs')r=[0,'[artex] Starting\nlinha <b>2</b>'];if(cmd==='set-password'&&st.fail)r=[1,'Error: x\n[artex] ERROR: the password was not changed\n'];if(cmd==='test-llm')r=[0,JSON.stringify(st.llm[inp.match(/MODEL=(.*)/)[1]])];setTimeout(()=>artexReply(id,...r),10)},openConsole(){calls.push(['open'])},copy(t){copied=t}}},st);
await p.goto(page);await p.waitForTimeout(80);return p};
let p;const shots={not:{...base,state:'not_installed',generated_password:false,memory_mb:null},inst:{...base,state:'installing',step:4},run:base,done:{...base,generated_password:false,key_set:true,provider:'anthropic'},reboot:{code:90},noroot:{code:1,out:'Permission denied'},err:{...base,state:'stopped',memory_mb:null,error:'port 8787 is already used by another program'}};
for(const k in shots){p=await open(shots[k]);await shot(p, k);assert(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),k+' overflow')}
p=await open(base);
await p.click('nav [data-page=access]');await p.click('#reveal');await p.waitForTimeout(40);assert.equal(await p.textContent('#secret'),'Gerada123456');await shot(p, 'pass');
const pw=async(a,b2)=>{await p.fill('#p1',a);await p.fill('#p2',b2);await p.click('#save-password');await p.waitForTimeout(50);return p.textContent('#notice')};
assert.match(await pw('curta','curta'),/8 caracteres/);assert.match(await pw('abcdefgh1','abcdefgh2'),/diferentes/);
assert.equal(await pw('sen"ha\\çã$1','sen"ha\\çã$1'),'Senha alterada.');assert.deepEqual((await p.evaluate(()=>calls.filter(c=>c[0]==='set-password'))),[['set-password','sen"ha\\çã$1\n']]);
await p.click('nav [data-page=settings]');await p.fill('#key','sk-1');await p.click('#save-settings');assert.match(await p.textContent('#notice'),/provedor/);
await p.selectOption('#provider','openai-responses');await shot(p, 'set');await p.click('#save-settings');await p.waitForTimeout(80);
console.log(await p.evaluate(()=>JSON.stringify(calls.filter(c=>c[0]!=='ui-status'&&c[0]!=='ui-password'))));
await p.click('nav [data-page=settings]');await p.click('#rebuild');assert(!(await p.evaluate(()=>calls.some(c=>c[0]==='do rebuild'))));await p.click('#rebuild');await p.waitForTimeout(40);assert(await p.evaluate(()=>calls.some(c=>c[0]==='do rebuild')));
await p.click('nav [data-page=logs]');await p.waitForTimeout(40);assert.match(await p.textContent('#log-text'),/<b>2/);
p=await open({...base,fail:1});await p.click('nav [data-page=access]');await p.fill('#p1','abcdefgh1');await p.fill('#p2','abcdefgh1');await p.click('#save-password');await p.waitForTimeout(50);console.log(await p.textContent('#notice'));
p=await open(base);await p.click('#keep-password');await p.click('nav [data-page=home]');assert(await p.evaluate(()=>document.querySelector('#s-password').className.includes('done')));await p.click('#keep-ai');assert(await p.isHidden('#guide'));p=await open(base,780,'en-US');assert.equal(await p.textContent('#title'),'Running');
p=await open({...base,provider:'openai',key_set:true,model:'gpt-x',base_url:'https://api.example/v1',llm:{'':{ok:false,error:'choose_model',models:['qwen3:8b','a<b>']},'qwen3:8b':{ok:true,models:[],context:65536,seconds:4},tiny:{ok:true,models:[],context:4096,seconds:2},chat:{ok:false,error:'no_tools',detail:'',models:[]}}},1500);
const result=async()=>{await p.click('#test');await p.waitForTimeout(40);return p.textContent('#test-result')};
await p.click('nav [data-page=settings]');assert(await p.isHidden('#local-only'));await p.selectOption('#provider','local');
assert.equal(await p.inputValue('#model'),'');assert.equal(await p.inputValue('#url'),'');await p.click('#save-settings');assert.match(await p.textContent('#notice'),/endereço e o modelo/);
await p.fill('#url','192.168.0.10:11434/');assert.match(await result(),/Escolha o modelo/);assert.equal(await p.inputValue('#url'),'http://192.168.0.10:11434/v1');await shot(p,'local');
await p.click('#models button');assert.equal(await result(),'Funciona. Respondeu em 4 s, com contexto de 65K.');assert.equal(await p.inputValue('#context'),'64');await shot(p,'local-ok');
assert(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),'local overflow');
await p.fill('#model','tiny');assert.match(await result(),/só 4K/);await p.fill('#model','chat');assert.match(await result(),/não usou a ferramenta/);
await p.click('#save-settings');await p.waitForTimeout(60);const sent=await p.evaluate(()=>calls.find(c=>c[0]==='set')[1]);assert.match(sent,/PROVIDER=local\nARTEX_LLM_MODEL=chat\nARTEX_LLM_BASE_URL=http:\/\/192.168.0.10:11434\/v1\n/);assert.match(sent,/CONTEXT_K=64\nARTEX_LLM_LOCAL_KEY=\n$/);
await p.click('nav [data-page=settings]');await p.waitForTimeout(40);await p.selectOption('#provider','local');await p.selectOption('#provider','openai');assert.equal(await p.inputValue('#model'),'gpt-x');
assert.deepEqual(errs,[]);console.log('ui ok');await b.close()})().catch(e=>{console.error(e);process.exit(1)});
