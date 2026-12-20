"use strict";
const $=id=>document.getElementById(id);
let sessions=[], guild="", state=null, player=null, presence=null, retry=null, wait=null;
const url=path=>(location.protocol==="https:"?"wss:":"ws:")+"//"+location.host+path;
async function api(path,body){
  const res=await fetch(path,body===undefined?{}:{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(body)});
  const data=await res.json(); if(!res.ok)throw Error(data.message||data.error); return data;
}
function render(){
  const p=state?.playback||{}, s=state?.settings||{};
  $("track").textContent=p.current?.title||"Nothing playing"; $("artist").textContent=p.current?.artist||"";
  $("volume").textContent=state?s.volume+"%":"—";
  document.querySelectorAll("[data-action]").forEach(b=>{b.disabled=!state;b.classList.toggle("active",b.dataset.action==="toggle"?p.state==="playing":!!s[b.dataset.action]);});
  $("search").querySelector("button").disabled=!state;
}
function connect(){
  clearTimeout(retry); if(player){player.onclose=null;player.close();player=null;}
  state=null;render();
  if(!guild){$("status").textContent="Join Playify’s voice channel";return;}
  $("status").textContent="Connecting…";
  const socket=player=new WebSocket(url("/ws?guild_id="+encodeURIComponent(guild)));
  socket.onmessage=e=>{if(socket!==player)return;const m=JSON.parse(e.data);if(m.type==="state"){state=m.data;$("status").textContent="Live · "+state.session.channel_name;render();}if(m.type==="revoked"){state=null;render();}};
  socket.onclose=e=>{if(socket!==player)return;state=null;render();if(e.code===4001){boot();return;}$("status").textContent="Waiting for voice…";retry=setTimeout(connect,2000);};
}
function update(next){
  const old=guild;sessions=next;guild=sessions.some(s=>s.guild_id===guild)?guild:sessions[0]?.guild_id||"";
  $("servers").replaceChildren(...sessions.map(s=>new Option(s.guild_name+" · "+s.channel_name,s.guild_id)));
  $("servers").hidden=!sessions.length;$("servers").value=guild;
  if(guild!==old||!player||player.readyState>=2)connect();
}
function watch(){
  if(presence){presence.onclose=null;presence.close();}clearTimeout(wait);
  presence=new WebSocket(url("/ws/presence"));
  presence.onmessage=e=>{const m=JSON.parse(e.data);if(m.type==="presence")update(m.sessions);};
  presence.onclose=e=>{if(e.code===4001){boot();return;}wait=setTimeout(watch,2000);};
}
async function boot(){
  try{const me=await api("/api/me");$("login").hidden=true;$("link").hidden=!!me.user.dev;$("revoke").hidden=!!me.user.dev;update(me.sessions);watch();}
  catch(e){if(presence){presence.onclose=null;presence.close();}clearTimeout(wait);update([]);$("status").textContent=e.message;$("login").hidden=false;$("link").hidden=true;$("revoke").hidden=true;}
}
async function action(name,data={}){
  if(!state||!guild)return;
  try{const r=await api("/api/action",{guild_id:guild,action:name,data});$("message").textContent=r.message||"Done";}catch(e){$("message").textContent=e.message;}
}
$("servers").onchange=e=>{guild=e.target.value;connect();};
$("keys").onclick=e=>{const b=e.target.closest("button");if(!b||b.disabled)return;const n=b.dataset.action;if(n==="stop"&&!confirm("Stop playback and disconnect?"))return;action(n,n==="volume"?{volume:Math.min(200,Math.max(0,state.settings.volume+Number(b.dataset.step)))}:{});};
$("search").onsubmit=e=>{e.preventDefault();action("play",{query:$("query").value});};
$("link").onclick=async()=>{try{const r=await api("/api/device/link",{});$("code").value=r.code;$("pairing").hidden=false;}catch(e){$("message").textContent=e.message;}};
$("copy").onclick=async()=>{try{await navigator.clipboard.writeText($("code").value);$("message").textContent="Copied";}catch(e){$("code").select();}};
$("revoke").onclick=async()=>{if(confirm("Disconnect all linked companion apps?"))try{await api("/api/device/revoke",{});$("message").textContent="All apps unlinked";$("pairing").hidden=true;}catch(e){$("message").textContent=e.message;}};
render();boot();
