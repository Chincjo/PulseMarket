
"use strict";
const $=id=>document.getElementById(id), PM="https://pulse-market-nine.vercel.app";let appReady=false;
const COUNTRIES=["Nigeria","Ghana","Kenya","United Kingdom","United States","Other"];
let toastTimer;
function toast(msg){const t=$("toast");t.textContent=msg;t.style.display="block";clearTimeout(toastTimer);toastTimer=setTimeout(()=>t.style.display="none",2300)}
function el(tag,text,cls){const e=document.createElement(tag);if(text)e.textContent=text;if(cls)e.className=cls;return e}
function cleanUrl(){return location.origin+location.pathname}
async function copyText(text,msg){try{await navigator.clipboard.writeText(text);toast(msg||"Link copied")}catch(e){toast(text)}}
async function shareText(title,text){if(navigator.share){try{await navigator.share({title,text});return}catch(e){if(e&&e.name==="AbortError")return}}copyText(text,"Copied")}
function fillCountries(sel){COUNTRIES.forEach(c=>{const o=el("option",c);o.value=c;sel.appendChild(o)})}
["shop-country","check-country","me-country"].forEach(id=>fillCountries($(id)));
let country="Nigeria";try{country=localStorage.getItem("pulsehub_country")||"Nigeria"}catch(e){}
if(!COUNTRIES.includes(country))country="Nigeria";
$("check-country").value=country;$("me-country").value=country;$("shop-country").value=country;
function setCountry(c){country=c;$("check-country").value=c;$("me-country").value=c;try{localStorage.setItem("pulsehub_country",c)}catch(e){}toast("Saved")}
$("check-country").addEventListener("change",e=>setCountry(e.target.value));
$("me-country").addEventListener("change",e=>setCountry(e.target.value));

const views=[...document.querySelectorAll("[data-view]")];
function go(name){views.forEach(v=>v.hidden=v.dataset.view!==name);
 document.querySelectorAll("nav button").forEach(b=>b.dataset.go===name?b.setAttribute("aria-current","page"):b.removeAttribute("aria-current"));
 history.replaceState(null,"","#"+name);window.scrollTo(0,0);if(appReady)refreshStatus()}
document.addEventListener("click",e=>{const t=e.target.closest("[data-go]");if(t)go(t.dataset.go)});
const startView=location.hash.replace("#","");if(views.some(v=>v.dataset.view===startView))go(startView);

const SOON=[["Proof","Seller proof photos and video."],["Meet Safe","Public meet checklist for cash face to face."],["Shipping","Packing and sending checklist."],["Repair","Repair help and item care guides."],["Small Jobs","Help with photos, packing and translation."],["Warranty Vault","Save receipt and warranty papers."],["Worth Tracker","Track what items may be worth. Estimate only."]];
SOON.forEach(([name,desc])=>{const b=el("button",null,"tile soon");b.type="button";
 b.append(el("strong",name),el("span",desc));const tag=el("span","Coming soon","tag");b.appendChild(tag);
 b.addEventListener("click",()=>openModal(name,desc+" Not working yet. Buy and sell stays on PulseMarket.","Coming Soon"));$("soon").appendChild(b)});
function openModal(title,text,tag){$("modal-title").textContent=title;$("modal-text").textContent=text;$("modal-tag").textContent=tag||"PulseHub";$("modal").hidden=false;$("modal-close").focus()}
$("modal-close").addEventListener("click",()=>$("modal").hidden=true);
$("modal").addEventListener("click",e=>{if(e.target===$("modal"))$("modal").hidden=true});
$("help-btn").addEventListener("click",()=>openModal("Help","PulseHub helps with shop pages, price checks and learning. No money is held in PulseHub. Buy and sell on PulseMarket, where money is held until buyer confirms (48-hour auto-release if they stay silent).","Help"));
$("about-btn").addEventListener("click",()=>openModal("About PulseHub","PulseHub is the companion app for PulseMarket sellers and buyers. Version Preview 1.","About"));
function offline(){ $("offline").hidden=navigator.onLine }
addEventListener("online",offline);addEventListener("offline",offline);offline();
$("retry").addEventListener("click",()=>{offline();toast(navigator.onLine?"Back online":"You are offline. Reconnect to reload PulseHub.")});

