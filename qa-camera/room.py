"""One disposable test room on the emulator host, no Nexus account."""
import base64, json, hmac, hashlib, time
from pathlib import Path
def enc(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=')
def field(obj):
    return enc(json.dumps(obj).encode())
head = field(dict(alg="HS256",typ="JWT"))
claim = field(dict(iss="devkey", sub="emulator", exp=int(time.time())+1500, video=dict(room="qa",roomJoin=True)))
body = head + b'.' + claim
jwt = body + b'.' + enc(hmac.new(b"secret",body,hashlib.sha256).digest())
file=Path("qa-camera/src/main/java/Launch.kt")
file.write_text(file.read_text().replace('"test"', '"'+jwt.decode()+'"'))
claim = field(dict(iss="devkey", sub="observer", exp=int(time.time())+1500, video=dict(room="qa",roomJoin=True,canPublish=False)))
body = head + b'.' + claim
jwt = body + b'.' + enc(hmac.new(b"secret",body,hashlib.sha256).digest())
file=Path("qa-camera/src/main/java/Peer.kt")
file.write_text(file.read_text().replace('"test-peer"', '"'+jwt.decode()+'"'))
