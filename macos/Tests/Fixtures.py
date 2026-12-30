from http.server import HTTPServer,BaseHTTPRequestHandler
import json,sys,urllib.parse
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_GET(self):
        assert self.headers["Host"]=="127.0.0.1:18180"
        u=urllib.parse.urlparse(self.path)
        if u.path=='/health':result={'service':'FilmStudio','protocol':2}
        elif u.path=='/api/status':
            result=dict(gpus=[dict(index=i,name='RTX 3090',used_mb=50 if i<6 else 18000,total_mb=24576,util=0 if i<6 else 89,temp=32+i*3,nvlink='NVLink 0↔1' if i<2 else 'PCIe',idle=i<6) for i in range(8)],
                        instances=[dict(port=i,status='就绪' if i==8188 else '已停止',live=i==8188,count=1 if i==8188 else None,gpus=[6,7] if i==8188 else []) for i in range(8188,8192)])
        elif u.path=='/api/exports':
            cursor=urllib.parse.parse_qs(u.query).get('cursor',[None])[0]
            assert cursor in [None,'页+ /2']
            result=dict(items=[dict(rel=f"8188/镜头 {n}.mp4",bytes=9,mtime_ns=str(n),ready=n<69) for n in (range(60) if cursor is None else range(60,70))],next_cursor='页+ /2' if not cursor else None)
        elif u.path.startswith('/api/verify/'):
            rel=urllib.parse.unquote(u.path[len('/api/verify/'):])
            assert rel=='8188/镜头 68.mp4'
            result=dict(rel=rel,bytes=9,mtime_ns='68',ready=True)
        elif u.path=='/redirect':
            self.send_response(302);self.send_header('Location','/health');self.end_headers();return
        else: self.send_error(404);return
        self.respond(result)
    def respond(self,result):
        b=json.dumps(result).encode()
        self.send_response(200);self.send_header('Content-Length',str(len(b)));self.end_headers();self.wfile.write(b)
    def do_POST(self):
        assert self.headers['Origin']=='http://127.0.0.1:18180'
        assert json.loads(self.rfile.read(int(self.headers['Content-Length'])))=={'port':8189,'gpus':[0,1]}
        self.respond({'ok':True,'message':'ok'})
server=HTTPServer(('127.0.0.1',0),Handler)
with open(sys.argv[1],'w') as out:print(server.server_port,file=out)
server.serve_forever()
