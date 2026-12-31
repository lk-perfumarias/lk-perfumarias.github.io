/* Guarda só a casca do aplicativo, para abrir sem internet. Os dados nunca passam por aqui. */
const CACHE='lk-5ab41ba9',CASCA=['./','icone-180.png','icone-192.png','app.webmanifest'];
self.addEventListener('install',e=>{self.skipWaiting();e.waitUntil(caches.open(CACHE).then(c=>c.addAll(CASCA)))});
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(l=>Promise.all(l.filter(k=>k.startsWith('lk-')&&k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',e=>{const u=new URL(e.request.url);if(e.request.method!=='GET')return;
  // fotos dos produtos: o nome nunca se repete, então a cópia guardada vale sempre e aparece sem internet
  if(u.pathname.includes('/storage/v1/object/public/fotos/')){e.respondWith((async()=>{const c=await caches.open('fotos-lk'),g=await c.match(u.href);if(g)return g;try{const r=await fetch(u.href,{mode:'cors',credentials:'omit'});if(r.ok)c.put(u.href,r.clone()).catch(()=>{});return r}catch{return Response.error()}})());return}
  if(u.origin!==location.origin)return;
  if(e.request.mode==='navigate'){e.respondWith((async()=>{const c=await caches.open(CACHE);try{const r=await Promise.race([fetch(e.request),new Promise((_,n)=>setTimeout(()=>n(Error('lento')),5000))]);if(r.ok)c.put('./',r.clone());return r}catch{return(await c.match('./'))||fetch(e.request)}})());return}
  e.respondWith(caches.match(e.request).then(r=>r||fetch(e.request)))});