/* Shop */
let shop=null;try{shop=JSON.parse(localStorage.getItem("pulsehub_shop_v1")||"null")}catch(e){}
if(!shop||typeof shop!=="object"||Array.isArray(shop))shop=null;
if(shop){["name","linkName","country","story"].forEach(k=>{if(typeof shop[k]!=="string")shop[k]=""});shop.items=Array.isArray(shop.items)?shop.items.filter(it=>it&&typeof it==="object"&&typeof it.title==="string"&&typeof it.link==="string"):[]}
if(shop){if(!Array.isArray(shop.items))shop.items=[];
 // Migrate old saved shops to the shared PulseMarket Seller ID field.
 let migrated=String(shop.linkName||shop.sellerId||shop.id||"").trim().replace(/^@+/,"").toLowerCase().replace(/[^a-z0-9_]/g,"_").replace(/^_+|_+$/g,"").slice(0,24);
 if(!/^[a-z0-9_]{3,24}$/.test(migrated))migrated=String(shop.name||"my_shop").toLowerCase().replace(/[^a-z0-9_]+/g,"_").replace(/^_+|_+$/g,"").slice(0,24);
 if(!/^[a-z0-9_]{3,24}$/.test(migrated))migrated="my_shop";
 shop.linkName=migrated;delete shop.id;delete shop.sellerId;
 try{localStorage.setItem("pulsehub_shop_v1",JSON.stringify(shop))}catch(e){}}
function saveShop(){let ok=true;try{localStorage.setItem("pulsehub_shop_v1",JSON.stringify(shop))}catch(e){ok=false}refreshStatus();return ok}
/* Mirror PulseMarket sellerHandle reserved list (2026-12-24). */
const RESERVED=new Set(["admin","administrator","support","official","pulsemarket","pulsehub","pulse_market","pulse_hub","team","staff","moderator","mod","help","verified","trusted","topseller","top_seller","seller","buyer","system","security","payments","payment","wallet","escrow","refund","whatsapp","telegram","instagram","tiktok","facebook","gmail","yahoo","outlook","hotmail","root","owner","rio","richard"]);
function reservedId(h){if(/^[0-9_]+$/.test(h)||/((0|234)[789][01][0-9]{8}|[789][01][0-9]{8})/.test(h.replace(/_/g,"")))return true;const fold=o=>h.replace(/[01345678]/g,c=>({0:"o",1:o,3:"e",4:"a",5:"s",6:"g",7:"t",8:"b"})[c]),base=h.replace(/[0-9]+$/,""),bf=o=>base.replace(/[01345678]/g,c=>({0:"o",1:o,3:"e",4:"a",5:"s",6:"g",7:"t",8:"b"})[c]),res=x=>{const sq=x.replace(/_/g,""),nt=sq.replace(/[0-9]+$/,"");return RESERVED.has(x)||RESERVED.has(sq)||RESERVED.has(nt)||/admin|escrow|wallet|security|moderator|administrator|helpdesk|helpcenter|customerservice|supportdesk/.test(sq)||/^(pulse|pmteam|marketpulse|securewallet)$/.test(nt)||/pulse(market|hub)|official|support|verified|trusted|topseller|whatsapp|telegram|instagram|tiktok|facebook|gmail|yahoo|outlook|hotmail/.test(sq)||/^(theadmin|admin[0-9]+|theteam|thestaff|theowner)$/.test(sq)||/(^|_)(admin|security|escrow|wallet|payment|payments|refund|team|staff|owner|system|help|mod|rio|richard)(ng|s|official|team|support)?[0-9]*($|_)/.test(x)||/(^|_)(theadmin|mod_team|(team|staff|owner|system|help|rio|richard)_ng)($|_)/.test(x)||/^(team|staff|owner|system|help|payment|payments|refund|mod)(pm|rio|richard|only|me|ng|official|team|support|desk|center|centre)$/.test(nt)||/^pm(team|staff|owner|system|help|payment|payments|refund|mod|rio|richard)$/.test(nt)||/^(rio|richard)(pm|team|staff|owner|official|support)$/.test(nt)};return res(h)||res(base)||res(fold("i"))||res(fold("l"))||res(bf("i"))||res(bf("l"))}
if(shop&&reservedId(shop.linkName)){shop.linkName="my_shop";saveShop()}
function shopPanels(show){["shop-home","example-shop","shop-form","my-shop","report-box"].forEach(id=>$(id).hidden=id!==show)}
document.querySelectorAll("[data-shop-back]").forEach(b=>b.addEventListener("click",()=>{shopPanels("shop-home");refreshStatus()}));
$("example-btn").addEventListener("click",()=>shopPanels("example-shop"));
$("make-shop-btn").addEventListener("click",()=>{fillShopForm(false);shopPanels("shop-form")});
$("open-my-shop").addEventListener("click",()=>{renderMyShop();shopPanels("my-shop")});
$("edit-shop").addEventListener("click",()=>{fillShopForm(true);shopPanels("shop-form")});
function fillShopForm(edit){$("shop-form-title").textContent=edit?"Edit My Shop":"Make My Shop";$("shop-error").textContent="";
 if(edit&&shop){$("shop-name").value=shop.name;$("shop-link-name").value=shop.linkName;$("shop-country").value=shop.country;$("shop-story").value=shop.story}}
