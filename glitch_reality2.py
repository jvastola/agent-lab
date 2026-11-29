import struct, zlib, random, math
W, H = 736, 420
random.seed(7)
vpx, vpy = W*0.56, H*0.46
horizon = H*0.44
px = [[None]*W for _ in range(H)]
def wallpaper(x, y):
    s = math.sin(x*0.35)*0.5+math.sin(x*0.11+2.0)*0.5
    base = 198 + s*14 + random.uniform(-9,9)
    return (base, base*0.87, base*0.55)
for y in range(H):
    for x in range(W):
        # default wall
        r,g,b = wallpaper(x,y)
        # ceiling
        if y < horizon:
            # perspective panels
            depth = 1.0 - y/horizon  # 1 far top? invert
            # converging ceiling: inside trapezoid?
            t = y/horizon
            half = W*0.5*(1-t*0.75)
            cx = abs(x-vpx)
            if cx < half:
                # panel grid glowing
                panel = (int((x+t*200)/34)%2==0) and (int((y+10)/22)%2==0)
                if panel:
                    flick = random.random()
                    if flick < 0.12: r,g,b = 25,24,20
                    elif flick < 0.2: r,g,b = 255,60,80
                    else: r,g,b = 255,252,235
                else:
                    r,g,b = 150,138,100
            else:
                r,g,b = 120,108,75
        else:
            # floor
            t = (y-horizon)/(H-horizon)
            half = W*0.12 + t*W*0.55
            cx = abs(x-vpx)
            if cx < half:
                # carpet with perspective lines
                n = random.uniform(-14,14)
                base = 150 + n - t*20
                r,g,b = base, base*0.82, base*0.5
                # converging seams
                if int((x - vpx)/(8+t*30) + (y-vpy)/(40)) % 6 == 0:
                    r,g,b = r*0.7, g*0.7, b*0.7
                # damp stain
                dx, dy = x-W*0.35, y-H*0.8
                if dx*dx+dy*dy < 90*90:
                    r,g,b = r*0.55, g*0.6, b*0.62
            else:
                # lower walls
                r,g,b = wallpaper(x,y)
                r,g,b = r*0.85, g*0.85, b*0.85
        # far Poolrooms doorway glow
        dx, dy = x-vpx, y-vpy
        dd = (dx*dx)/(46*46) + (dy*dy)/(60*60)
        if dd < 1.0:
            k = 1-dd
            r = r*(1-k)+255*k; g = g*(1-k)+250*k; b = b*(1-k)+240*k
        # dark zone eats from right
        edge = W*0.68 + math.sin(y*0.05)*18 + random.uniform(-8,8)
        if x > edge:
            d = min(1.0,(x-edge)/(W-edge+1)*1.6)
            r,g,b = r*(1-d)+8*d, g*(1-d)+8*d, b*(1-d)+10*d
        px[y][x] = [int(max(0,min(255,r))), int(max(0,min(255,g))), int(max(0,min(255,b)))]
# smiler eyes in the dark
for ex,ey in [(W*0.86,H*0.42),(W*0.92,H*0.55)]:
    for oy in range(-4,5):
        for ox in range(-7,8):
            for k,off in [(0,-3),(1,3)]:
                xx,yy=int(ex+ox+off*0.6),int(ey+oy)
                if 0<=xx<W and 0<=yy<H:
                    fall=max(0,1-(ox*ox+oy*oy)/22)
                    px[yy][xx]=[255,255,240] if fall>0.4 else [200,200,190]
# ---- GLITCH PASSES: holy-fuck tier ----
# 1. big displaced blocks
for _ in range(26):
    bw,bh = random.randint(30,160), random.randint(6,26)
    sx,sy = random.randint(0,W-bw-1), random.randint(0,H-bh-1)
    dx = random.randint(-90,90)
    for oy in range(bh):
        for ox in range(bw):
            tx = min(W-1,max(0,sx+ox+dx)); ty=sy+oy
            if random.random()<0.9:
                px[ty][tx]=px[sy+oy][sx+ox][:]
# 2. RGB-split tear bands
for _ in range(14):
    sy = random.randint(0,H-6); bh = random.randint(2,7)
    dx = random.randint(-60,60)
    for oy in range(bh):
        row = px[(sy+oy)%H]
        cp = row[:]
        for x in range(W):
            src = min(W-1,max(0,x+dx))
            if x<W and 0<=src<W:
                if oy%3==0: row[x]=[cp[src][0],row[x][1],row[x][2]]
                elif oy%3==1: row[x]=[row[x][0],cp[src][1],row[x][2]]
                else: row[x]=[row[x][0],row[x][1],cp[src][2]]
        # neon edge
        nc = random.choice([(255,0,90),(0,255,210),(140,90,255)])
        for x in range(W):
            if random.random()<0.06: row[x]=list(nc)
# 3. scanline jitter + grain + vignette
out = bytearray()
for y in range(H):
    for x in range(W):
        r,g,b = px[y][x]
        if y%3==0: r,g,b = r*7//10,g*7//10,b*7//10
        if random.random()<0.05:
            r,g,b = random.choice([(255,0,90),(0,255,210),(150,100,255)])
        vx,vy = (x-W/2)/(W/2),(y-H/2)/(H/2)
        vg = 1 - (vx*vx+vy*vy)*0.28
        out += bytes((max(0,min(255,int(r*vg))),max(0,min(255,int(g*vg))),max(0,min(255,int(b*vg)))))
def chunk(t,d):
    c=t+d
    return struct.pack('>I',len(d))+c+struct.pack('>I',zlib.crc32(c)&0xffffffff)
png = b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+bytes(out[y*W*3:(y+1)*W*3]) for y in range(H))))+chunk(b'IEND',b'')
open('glitch_reality2.png','wb').write(png)
print('wrote',len(png))
