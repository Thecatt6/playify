"use strict";
const $=id=>document.getElementById(id);
let sessions=[], targets=[], queueKey="", dragging=null, joining=false, guild="", state=null, player=null, presence=null, retry=null, wait=null;
const url=path=>(location.protocol==="https:"?"wss:":"ws:")+"//"+location.host+path;
async function api(path,body){
  const res=await fetch(path,body===undefined?{}:{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(body)});
  const data=await res.json(); if(!res.ok)throw Error(data.message||data.error); return data;
}
const shared=()=>sessions.some(s=>s.guild_id===guild);
const canJoin=()=>targets.some(t=>t.guild_id===guild&&t.can_join);
const choices=()=>[...sessions,...targets.filter(t=>!sessions.some(s=>s.guild_id===t.guild_id))];
function render(){
  const p=state?.playback||{}, s=state?.settings||{};
  $("track").textContent=p.current?.title||"Nothing playing"; $("artist").textContent=p.current?.artist||"";
  $("volume").textContent=state?s.volume+"%":"—";
  document.querySelectorAll("[data-action]").forEach(b=>{b.disabled=!state;b.classList.toggle("active",b.dataset.action==="toggle"?p.state==="playing":!!s[b.dataset.action]);});
  $("search").querySelector("button").disabled=joining||(!state&&!canJoin());
  $("join").hidden=shared()||!canJoin(); $("join").disabled=joining;
  renderQueue();
}
function connect(){
  clearTimeout(retry); if(player){player.onclose=null;player.close();player=null;}
  state=null;queueKey="";dragging=null;render();
  if(!guild||!shared()){$("status").textContent=!guild?"Join a Discord voice channel":canJoin()?"Ready to join your channel":"Playify is in another channel";return;}
  $("status").textContent="Connecting…";
  const socket=player=new WebSocket(url("/ws?guild_id="+encodeURIComponent(guild)));
  socket.onmessage=e=>{if(socket!==player)return;const m=JSON.parse(e.data);if(m.type==="state"){state=m.data;$("status").textContent="Live · "+state.session.channel_name;render();}if(m.type==="revoked"){state=null;render();}};
  socket.onclose=e=>{if(socket!==player)return;state=null;render();if(e.code===4001){boot();return;}$("status").textContent="Waiting for voice…";retry=setTimeout(connect,2000);};
}
function update(next,voice=[]){
  const old=guild, wasShared=shared();sessions=next;targets=voice;
  const list=choices();guild=list.some(s=>s.guild_id===guild)?guild:list[0]?.guild_id||"";
  $("servers").replaceChildren(...list.map(s=>new Option(s.guild_name+" · "+s.channel_name,s.guild_id)));
  $("servers").hidden=!list.length;$("servers").value=guild;
  if(guild!==old||wasShared!==shared()||!player||player.readyState>=2)connect();
  else render();
}
function watch(){
  if(presence){presence.onclose=null;presence.close();}clearTimeout(wait);
  presence=new WebSocket(url("/ws/presence"));
  presence.onmessage=e=>{const m=JSON.parse(e.data);if(m.type==="presence")update(m.sessions,m.voice_targets||[]);};
  presence.onclose=e=>{if(e.code===4001){boot();return;}wait=setTimeout(watch,2000);};
}
async function boot(){
  try{const me=await api("/api/me");$("login").hidden=true;$("link").hidden=!!me.user.dev;$("revoke").hidden=!!me.user.dev;update(me.sessions,me.voice_targets||[]);watch();}
  catch(e){if(presence){presence.onclose=null;presence.close();}clearTimeout(wait);update([]);$("status").textContent=e.message;$("login").hidden=false;$("link").hidden=true;$("revoke").hidden=true;}
}
async function action(name,data={}){
  if(!guild||(!state&&!((name==="join"||name==="play")&&canJoin())))return false;
  const connectAction=name==="join"||name==="play";
  if(connectAction&&joining)return false;
  if(connectAction){joining=true;render();}
  try{const r=await api("/api/action",{guild_id:guild,action:name,data});$("message").textContent=r.message||"Done";return true;}
  catch(e){$("message").textContent=e.message;return false;}
  finally{if(connectAction){joining=false;render();}}
}
function renderQueue(){
  const q=state?.queue;
  $("queue").hidden=!q;
  if(!q||dragging)return;
  if(queueKey===q.revision)return;
  queueKey=q.revision;
  $("queueCount").textContent=q.count+" songs · drag to reorder";
  $("queueItems").replaceChildren(...(q.items||[]).map((track,i,arr)=>{
    const li=document.createElement("li");li.draggable=true;
    const label=document.createElement("div");const title=document.createElement("strong"),artist=document.createElement("small");
    title.textContent=track.title;artist.textContent=track.artist||"";label.append(title,artist);li.append(label);
    const command=(name,data)=>action(name,{...data,revision:q.revision});
    for(const [text,tooltip,callback,disabled] of [
      ["↑","Move up",()=>command("move",{from:track.index,to:arr[i-1].index}),i===0],
      ["↓","Move down",()=>command("move",{from:track.index,to:arr[i+1].index}),i===arr.length-1],
      ["▶","Play now",()=>command("jump",{index:track.index}),false],
      ["×","Remove",()=>command("remove",{index:track.index}),false]]){
      const b=document.createElement("button");b.textContent=text;b.title=tooltip;b.setAttribute("aria-label",tooltip);b.disabled=disabled;b.onclick=callback;li.append(b);
    }
    li.ondragstart=e=>{dragging={index:track.index,revision:q.revision};e.dataTransfer.effectAllowed="move";e.dataTransfer.setData("text/plain",String(track.index));};
    li.ondragover=e=>{if(dragging){e.preventDefault();li.classList.add("drag-over");}};
    li.ondragleave=()=>li.classList.remove("drag-over");
    li.ondrop=e=>{e.preventDefault();li.classList.remove("drag-over");const source=dragging;dragging=null;if(source)action("move",{from:source.index,to:track.index,revision:source.revision});renderQueue();};
    li.ondragend=()=>{dragging=null;renderQueue();};
    return li;
  }));
}
$("join").onclick=()=>action("join");
$("servers").onchange=e=>{guild=e.target.value;connect();};
$("keys").onclick=e=>{const b=e.target.closest("button");if(!b||b.disabled)return;const n=b.dataset.action;if(n==="stop"&&!confirm("Stop playback and disconnect?"))return;action(n,n==="volume"?{volume:Math.min(200,Math.max(0,state.settings.volume+Number(b.dataset.step)))}:{});};
$("search").onsubmit=async e=>{e.preventDefault();if(await action("play",{query:$("query").value}))$("query").value="";};
$("link").onclick=async()=>{try{const r=await api("/api/device/link",{});$("code").value=r.code;$("pairing").hidden=false;}catch(e){$("message").textContent=e.message;}};
$("copy").onclick=async()=>{try{await navigator.clipboard.writeText($("code").value);$("message").textContent="Copied";}catch(e){$("code").select();}};
$("revoke").onclick=async()=>{if(confirm("Disconnect all linked companion apps?"))try{await api("/api/device/revoke",{});$("message").textContent="All apps unlinked";$("pairing").hidden=true;}catch(e){$("message").textContent=e.message;}};
render();boot();