$("shop-form").addEventListener("submit",e=>{e.preventDefault();
 const name=$("shop-name").value.trim(),linkName=$("shop-link-name").value.trim().replace(/^@+/,"").toLowerCase(),story=$("shop-story").value.trim(),err=$("shop-error");
 if(!name){err.textContent="Write a shop name.";return}
 if(name.length>60){err.textContent="Keep the shop name under 60 characters.";return}
 if(!/^[a-z0-9_]{3,24}$/.test(linkName)){err.textContent="Write your PulseMarket Seller ID using letters, numbers or _ only (3 to 24 characters), like @richardshop.";return}
 if(reservedId(linkName)){err.textContent="That Seller ID is reserved or looks like PulseMarket. Choose your own shop name.";return}
 if(story.length>300){err.textContent="Keep the story under 300 characters.";return}
 const items=shop?shop.items:[],added=shop?shop.added:false;
 const prev=shop;shop={name,linkName,country:$("shop-country").value,story,items,added};const ok=saveShop();
 if(!ok){shop=prev;err.textContent="Could not save on this phone \u2014 storage is full or blocked. Nothing was saved.";return}
 renderMyShop();shopPanels("my-shop");toast("Saved")});
function validListing(raw){try{const u=new URL(raw);return u.protocol==="https:"&&u.hostname==="pulse-market-nine.vercel.app"&&/^\/listing\/[0-9a-f-]{36}$/.test(u.pathname)?"https://pulse-market-nine.vercel.app"+u.pathname:null}catch(e){return null}}
$("item-form").addEventListener("submit",e=>{e.preventDefault();if(!shop)return;
 const title=$("item-title").value.trim(),link=validListing($("item-link").value.trim()),err=$("item-error");
 if(!title){err.textContent="Write an item title.";return}
 if(title.length>90){err.textContent="Keep the item title under 90 characters.";return}
 if(!link){err.textContent="Paste a PulseMarket listing link from pulse-market-nine.vercel.app.";return}
 if(shop.items.length>=50){err.textContent="This preview holds 50 items. Remove one on PulseMarket first.";return}
 shop.items.push({title,link});const ok=saveShop();
 if(!ok){shop.items.pop();err.textContent="Could not save on this phone \u2014 storage is full or blocked. The item was not added.";return}
 $("item-title").value="";$("item-link").value="";err.textContent="";renderMyShop();toast("Saved")});
