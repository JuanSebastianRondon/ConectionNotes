#!/usr/bin/env python3
"""Servidor de notas .md para red local. Solo libreria estandar.
Uso: python server.py   (Ctrl+C para apagarlo)
Los archivos viven en la carpeta ./notas junto a este script.
"""
import hmac, http.server, json, os, secrets, socket, sys, time, urllib.parse
from pathlib import Path

# Dentro de un .exe, __file__ apunta a una carpeta temporal que se borra al cerrar,
# asi que las notas se guardan junto al propio ejecutable.
BASE = Path(sys.executable).parent if getattr(sys, "frozen", False) else Path(__file__).parent
DIR = BASE / "notas"
DIR.mkdir(exist_ok=True)
PORT = 8000
MAX_BODY = 2 * 1024 * 1024


def load_token():
    # clave.txt se crea sola la primera vez, junto a la carpeta notas
    f = BASE / "clave.txt"
    if not f.exists():
        alphabet = "abcdefghjkmnpqrstuvwxyz23456789"
        f.write_text("".join(secrets.choice(alphabet) for _ in range(6)))
    return f.read_text().strip()


TOKEN = load_token()

PAGE = """<!doctype html>
<html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Notas</title>
<style>
  body{margin:0;font-family:system-ui,sans-serif;display:flex;flex-direction:column;height:100vh;background:#111;color:#eee}
  header{display:flex;gap:8px;padding:8px;background:#1b1b1b;align-items:center}
  select,button{font-size:16px;padding:6px 10px;background:#2a2a2a;color:#eee;border:1px solid #444;border-radius:6px}
  select{flex:1;min-width:0}
  #s{font-size:12px;opacity:.7;padding:6px 8px}
  textarea{flex:1;border:0;padding:12px;font:16px/1.5 ui-monospace,monospace;background:#111;color:#eee;resize:none;outline:none}
</style></head><body>
<header><select id="f"></select><button id="n">Nueva</button></header>
<textarea id="t" spellcheck="false" placeholder="Escribe aqui"></textarea>
<div id="s">cargando</div>
<script>
const ta=document.querySelector('#t'), sel=document.querySelector('#f'), st=document.querySelector('#s');
let cur=null, timer=null;
const key=n=>'note:'+n;
const getLocal=n=>JSON.parse(localStorage.getItem(key(n))||'null');
const setLocal=(n,o)=>localStorage.setItem(key(n),JSON.stringify(o));
let token=localStorage.getItem('tok')||'';
async function api(path,opt={}){
  opt.headers={'X-Token':token};
  let r=await fetch(path,opt);
  if(r.status===401){token=prompt('Clave del servidor')||'';localStorage.setItem('tok',token);opt.headers={'X-Token':token};r=await fetch(path,opt);}
  return {status:r.status,data:await r.json()};
}

async function loadList(select){
  const {data}=await api('/api/files');
  sel.innerHTML='';
  data.files.forEach(f=>{const o=document.createElement('option');o.textContent=f.name;sel.appendChild(o);});
  const name=select||(data.files[0]&&data.files[0].name);
  if(name){sel.value=name;await openFile(name);}
}
async function openFile(name){
  cur=name;
  const l=getLocal(name);
  try{
    const {data}=await api('/api/file?name='+encodeURIComponent(name));
    if(l && l.mtime>data.mtime){ta.value=l.content;await push();}
    else{ta.value=data.content;setLocal(name,{content:data.content,mtime:data.mtime});st.textContent='sincronizado';}
  }catch(e){
    if(l){ta.value=l.content;st.textContent='sin conexion, usando borrador local';}
    else st.textContent='sin conexion';
  }
}
async function push(){
  const l=getLocal(cur); if(!l) return;
  try{
    const {status,data}=await api('/api/file?name='+encodeURIComponent(cur),
      {method:'PUT',body:JSON.stringify({content:l.content,mtime:l.mtime})});
    if(status===409){ta.value=data.content;setLocal(cur,{content:data.content,mtime:data.mtime});st.textContent='habia una version mas nueva en el PC, cargada';}
    else st.textContent='sincronizado';
  }catch(e){st.textContent='sin conexion, guardado local';}
}
ta.addEventListener('input',()=>{
  if(!cur) return;
  setLocal(cur,{content:ta.value,mtime:Date.now()});
  st.textContent='guardando...';
  clearTimeout(timer); timer=setTimeout(push,800);
});
sel.addEventListener('change',()=>openFile(sel.value));
document.querySelector('#n').addEventListener('click',async()=>{
  let name=prompt('Nombre del archivo'); if(!name) return;
  if(!name.endsWith('.md')) name+='.md';
  await api('/api/file?name='+encodeURIComponent(name),{method:'PUT',body:JSON.stringify({content:'',mtime:Date.now()})});
  await loadList(name);
});
loadList();
</script></body></html>"""


