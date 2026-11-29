import struct, zlib, random, math
W,H = 960,540
random.seed(999)
vpx,vpy = W*0.5, H*0.52
px=[[[2,3,6] for _ in range(W)] for _ in range(H)]
# nested screaming selves, tunnel that never ends
for layer in range(7):
    s=1-layer*0.13; cx=vpx+random.randint(-30,30); cy=vpy-20-layer*18
    rx,ry=150*s,170*s
    col=(190-layer*22,150-layer*20,130-layer*18)
    for y in range(max(0,int(cy-ry)),min(H,int(cy+ry))):
        for x in range(max(0,int(cx-rx)),min(W,int(cx+rx))):
            dx,dy=(x-cx)/rx,(y-cy)/ry
            if dx*dx+dy*dy<1:
                p=px[y][x]; a=0.5
                px[y][x]=[int(p[i]*(1-a)+col[i]*a) for i in range(3)]
# main face obliterated
for y in range(H):
    for x in range(W):
        dx,dy=(x-vpx)/120,(y-(vpy-30))/140
        if dx*dx+dy*dy<1:
            v=200-dx*dx*120+random.uniform(-18,18)
            px[y][x]=[v,v*0.8,v*0.68]
# mouth abyss + teeth
for y in range(int(vpy+50),int(vpy+160)):
    for x in range(int(vpx-60),int(vpx+60)):
        dx,dy=(x-vpx)/55,(y-(vpy+105))/52
        if dx*dx+dy*dy<1:
            px[y][x]=[0,0,1] if not (y%5==0) else [210,210,215]
# eyes: gone, only wound glints + red rivers
for ex,ey in [(vpx-55,vpy-55),(vpx+58,vpy-50)]:
    for y in range(int(ey-34),int(ey+34)):
        for x in range(int(ex-28),int(ex+28)):
            dx,dy=(x-ex)/26,(y-ey)/32
            if dx*dx+dy*dy<1: px[y][x]=[1,0,2]
    for k in range(160):
        yy=int(ey+30+k); xx=int(ex+random.uniform(-6,6)+math.sin(k*0.25)*6)
        if 0<=yy<H and 0<=xx<W and random.random()<0.85: px[yy][xx]=[220,8,32]
# 200 watchers in the static
for _ in range(200):
    ex,ey=random.randint(0,W-1),random.randint(0,H-1)
    if random.random()<0.5: px[ey][ex]=[180,190,200]
    if ex+6<W: px[ey][ex+6]=[180,190,200]
# 14 ghosts
pre=[[c[:] for c in row] for row in px]
for gi in range(14):
    dx,dy=random.randint(-140,140),random.randint(-80,80)
    col=random.choice([(255,0,60),(0,255,210),(160,80,255),(255,40,0)])
    a=0.14
    for y in range(H):
        sy=y-dy
        if 0<=sy<H:
            pr=pre[sy]; tr=px[y]
            for x in range(W):
                sx=x-dx
                if 0<=sx<W and pr[sx][0]>25:
                    p=tr[x]; o=pr[sx]
                    tr[x]=[int(p[j]*(1-a)+(o[j]*0.3+col[j]*0.7)*a) for j in range(3)]
# total vortex collapse
pre2=[[c[:] for c in row] for row in px]
R=350
for y in range(max(0,int(vpy-R)),min(H,int(vpy+R))):
    for x in range(max(0,int(vpx-R)),min(W,int(vpx+R))):
        dx,dy=x-vpx,y-vpy; r=math.hypot(dx,dy)
        if 8<r<R:
            th=math.atan2(dy,dx)+3.0*(1-r/R)
            sx=int(vpx+math.cos(th)*r); sy=int(vpy+math.sin(th)*r*0.92)
            if 0<=sx<W and 0<=sy<H: px[y][x]=pre2[sy][sx][:]
# 70 tears
for _ in range(70):
    sy=random.randint(0,H-2); bh=random.randint(2,26); dx=random.randint(-220,220)
    for oy in range(bh):
        y=(sy+oy)%H; row=px[y]; snap=row[:]
        for x in range(W):
            s=min(W-1,max(0,x+dx))
            if oy%3==0: row[x]=[pre2[y][s][0],snap[x][1],snap[x][2]]
            elif oy%3==1: row[x]=[snap[x][0],pre2[y][s][1],snap[x][2]]
            else: row[x]=[snap[x][0],snap[x][1],pre2[y][s][2]]
    for x in range(W):
        if random.random()<0.2: px[(sy+random.randint(0,bh))%H][x]=random.choice([[255,0,60],[0,255,210],[255,255,255],[160,80,255],[255,60,0]])
# voids take 70 percent
for _ in range(48):
    bw,bh=random.randint(40,220),random.randint(16,90)
    sx,sy=random.randint(0,W-bw-1),random.randint(0,H-bh-1)
    inv=random.random()<0.25
    for oy in range(bh):
        for ox in range(bw):
            xx,yy=sx+ox,sy+oy
            if ox%9==0 or oy%7==0: px[yy][xx]=[230,235,240] if not inv else [255,0,60]
            else: px[yy][xx]=[0,1,5]
            if random.random()<0.04: px[yy][xx]=random.choice([[255,0,60],[0,255,210],[255,255,255]])
# final crush
out=bytearray()
for y in range(H):
    for x in range(W):
        r,g,b=px[y][x]
        if y%2==0: r,g,b=r*5//10,g*5//10,b*5//10
        if random.random()<0.14: r,g,b=random.choice([(255,0,60),(255,0,60),(0,255,210),(255,255,255),(160,80,255),(0,0,0)])
        vx,vy=(x-W/2)/(W/2),(y-H/2)/(H/2)
        red=max(0,r-max(g,b))/255
        vg=1-(vx*vx+vy*vy)*0.55+red*0.5
        out+=bytes((max(0,min(255,int(r*vg))),max(0,min(255,int(g*max(0.15,vg-0.2)))),max(0,min(255,int(b*max(0.15,vg-0.2))))))
def chunk(t,d):
    c=t+d; return struct.pack('>I',len(d))+c+struct.pack('>I',zlib.crc32(c)&0xffffffff)
png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+bytes(out[y*W*3:(y+1)*W*3]) for y in range(H))))+chunk(b'IEND',b'')
open('glitch_reality6.png','wb').write(png); print('wrote',len(png))