function itemRow(title,link,label){const d=el("div",null,"item");d.appendChild(el("strong",title));
 const a=el("a",label||"See and Buy on PulseMarket","btn");a.href=link;a.rel="noopener noreferrer";d.appendChild(a);return d}
["Example Phone","Example Shoes","Example Watch","Example Bag"].forEach(t=>$("example-items").appendChild(itemRow(t,PM,"See Example on PulseMarket")));
function renderMyShop(){if(!shop)return;$("my-shop-name").textContent=shop.name;
 $("my-shop-meta").textContent="Seller ID: @"+shop.linkName+" · "+shop.country;
 $("my-shop-story").textContent=shop.story||"Good items, clear photos.";
 $("my-shop-status").textContent=shop.added?"Saved on this phone":"Preview Ready";
 $("shop-code").textContent="This shop preview lives on this phone only \u2014 the link does not open your shop for other people. Share your Seller ID @"+shop.linkName+" so people can find you on PulseMarket.";
 const box=$("my-items");box.replaceChildren();
 shop.items.forEach(it=>{const link=validListing(it.link);if(link)box.appendChild(itemRow(it.title,link))});
 $("no-items").hidden=shop.items.length>0}
function shopShareText(){return shop?("Find me on PulseMarket \u2014 my Seller ID is @"+shop.linkName+". Search that ID on PulseMarket to see my items and buy safely: "+PM):"See the Example Shop on PulseHub. Seller ID: @example_shop. Buy on PulseMarket: "+PM}
$("copy-shop").addEventListener("click",()=>copyText(shopShareText(),"Share text copied"));
$("share-shop").addEventListener("click",()=>shareText(shop?shop.name:"PulseHub Shop",shopShareText()));
$("example-share").addEventListener("click",()=>shareText("Example Shop",shopShareText()));
$("added-shop").addEventListener("click",()=>{if(!shop)return;shop.added=true;if(!saveShop()){shop.added=false;toast("Could not save on this phone \u2014 storage is full or blocked");return}renderMyShop();toast("Link check pending")});
let reportTarget="Example Shop";
function openReport(target){reportTarget=target;$("report-error").textContent="";$("report-result").hidden=true;shopPanels("report-box")}
$("example-report").addEventListener("click",()=>openReport("Example Shop"));
$("report-my-shop").addEventListener("click",()=>openReport(shop?shop.name+" ("+shop.linkName+")":"My Shop"));
$("submit-report").addEventListener("click",async()=>{const r=document.querySelector('input[name="report-reason"]:checked');
 if(!r){$("report-error").textContent="Choose a reason first.";return}
 const text="PulseHub report: "+reportTarget+" · Reason: "+r.value+" · Page: "+cleanUrl()+"#shops";
 if(reportTarget==="Example Shop")$("example-shop").dataset.reported="1";
 const out=$("report-result");out.hidden=false;
 out.textContent="Not sent from this preview. Copy saved — email it to pulsemarketsupport@gmail.com with only the shop name, Seller ID and reason. Never send private codes or payment screenshots.";
 await copyText(text,"Report copied")});
$("shop-search-btn").addEventListener("click",()=>{const raw=$("shop-search-input").value.trim().replace(/^@+/,"").toLowerCase(),out=$("shop-search-result");
 if(!raw){out.textContent="Type a Seller ID first, like @richardshop.";return}
 if(shop&&raw.toLowerCase()===shop.linkName.toLowerCase()){renderMyShop();shopPanels("my-shop");return}
 out.textContent="No live shop found for \""+raw+"\" yet. Nothing was sent anywhere. Check the Seller ID spelling."});

