import struct, zlib, random, math
W,H = 960,540
random.seed(2024)
vpx,vpy = W*0.5, H*0.52
px=[[[1,2,5] for _ in range(W)] for _ in range(H)]
# collapsing light: last photon core + infall rings
for y in range(H):
  for x in range(W):
    dx,dy=x-vpx,(y-vpy)*1.15
    r=math.hypot(dx,dy)
    # core
    core=max(0,1-r/70)
    # infall glow + rings bending inward
    glow=max(0,1-r/320)
    rings=0.5+0.5*math.sin(r*0.22 - 6.0/(1+r*0.01))
    warp=math.sin(math.atan2(dy,dx)*9)*4
    rr=r+warp
    band=max(0,1-abs(rr-140)/18)*0.5+max(0,1-abs(rr-220)/26)*0.3
    l=4+255*core*core+90*glow*glow+band*40*glow
    # dying warmth, collapsing to cold
    c=1-glow
    rr2=min(255,l); gg=min(255,l*(0.9-0.3*(1-core))); bb=min(255,l*(0.85+0.15*(1-core)))
    px[y][x]=[int(rr2),int(gg),int(bb)]
# radial streaks being sucked in
pre=[[c[:] for c in row] for row in px]
for _ in range(220):
  ang=random.uniform(0,math.pi*2)
  r0=random.uniform(40,380); w=random.randint(1,3)
  for k in range(80):
    r=r0-k*2.2
    if r<8: break
    x=int(vpx+math.cos(ang)*r); y=int(vpy+math.sin(ang)*r*0.87)
    if 0<=x<W and 0<=y<H:
      for oy in range(w):
        yy=y+oy
        if 0<=yy<H: px[yy][x]=[min(255,px[yy][x][i]+140) for i in range(3)]
# THE WATCHERS: eyes through the void
for _ in range(130):
  ex=random.randint(20,W-20); ey=random.randint(20,H-20)
  dx,dy=ex-vpx,ey-vpy
  if math.hypot(dx,dy)<150: continue  # light burns them away near core
  s=random.randint(3,9)
  blink=random.random()<0.18
  glow=random.uniform(0.4,1.0)
  for oy in range(-s,s+1):
    for ox in range(-s-4,s+5):
      xx,yy=ex+ox,ey+oy//2
      if 0<=xx<W and 0<=yy<H:
        d=(ox/ (s+4))**2+(oy/s)**2 if s>0 else 1
        if d<1:
          if blink and abs(oy)<2:
            px[yy][xx]=[120*glow,10,20]  # slit blink red
          else:
            # sclera faint, pupil black, glint wrong
            if abs(ox)<2 and abs(oy)<2: px[yy][xx]=[5,2,4]
            else: px[yy][xx]=[int(150*glow),int(160*glow),int(175*glow)]
          if ox==3 and oy==-2: px[yy][xx]=[255,40,60]
# few tears + voids, light choking
for _ in range(26):
  sy=random.randint(0,H-2); bh=random.randint(2,10); dx=random.randint(-120,120)
  for oy in range(bh):
    y=(sy+oy)%H; row=px[y]; snap=row[:]
    for x in range(W):
      s=min(W-1,max(0,x+dx))
      if oy%3==0: row[x]=[pre[y][s][0],snap[x][1],snap[x][2]]
  if random.random()<0.5:
    for x in range(W):
      if random.random()<0.05: px[(sy)%H][x]=[255,0,60]
for _ in range(12):
  bw,bh=random.randint(40,140),random.randint(14,40)
  sx,sy=random.randint(0,W-bw-1),random.randint(0,H-bh-1)
  if math.hypot(sx-vpx,sy-vpy)<180: continue
  for oy in range(bh):
    for ox in range(bw):
      xx,yy=sx+ox,sy+oy
      if ox%10==0 or oy%8==0: px[yy][xx]=[200,205,212]
      else: px[yy][xx]=[0,1,4]
out=bytearray()
for y in range(H):
  for x in range(W):
    r,g,b=px[y][x]
    if y%3==0: r,g,b=r*8//10,g*8//10,b*8//10
    if random.random()<0.05: r,g,b=random.choice([(255,0,60),(180,190,200),(0,0,0)])
    vx,vy=(x-W/2)/(W/2),(y-H/2)/(H/2)
    red=max(0,r-max(g,b))/255
    vg=1-(vx*vx+vy*vy)*0.42+red*0.3
    out+=bytes((max(0,min(255,int(r*vg))),max(0,min(255,int(g*max(0.2,vg-0.12)))),max(0,min(255,int(b*max(0.2,vg-0.12))))))
def chunk(t,d):
  c=t+d; return struct.pack('>I',len(d))+c+struct.pack('>I',zlib.crc32(c)&0xffffffff)
png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+bytes(out[y*W*3:(y+1)*W*3]) for y in range(H))))+chunk(b'IEND',b'')
open('glitch_reality7.png','wb').write(png); print('wrote',len(png))
