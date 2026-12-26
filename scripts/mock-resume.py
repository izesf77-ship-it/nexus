from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import json
from pathlib import Path
user = dict(id='01J00000000000000000000000',username='testuser',display_name='Session Test')
def pair(n):
    return dict(session_id='sid',access_token='access'+str(n),refresh_token='refresh'+str(n),access_expires_at='',refresh_expires_at='')
class Mock(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def reply(self,status,data):
        self.send_response(status)
        self.send_header('Content-Type','application/json')
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())
    def handle_api(self):
        path=self.path.split('?')[0]
        body=self.rfile.read(int(self.headers.get('Content-Length',0)))
        if path.startswith(('/v1/auth/','/v1/recovery/','/v1/users/me','/v1/lookup','/v1/chats')):
            print(path,flush=True)
        if path=='/v1/auth/login':
            device=json.loads(body)['device']
            return self.reply(200,dict(user=user,device=dict(id=device.get('device_id','phone'),platform='android',name='Android'),tokens=pair(0)))
        if path.startswith('/v1/lookup/'): return self.reply(200,user)
        if path=='/v1/auth/refresh':
            if json.loads(body)['refresh_token']!='refresh0': return self.reply(401,{})
            return self.reply(200,pair(1))
        if path=='/v1/users/me':
            expected='Bearer access1' if Path('expired').exists() else 'Bearer access0'
            if self.headers.get('Authorization')!=expected: return self.reply(401,{})
            return self.reply(200,user)
        if path=='/v1/chats':
            return self.reply(200,[dict(id='security',type='system',official=True,title='NEXUS',created_by='local',last_seq=0,unread_count=0,member_count=1)])
        self.reply(404,dict(code='not_found'))
    do_POST=do_GET=do_PUT=do_DELETE=handle_api
ThreadingHTTPServer(('127.0.0.1',19852),Mock).serve_forever()