/* Price Check */
const GUIDES={
Phone:{keys:["phone","iphone","samsung","android"],checks:["Screen has crack, lines or bad touch","Battery does not last well or charging port is bad","Camera, speaker or buttons have a problem","Face ID / fingerprint does not work","Phone is locked to an account"],qs:["Can you show the screen and battery clearly?","Is the phone locked to any account?","Has the screen or battery been replaced?"]},
Laptop:{keys:["laptop","macbook","computer"],checks:["Screen has dead pixels or lines","Keyboard or trackpad has a problem","Battery does not hold charge","Charging or USB ports do not work","Laptop is locked to an account"],qs:["How many hours does the battery last off charger?","Does the original charger come with it?","Any repair history I should know?"]},
Shoes:{keys:["shoe","shoes","sneaker","sneakers"],checks:["Sole is worn or heel drags","Stitching or glue is opening","Inner size tag does not match listing","Strong odour or hidden scuffs","No real photos of both shoes"],qs:["True to size or runs small?","Can you show the inner size label?","Any hidden damage?"]},
Watch:{keys:["watch"],checks:["Crown or buttons do not click cleanly","Glass has deep scratches","Clasp or strap is weak","Watch does not keep accurate time","Model does not match caseback"],qs:["When was battery or service last changed?","Original box or extra links included?","Any fault I should know?"]},
Bag:{keys:["bag","handbag","backpack"],checks:["Zipper does not glide smoothly","Corners or base are badly worn","Lining has tears or stains","Strap or hardware feels weak","Stitching is uneven or opening"],qs:["Any peeling on handles or lining?","Exact measurements or size?","Any hidden stain or tear?"]},
Car:{keys:["car","corolla","sedan","vehicle"],checks:["Dents or mismatched paint","Engine smokes or starts badly when cold","AC or dashboard warning lights have problems","Tyres are worn or no spare","Papers and chassis number do not match"],qs:["Any recent repairs or warning lights?","Can we inspect in daylight at a safe public spot?","Are all papers complete?"]}};
let activeCat="Phone",guideCat=null,lastResult="";
Object.keys(GUIDES).forEach(cat=>{const b=el("button",cat,"chip");b.type="button";b.setAttribute("aria-pressed",cat===activeCat?"true":"false");
 b.addEventListener("click",()=>{activeCat=cat;document.querySelectorAll("#check-chips .chip").forEach(c=>c.setAttribute("aria-pressed",c===b?"true":"false"))});
 $("check-chips").appendChild(b)});
function showGuide(cat){guideCat=cat;$("check-empty").hidden=true;$("check-result").hidden=true;$("check-guide").hidden=false;
 $("guide-title").textContent=cat+" Price Check";
 const box=$("guide-checks");box.replaceChildren();
 GUIDES[cat].checks.forEach(text=>{const lab=el("label",null,"check");const c=document.createElement("input");c.type="checkbox";c.className="problem";
  lab.append(c,el("span",text));box.appendChild(lab)});
 const q=$("guide-questions");q.replaceChildren();GUIDES[cat].qs.forEach(text=>q.appendChild(el("li",text)))}
$("check-start").addEventListener("click",()=>{const q=$("check-search").value.trim().toLowerCase();
 if(!q){showGuide(activeCat);return}
 const found=Object.keys(GUIDES).find(cat=>GUIDES[cat].keys.some(k=>q.includes(k)));
 if(found){activeCat=found;document.querySelectorAll("#check-chips .chip").forEach(c=>c.setAttribute("aria-pressed",c.textContent===found?"true":"false"));showGuide(found)}
 else{$("check-guide").hidden=true;$("check-result").hidden=true;$("check-empty").hidden=false;
  $("check-empty-text").textContent="No check guide yet for \""+q+"\". Try phone, laptop, shoes, watch, bag or car."}});
