"""Explicit HTTPS receiver. No microphone control, publication, or request logging."""
import argparse, base64, hashlib, hmac, ipaddress, json, os, secrets, sqlite3, ssl
import subprocess, sys, time, uuid
from http.server import HTTPServer, BaseHTTPRequestHandler
from pathlib import Path

def setup(where, host, test):
    where.mkdir(mode=0o700, parents=True, exist_ok=True)
    helper = where/'key'
    if not test and not helper.exists():
        subprocess.run(['swiftc', str(Path(__file__).with_name('key.swift')), '-o', str(helper)], check=True)
    cert, key = where/'cert.pem', where/'private.pem'
    if not cert.exists():
        secret = secrets.token_hex(16).encode()
        if not test:
            subprocess.run([str(helper), 'init'], input=secret, check=True)
        conf = where/'openssl.cnf'
        conf.write_text(f"""[req]
distinguished_name=dn
prompt=no
x509_extensions=server
[dn]
CN={host}
[server]
subjectAltName=IP:{host}
basicConstraints=critical,CA:FALSE
extendedKeyUsage=serverAuth
keyUsage=critical,digitalSignature,keyEncipherment
""")
        subprocess.run(['openssl','req','-new','-newkey','rsa:2048','-x509','-days','180',
                        '-sha256','-config',str(conf),'-keyout',str(key),'-out',str(cert),
                        '-passout','stdin'],input=secret+b'\n',stderr=subprocess.DEVNULL,check=True)
    else:
        if test: raise ValueError('test directory must be empty')
        secret = subprocess.check_output([str(helper)])
    pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest()[:32]
    return secret, pin, cert, key

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--listen', required=True)
    parser.add_argument('--pair',action='store_true')
    parser.add_argument('--test',type=Path)
    args=parser.parse_args()
    ip=ipaddress.ip_address(args.listen)
    if not any(ip in ipaddress.ip_network(n) for n in ('10.0.0.0/8','192.168.0.0/16','172.16.0.0/12','127.0.0.1/32')):
        parser.error('only loopback or a particular private IPv4 interface')
    if args.test and args.listen!='127.0.0.1': parser.error('tests are loopback only')
    os.umask(0o077)
    where=args.test or Path.home()/'Library/Application Support/StewardSyncOpen/WristNote/receiver'
    inbox=where/'inbox'
    secret,pin,cert,key=setup(where,args.listen,args.test)
    pair=f'{ip}/{pin}/{secret.decode()}'
    if args.pair:
        if not sys.stdout.isatty(): raise SystemExit('pair only in a private terminal')
        print('在手表输入此配对码，勿分享或记录。', pair)
        return
    inbox.mkdir(exist_ok=True)
    db=sqlite3.connect(where/'seen.db')
    db.execute('CREATE TABLE IF NOT EXISTS nonces(value TEXT PRIMARY KEY, at INTEGER)')
    db.execute('CREATE TABLE IF NOT EXISTS clips(id TEXT PRIMARY KEY, hash TEXT)')
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_POST(self):
            try: self.receive()
            except Exception: self.send_error(400)
        def receive(self):
            length=int(self.headers.get('Content-Length','0'))
            if self.path!='/v1/voice' or not 0<length<6000000 or self.headers.get('Transfer-Encoding'):
                self.send_error(413); return
            stamp,nonce,mac=self.headers['X-Voice'].split('.')
            if abs(int(stamp)-int(time.time()))>120 or str(uuid.UUID(nonce)).upper()!=nonce:
                self.send_error(403); return
            body=self.rfile.read(length)
            checksum=hashlib.sha256(body).hexdigest()
            auth=hmac.new(secret,f'{stamp}.{nonce}.{checksum}'.encode(),hashlib.sha256).hexdigest()
            if not hmac.compare_digest(mac,auth): self.send_error(403); return
            p=json.loads(body)
            sid=str(uuid.UUID(p['session']['id'])).upper()
            if (where.parent/'library'/('deleted-'+sid)).exists():
                self.send_error(410); return
            with db:
                db.execute('DELETE FROM nonces WHERE at < ?', (int(time.time())-300,))
                db.execute('INSERT INTO nonces VALUES(?,?)',(nonce,int(stamp)))
                if 'clip' in p:
                    c=p['clip']
                    audio=base64.b64decode(p['bytes'],validate=True)
                    if (c['session']!=sid or c['source']!=p['session']['source'] or c['version']!=1 or
                        not 0<=c['sequence']<=1000000 or not 0<len(audio)==c['bytes']<=4000000 or
                        hashlib.sha256(audio).hexdigest()!=c['sha256']): raise ValueError()
                    ref=f"{sid}-{c['sequence']}"
                    db.execute('INSERT OR IGNORE INTO clips VALUES(?,?)',(ref,c['sha256']))
                    if db.execute('SELECT hash FROM clips WHERE id=?',(ref,)).fetchone()[0]!=c['sha256']:
                        self.send_error(409); return
                tmp=inbox/(nonce+'.tmp')
                with tmp.open('xb') as stream:
                    stream.write(body); stream.flush(); os.fsync(stream.fileno())
                os.replace(tmp,inbox/(checksum+'.packet'))
            self.send_response(200); self.end_headers(); self.wfile.write(checksum.encode())
    class Receiver(HTTPServer):
        def get_request(self):
            sock,addr=super().get_request()
            sock.settimeout(12)
            return ctx.wrap_socket(sock,server_side=True),addr
        def handle_error(self,*args): pass
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(cert,key,password=secret)
    server=Receiver((args.listen,0 if args.test else 18443),Handler)
    if args.test: print(pair,server.server_port,flush=True)
    else: print('腕记接收器已启动，按 Ctrl-C 停止。',flush=True)
    server.serve_forever()
if __name__=='__main__': main()
