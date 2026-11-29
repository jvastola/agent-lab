import struct, zlib, random, math
W,H = 736,420
random.seed(21)
vpx,vpy = W*0.5, H*0.52
# base: cold daylight room, not backrooms
px = [[[0,0,0] for _ in range(W)] for _ in range(H)]
for y in range(H):
  for x in range(W):
    t=y/H
    # wall gradient pale blue-gray to warm floor
    if y < H*0.62:
        r = 212 - t*20 + random.uniform(-4,4)
        g = 217 - t*18 + random.uniform(-4,4)
        b = 222 - t*12 + random.uniform(-4,4)
    else:
        f=(y-H*0.62)/(H*0.38)
        r = 172 - f*25 + random.uniform(-7,7)
        g = 170 - f*25 + random.uniform(-7,7)
        b = 166 - f*22 + random.uniform(-7,7)
    # window light left
    if 60<x<190 and 60<y<220:
        k=1-abs(x-125)/65*0.7-abs(y-140)/80*0.3
        if k>0: r,g,b = r+k*40, g+k*38, b+k*30
    # door seam right
    if abs(x-620)<3 and 100<y<320: r,g,b=90,95,105
    px[y][x]=[int(r),int(g),int(b)]
# figure: head + shoulders, muted, centered
for y in range(H):
  for x in range(W):
    # head ellipse
    hx,hy=(x-vpx)/52,(y-(vpy-60))/66
    if hx*hx+hy*hy<1:
        n=random.uniform(-8,8)
        px[y][x]=[205+n,172+n,150+n]
    # torso trapezoid
    if vpy-10<y<vpy+150 and abs(x-vpx)<60+(y-(vpy-10))*0.35 and y>vpy-10:
        n=random.uniform(-6,6)
        px[y][x]=[96+n,116+n,142+n]
# ghost doubles: cyan/red offset selves
orig=[[c[:] for c in row] for row in px]
for dx,col in [(-18,(0,255,210)),(20,(255,0,120))]:
    a=0.35
    for y in range(H):
        for x in range(W):
            sx=x-dx
            if 0<=sx<W:
                o=orig[y][sx]
                # only ghost the figure area
                if 150<o[0]<220 and 100<o[1]<190:
                    px[y][x]=[int(px[y][x][i]*(1-a)+col[i]*a*0.6+o[i]*a*0.4) for i in range(3)]
# pixel-sort streaks ripping out of the head
for _ in range(40):
    sy=random.randint(int(vpy-120),int(vpy+40))
    sx0=random.randint(int(vpx-60),int(vpx+60))
    length=random.randint(60,260); direc=1 if random.random()<0.5 else -1
    for i in range(length):
        xx=sx0+i*direc
        if 0<=xx<W:
            c=orig[sy][min(W-1,max(0,sx0))]
            mix=1-i/length
            px[sy][xx]=[int(px[sy][xx][j]*(1-mix*0.8)+c[j]*mix*0.8) for j in range(3)]
# central swirl: reality losing coordinates
R=150; k=1.1
pre=[[c[:] for c in row] for row in px]
for y in range(int(vpy-R),int(vpy+R)):
    if 0<=y<H:
        for x in range(int(vpx-R),int(vpx+R)):
            if 0<=x<W:
                dx,dy=x-vpx,y-vpy; r=math.hypot(dx,dy)
                if 4<r<R:
                    th=math.atan2(dy,dx)+k*(1-r/R)*1.8
                    sx=int(vpx+math.cos(th)*r); sy=int(vpy+math.sin(th)*r)
                    if 0<=sx<W and 0<=sy<H: px[y][x]=pre[sy][sx][:]
# void blocks: raw grid showing through, with fake coordinate ticks
for _ in range(18):
    bw,bh=random.randint(24,110),random.randint(10,44)
    sx,sy=random.randint(0,W-bw-1),random.randint(0,H-bh-1)
    for oy in range(bh):
        for ox in range(bw):
            xx,yy=sx+ox,sy+oy
            # grid
            if ox%12==0 or oy%8==0: px[yy][xx]=[235,240,245]
            else: px[yy][xx]=[12,16,30]
            if random.random()<0.03: px[yy][xx]=random.choice([[0,255,210],[255,0,120],[255,255,255]])
# fine tears + grain + cold vignette
out=bytearray()
for y in range(H):
    if y%41<2:  # thin tear line
        dx=random.randint(-40,40)
        row=px[y]; cp=row[:]
        for x in range(W):
            s=min(W-1,max(0,x+dx)); row[x]=cp[s]
    for x in range(W):
        r,g,b=px[y][x]
        if y%4==0: r,g,b=r*8//10,g*8//10,b*8//10
        if random.random()<0.02: r,g,b=random.choice([(0,255,210),(255,0,120),(255,255,255)])
        vx,vy=(x-W/2)/(W/2),(y-H/2)/(H/2)
        vg=1-(vx*vx+vy*vy)*0.32
        # desat edges = derealization
        avg=(r+g+b)//3; d= (vx*vx+vy*vy)*0.5
        r=int(r*(1-d)+avg*d); g=int(g*(1-d)+avg*d); b=int(b*(1-d)+avg*d)
        out+=bytes((max(0,min(255,int(r*vg))),max(0,min(255,int(g*vg))),max(0,min(255,int(b*vg)))))
def chunk(t,d):
    c=t+d; return struct.pack('>I',len(d))+c+struct.pack('>I',zlib.crc32(c)&0xffffffff)
png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+bytes(out[y*W*3:(y+1)*W*3]) for y in range(H))))+chunk(b'IEND',b'')
open('glitch_reality3.png','wb').write(png); print('wrote',len(png))
