# A tiny BluOS look-alike on this Mac: python3 fake-amp.py PORT
import http.server, sys, urllib.parse as u
S=dict(service='AirPlay',vol=30,stubborn=0)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(s,*a): pass
    def do_GET(s):
        p=u.urlparse(s.path); q={k:v[0] for k,v in u.parse_qs(p.query).items()}; b=''
        if p.path=='/reset': S.update(service='AirPlay',vol=int(q['volume']),stubborn=int(q['stubborn']))
        elif p.path=='/state': b=f"{S['service']} {S['vol']}"
        elif p.path=='/RadioBrowse': b='<radiotime service="Capture"><item text="Optical" id="input2" inputType="spdif" URL="Capture%3Ax"></item><item text="USB C" id="input6" type="audio" inputType="usb" URL="Capture%3Ahw%3AUAC2Gadget%2C0%2F1%2F32%2F2%3Fid%3Dinput6" typeIndex="usb-1"></item></radiotime>'
        elif p.path=='/Status': b=f"<status><service>{S['service']}</service>"+("<inputId>input6</inputId>" if S['service']=='Capture' else '')+f"<mute>0</mute><volume>{S['vol']}</volume></status>"
        elif p.path=='/Volume' and 'level' in q: S['vol']=int(q['level'])
        elif p.path=='/Play':
            if S['stubborn']>0: S['stubborn']-=1
            elif q.get('url')=='Capture:hw:UAC2Gadget,0/1/32/2?id=input6': S['service']='Capture'
        d=b.encode(); s.send_response(200); s.send_header('Content-Length',str(len(d))); s.end_headers(); s.wfile.write(d)
http.server.ThreadingHTTPServer(('',int(sys.argv[1])),H).serve_forever()