function clearCheck(){$("check-search").value="";$("seller-price").value="";$("check-guide").hidden=true;$("check-empty").hidden=true;$("check-result").hidden=true;lastResult=""}
$("check-clear").addEventListener("click",clearCheck);$("check-empty-clear").addEventListener("click",clearCheck);
$("check-use-chip").addEventListener("click",()=>showGuide(activeCat));
$("check-another").addEventListener("click",()=>{clearCheck();$("check-search").focus()});
$("check-result-btn").addEventListener("click",()=>{if(!guideCat)return;
 const problems=document.querySelectorAll("#guide-checks .problem:checked").length;
 const words=problems<=1?"Few problems ticked. Still check the item well.":problems<=3?"Some problems ticked. Ask the seller clear questions.":"Many problems ticked. Check very well before you pay.";
 let price=$("seller-price").value.trim(); if(price&&!(Number(price)>0)){toast("Enter a price above 0");return}
 lastResult="PulseHub Price Check: "+guideCat+" in "+country+". "+problems+" problems ticked. "+words+(price?" Seller price entered: "+price+". No dated range yet, so compare live listings before paying.":"")+" Estimate only. Final price and fee on PulseMarket: "+PM;
 $("result-text").textContent=lastResult;$("check-result").hidden=false;$("check-result").scrollIntoView({behavior:"smooth"})});
$("copy-result").addEventListener("click",()=>{if(lastResult)copyText(lastResult,"Result copied")});
$("ai-clip-btn").addEventListener("click",()=>{const item=($("check-search").value.trim()||activeCat);
 $("ai-clip-text").textContent="Hook: "+item+" — check the condition before you pay. Caption: "+item+" on PulseMarket. Money held until buyer confirms, or 48-hour auto-release. #PulseMarket #BuySafe";});

/* Learn */
const LESSONS=[
["Take Clear Item Photos",["Clean the lens — wipe your phone camera first.","Show every side — front, back and close photos.","Use bright light — avoid dark shadow."],"Take 3 clear photos of one item.","market","List an Item on PulseMarket"],
["Write a Title Buyers Understand",["Start with item name.","Add model, size or colour.","Add condition: New, Used, or Used with small marks."],"Rewrite one item title.","market","Open PulseMarket"],
["Price Your Item Fair",["Check similar items first.","Check condition and age.","Leave small room to talk."],"Check the price of one item.","check","Open Price Check"],
["Show True Condition",["Show marks clearly in close photos.","Write every fault.","Show missing parts."],"Write true condition in 3 short lines.","market","Open PulseMarket"],
["Write a Short Item Story",["Say what it is.","Say how you used it.","Say why you are selling."],"Write 3 short lines about one item.","market","Open PulseMarket"],
["Answer Buyer Messages Well",["Answer the question first.","Keep words short and clear.","Keep payment on PulseMarket."],"Save one polite reply.","market","Open PulseMarket"],
["Pack an Item Well",["Wrap soft parts so it does not scratch.","Use a strong box or bag.","Write the label clear."],"Pack one item ready.","none",""],
["Cash Face to Face Basics",["Meet in a public place.","Check the item together.","Count cash before you leave."],"Pick one public meet place.","market","Open PulseMarket"],
["Share Your Seller ID",["Copy your share text with your Seller ID.","Post it with item photo or video.","Put your Seller ID in your bio if you can."],"Share your Seller ID in one place so people find you on PulseMarket.","shops","Open My Shop"],
["Clean and Test Before Selling",["Clean dust, stains and fingerprints.","Test every part.","Charge battery if needed."],"Clean and test one item.","market","List an Item on PulseMarket"]];
let done=[];try{done=JSON.parse(localStorage.getItem("pulsehub_learn_done_v1")||"[]")}catch(e){}
if(!Array.isArray(done))done=[];done=[...new Set(done.filter(id=>Number.isInteger(id)&&id>=1&&id<=10))];
let currentLesson=1;
function saveDone(){try{localStorage.setItem("pulsehub_learn_done_v1",JSON.stringify(done))}catch(e){}}
function nextLesson(){for(let i=1;i<=10;i++)if(!done.includes(i))return i;return null}
function renderLearn(){const n=done.length;
 document.querySelectorAll("[data-learn-text]").forEach(e=>e.textContent=n+" of 10 lessons done");
 document.querySelectorAll("[data-learn-fill]").forEach(e=>e.style.width=(n*10)+"%");
 const next=nextLesson();$("learn-start").textContent=n===0?"Start Lesson 1":next?"Continue Lesson "+next:"See Finish";
 const list=$("lesson-list");list.replaceChildren();
 LESSONS.forEach((lesson,i)=>{const id=i+1,isDone=done.includes(id),b=el("button",null,"lesson");b.type="button";
  const num=el("span",isDone?"✓":String(id),"num"+(isDone?" done":""));
  const mid=el("span");mid.append(el("strong",lesson[0]),el("span","2 min"+(isDone?" · Done":""),"muted small"));
  b.append(num,mid);b.addEventListener("click",()=>openLesson(id));list.appendChild(b)})}
