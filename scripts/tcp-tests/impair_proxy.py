#!/usr/bin/env python3
"""TCP impairment proxy: listen LPORT, forward to DHOST:DPORT.
Each direction: random chunk splitting (1..maxchunk bytes), fixed latency, bandwidth cap.
Optional: kill every connection after N seconds (--kill-after) to test reconnection.
"""
import asyncio, random, argparse, time

ap = argparse.ArgumentParser()
ap.add_argument("--listen", default="0.0.0.0:8443")
ap.add_argument("--dest", default="127.0.0.1:7777")
ap.add_argument("--delay", type=float, default=0.04)      # one-way seconds
ap.add_argument("--rate", type=float, default=30e6)       # bits/s per direction per conn
ap.add_argument("--maxchunk", type=int, default=700)
ap.add_argument("--kill-after", type=float, default=0)
a = ap.parse_args()
lh, lp = a.listen.rsplit(":", 1); dh, dp = a.dest.rsplit(":", 1)

async def pump(r, w, tag):
    q = asyncio.Queue(maxsize=2048)       # bounded -> backpressure towards sender
    async def reader():
        while True:
            d = await r.read(65536)
            if not d:
                await q.put(None); return
            i = 0
            while i < len(d):
                n = random.randint(1, a.maxchunk)
                await q.put((time.monotonic() + a.delay, d[i:i+n])); i += n
    async def writer():
        debt = 0.0; last = time.monotonic()
        while True:
            it = await q.get()
            if it is None:
                break
            t, chunk = it
            dt = t - time.monotonic()
            if dt > 0: await asyncio.sleep(dt)
            w.write(chunk)
            now = time.monotonic(); debt = max(0.0, debt - (now - last)) + len(chunk) * 8 / a.rate; last = now
            if debt > 0.005:
                await w.drain(); await asyncio.sleep(debt); last = time.monotonic(); debt = 0.0
        w.close()
    await asyncio.gather(reader(), writer(), return_exceptions=True)

async def handle(cr, cw):
    try:
        sr, sw = await asyncio.open_connection(dh, int(dp))
    except Exception:
        cw.close(); return
    t = asyncio.gather(pump(cr, sw, "up"), pump(sr, cw, "down"), return_exceptions=True)
    if a.kill_after:
        try:
            await asyncio.wait_for(t, a.kill_after)
        except asyncio.TimeoutError:
            cw.transport.abort(); sw.transport.abort()
    else:
        await t

async def main():
    s = await asyncio.start_server(handle, lh, int(lp))
    async with s: await s.serve_forever()
asyncio.run(main())
