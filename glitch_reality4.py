import struct, zlib, random, math
W,H = 736,420
random.seed(99)
vpx,vpy = W*0.5, H*0.54
px=[[[0,0,0] for _ in range(W)] for _ in range(H)]
# suffocating dark room + single dying light cone
for y in range(H):
  for x in range(W):
    dx,dy=(x-vpx)/(W/2),(y-H*0.3)/(H)
    d=math.sqrt(dx*dx+dy*dy*1.4)
    base=max(0,1-d)
    # cone flicker
    flick=0.75+0.25*math.sin(x*0.05+y*0.11)
    l=8+70*base*base*flick
    # breathing walls: warp with sin
    warp=math.sin(y*0.08)*6+math.sin(y*0.023)*10
    if int((x+warp)/26)%2==0: l*=0.92
    r,g,b=l,l*0.98,l*1.08
    # floor barely
    if y>H*0.68: r,g,b=r*0.7,g*0.68,b*0.66
    px[y][x]=[int(r),int(g),int(b)]
# looming figure, too close
def ellipse(cx,cy,rx,ry,col,alpha=1.0):
  for y in range(max(0,int(cy-ry)),min(H,int(cy+ry))):
    for x in range(max(0,int(cx-rx)),min(W,int(cx+rx))):
      hx,hy=(x-cx)/rx,(y-cy)/ry
      if hx*hx+hy*hy<1:
        p=px[y][x]
        px[y][x]=[int(p[i]*(1-alpha)+col[i]*alpha) for i in range(3)]
# torso mass
for y in range(int(vpy-20),H):
  w=90+(y-(vpy-20))*0.5
  for x in range(int(vpx-w),int(vpx+w)):
    if 0<=x<W:
      n=random.uniform(-6,6)
      p=px[y][x]; a=0.92
      px[y][x]=[int(p[0]*(1-a)+(28+n)*a),int(p[1]*(1-a)+(30+n)*a),int(p[2]*(1-a)+(38+n)*a)]
# head pale, half-eaten by shadow
ellipse(vpx,vpy-70,72,88,(198,168,148),0.95)
# shadow eating left half
for y in range(int(vpy-160),int(vpy+20)):
  for x in range(int(vpx-72),int(vpx)):
    if 0<=x<W and 0<=y<H:
      p=px[y][x]; a=0.55+0.3*math.sin(y*0.2)
      px[y][x]=[int(p[0]*(1-a)+6*a),int(p[1]*(1-a)+7*a),int(p[2]*(1-a)+10*a)]
# hollow eyes, misaligned glints
for ex,ey in [(vpx-26,vpy-82),(vpx+24,vpy-74)]:
  ellipse(ex,ey,13,17,(2,2,4),1.0)
  px[int(ey+3)][int(ex+4)]=[220,225,230]
  px[int(ey+4)][int(ex+5)]=[180,190,200]
# scream ghosts: overlapping translucent heads
orig=[[c[:] for c in row] for row in px]
for i,(dx,dy,col) in enumerate([(-34,-12,(255,0,70)),(30,14,(0,255,210)),(-12,26,(140,80,255)),(44,-20,(255,30,30))]):
  a=0.22
  for y in range(H):
    for x in range(W):
      sx,sy=x-dx,y-dy
      if 0<=sx<W and 0<=sy<H:
        o=orig[sy][sx]
        if 60<o[0]<220:  # only face mass ghosts
          p=px[y][x]
          px[y][x]=[int(p[j]*(1-a)+ (o[j]*0.4+col[j]*0.6)*a) for j in range(3)]
# the maw: irregular void behind, teeth grid
for y in range(int(vpy-140),int(vpy+140)):
  for x in range(int(vpx-170),int(vpx+170)):
    dx,dy=(x-vpx)/150,(y-vpy)/120
    wob=math.sin(math.atan2(dy,dx)*7)*0.18+random.uniform(-0.06,0.06)
    if dx*dx+dy*dy<1+wob and not ((x-vpx)/72)**2+((y-(vpy-70))/88)**2<1:
      if (x%14==0 or y%10==0) and random.random()<0.7:
        px[y][x]=[200,205,210]
      else: px[y][x]=[1,2,5]
pre=[[c[:] for c in row] for row in px]
# violent tears
for _ in range(22):
  sy=random.randint(0,H-4); bh=random.randint(3,14); dx=random.randint(-120,120)
  for oy in range(bh):
    y=(sy+oy)%H; row=px[y]; cp=pre[y][:]
    # need current row copy for channel split
    cur=row[:]
    for x in range(W):
      s=min(W-1,max(0,x+dx))
      if oy%3==0: row[x]=[cp[s][0],cur[x][1],cur[x][2]]
      elif oy%3==1: row[x]=[cur[x][0],cp[s][1],cur[x][2]]
      else: row[x]=[cur[x][0],cur[x][1],cp[s][2]]
    if random.random()<0.6:
      nc=random.choice([(255,0,70),(255,0,70),(0,255,210)])
      for x in range(random.randint(0,W-40),random.randint(0,W-40)+random.randint(20,120)):
        if 0<=x<W and random.random()<0.5: row[x]=list(nc)
# heavy grain + choking vignette, keep reds
out=bytearray()
for y in range(H):
  for x in range(W):
    r,g,b=px[y][x]
    if y%2==0: r,g,b=r*7//10,g*7//10,b*7//10
    if random.random()<0.06: r,g,b=random.choice([(255,0,70),(255,0,70),(0,255,210),(255,255,255),(0,0,0)])
    vx,vy=(x-W/2)/(W/2),(y-H/2)/(H/2)
    vg=1-(vx*vx+vy*vy)*0.45
    # preserve red terror
    redness=max(0,r-max(g,b))/255
    vg2=vg+redness*0.35
    out+=bytes((max(0,min(255,int(r*vg2))),max(0,min(255,int(g*vg))),max(0,min(255,int(b*vg)))))
def chunk(t,d):
  c=t+d; return struct.pack('>I',len(d))+c+struct.pack('>I',zlib.crc32(c)&0xffffffff)
png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+bytes(out[y*W*3:(y+1)*W*3]) for y in range(H))))+chunk(b'IEND',b'')
open('glitch_reality4.png','wb').write(png); print('wrote',len(png))