def safe(name):
    name = os.path.basename(name or "").strip()
    if not name or name.startswith("."):
        return None
    if not name.endswith(".md"):
        name += ".md"
    return DIR / name


def mtime_ms(p):
    return round(p.stat().st_mtime * 1000)


# Notas borradas: nombre -> momento del borrado. Sirve para que el celular
# sepa que una nota ausente fue borrada y no que nunca existio.
TOMB = DIR / ".deleted.json"


def tombs():
    try:
        return json.loads(TOMB.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def save_tombs(t):
    TOMB.write_text(json.dumps(t), encoding="utf-8")


def forget(name):
    t = tombs()
    if t.pop(name, None) is not None:
        save_tombs(t)


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 10

    def send(self, code, body, ctype="application/json"):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def err(self, code, msg):
        self.send(code, json.dumps({"error": msg}))

    def authorized(self):
        got = self.headers.get("X-Token", "")
        return hmac.compare_digest(got.encode(), TOKEN.encode())

    def params(self):
        q = urllib.parse.urlparse(self.path)
        return q.path, urllib.parse.parse_qs(q.query)

    def do_GET(self):
        path, q = self.params()
        if path == "/":
            return self.send(200, PAGE, "text/html")
        if path.startswith("/api/") and not self.authorized():
            return self.err(401, "clave incorrecta")
        if path == "/api/files":
            items = [{"name": p.name, "mtime": mtime_ms(p)}
                     for p in sorted(DIR.glob("*.md"))
                     if p.is_file() and not p.name.startswith(".")]
            return self.send(200, json.dumps({"files": items, "deleted": tombs()}))
        if path == "/api/file":
            f = safe(q.get("name", [""])[0])
            if not f or not f.is_file():
                return self.err(404, "no existe")
            return self.send(200, json.dumps({
                "content": f.read_text(encoding="utf-8"),
                "mtime": mtime_ms(f)}))
        self.err(404, "no encontrado")

    def do_PUT(self):
        path, q = self.params()
        if path != "/api/file":
            return self.err(404, "no encontrado")
        if not self.authorized():
            return self.err(401, "clave incorrecta")
        f = safe(q.get("name", [""])[0])
        if not f:
            return self.err(400, "nombre invalido")
        length = int(self.headers.get("Content-Length", 0))
        if length > MAX_BODY:
            return self.err(413, "archivo demasiado grande")
        try:
            body = json.loads(self.rfile.read(length))
            content = body["content"]
            client_mtime = int(body.get("mtime") or time.time() * 1000)
            if not isinstance(content, str):
                raise ValueError
        except (ValueError, KeyError, TypeError):
            return self.err(400, "cuerpo invalido")

        if f.is_file():
            server_mtime = mtime_ms(f)
            if server_mtime > client_mtime + 1000:
                return self.send(409, json.dumps({
                    "content": f.read_text(encoding="utf-8"),
                    "mtime": server_mtime}))

        # escritura atomica: si algo falla a medias, no queda el archivo roto
        tmp = DIR / f".{f.name}.tmp"
        tmp.write_text(content, encoding="utf-8")
        t = client_mtime / 1000
        os.utime(tmp, (t, t))
        os.replace(tmp, f)
        forget(f.name)
        self.send(200, json.dumps({"ok": True, "mtime": mtime_ms(f)}))

    def do_DELETE(self):
        path, q = self.params()
        if path != "/api/file":
            return self.err(404, "no encontrado")
        if not self.authorized():
            return self.err(401, "clave incorrecta")
        f = safe(q.get("name", [""])[0])
        if not f:
            return self.err(400, "nombre invalido")
        try:
            ts = int(float(q.get("ts", [time.time() * 1000])[0]))
        except ValueError:
            ts = int(time.time() * 1000)
        if f.is_file():
            f.unlink()
        t = tombs()
        t[f.name] = ts
        save_tombs(t)
        self.send(200, json.dumps({"ok": True}))

    def log_message(self, *a):
        pass


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


if __name__ == "__main__":
    print(f"Carpeta de notas: {DIR}")
    print(f"IP para la app del celular: {lan_ip()}")
    print(f"Navegador: http://{lan_ip()}:{PORT}")
    print("Ctrl+C para apagar")
    try:
        Server(("0.0.0.0", PORT), H).serve_forever()
    except KeyboardInterrupt:
        print("\nApagado")