function learnPanels(show){["learn-list","lesson-view","learn-done"].forEach(id=>$(id).hidden=id!==show)}
function openLesson(id){currentLesson=id;const lesson=LESSONS[id-1];
 $("lesson-meta").textContent="Lesson "+id+" of 10";$("lesson-title").textContent=lesson[0];$("lesson-task").textContent=lesson[2];
 const steps=$("lesson-steps");steps.replaceChildren();
 lesson[1].forEach((text,i)=>{const li=el("li");li.append(el("span",String(i+1),"num"),el("span",text));steps.appendChild(li)});
 const action=$("lesson-action");action.replaceChildren();
 if(lesson[3]==="market"){const a=el("a",lesson[4],"btn");a.href=PM;a.rel="noopener noreferrer";action.appendChild(a)}
 else if(lesson[3]!=="none"){const b=el("button",lesson[4],"btn coral");b.type="button";b.addEventListener("click",()=>go(lesson[3]));action.appendChild(b)}
 updateLessonButtons();learnPanels("lesson-view");window.scrollTo(0,0)}
function updateLessonButtons(){const isDone=done.includes(currentLesson);
 $("lesson-done").textContent=isDone?"Done ✓":"Mark Done";$("lesson-done").disabled=isDone;
 $("lesson-done").className=isDone?"btn grey":"btn coral";
 $("lesson-next").hidden=!isDone;$("lesson-next").textContent=done.length===10?"See Finish":"Next Lesson"}
$("learn-start").addEventListener("click",()=>{const n=nextLesson();n?openLesson(n):learnPanels("learn-done")});
$("lesson-back").addEventListener("click",()=>{renderLearn();learnPanels("learn-list")});
$("done-back").addEventListener("click",()=>{renderLearn();learnPanels("learn-list")});
$("lesson-done").addEventListener("click",()=>{if(!done.includes(currentLesson)){done.push(currentLesson);done.sort((a,b)=>a-b);saveDone();toast("Lesson done")}renderLearn();updateLessonButtons();refreshStatus()});
$("lesson-next").addEventListener("click",()=>{const after=LESSONS.findIndex((_,i)=>i+1>currentLesson&&!done.includes(i+1));
 const next=after>=0?after+1:nextLesson();next?openLesson(next):learnPanels("learn-done")});
$("share-progress").addEventListener("click",()=>shareText("PulseHub Learn","I finished "+done.length+" of 10 PulseHub seller lessons."));

function refreshStatus(){renderLearn();
 const status=shop?(shop.added?"Shop: saved on this phone":"Shop preview ready"):"No shop yet";
 $("home-shop-status").textContent=status;$("me-shop-status").textContent=status;
 $("open-my-shop").hidden=!shop;
 $("shop-home-title").textContent=shop?shop.name:"No shop yet";
 $("shop-home-text").textContent=shop?"Preview saved on this phone. Open it, add items, copy or share.":"Make a shop preview saved on this phone, or see the example first."}
appReady=true;refreshStatus();if(shop)renderMyShop();
