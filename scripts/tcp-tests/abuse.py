import socket, time, sys
H=("10.99.0.1",7777)
s=socket.create_connection(H); s.sendall(b"\xff\xff"+b"x"*10); s.settimeout(3)
try: r=s.recv(10); print("bad length frame -> closed by SN:", r==b"")
except Exception as e: print("bad length frame -> not closed", e)
idle=[socket.create_connection(H) for _ in range(200)]
print("opened 200 idle connections")
sys.stdout.flush(); time.sleep(float(sys.argv[1]))
closed=0
for c in idle:
    c.settimeout(0.2)
    try:
        if c.recv(1)==b"": closed+=1
    except socket.timeout: pass
    except Exception: closed+=1
print("idle connections closed by SN after %ss: %d/200"%(sys.argv[1],closed))
