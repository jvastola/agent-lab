import struct, zlib, random, math
W,H = 960,540
random.seed(666)
vpx,vpy = W*0.5, H*0.5
px=[[[3,4,8] for _ in range(W)] for _ in range(H)]
# abyss with faint watching eyes everywhere
eyes=[]
for _ in range(40):
    ex,ey=random.randint(0,W-1),random.randint(0,H-1)
    s=random.randint(2,6)
    eyes.append((ex,ey,s))
    for oy in range(-s,s+1):
        for ox in (-s-3,s+3):
            xx,yy=ex+ox,ey+oy//2
            if 0<=xx<W and 0<=yy<H and ox*ox+oy*oy<s*s*2:
                px[yy][xx]=[160,170,180]
# central pale mass: huge suffering head
for y in range(H):
  for x in range(W):
    dx,dy=(x-vpx)/130,(y-(vpy-30))/150
    d=dx*dx+dy*dy
    if d<1:
        # melt warp
        melt=int(math.sin(x*0.12)*14+math.sin(x*0.031)*22)
        yy=y+melt
        shade=205-d*90+random.uniform(-12,12)
        r,g,b=shade,shade*0.82,shade*0.72
        # veins
        if int((x*0.4+y*0.7))%37==0: r,g,b=180,30,40
        px[y][x]=[int(r),int(g),int(b)]
# hollow screaming mouth
for y in range(int(vpy+40),int(vpy+140)):
  for x in range(int(vpx-45),int(vpx+45)):
    dx,dy=(x-vpx)/42,(y-(vpy+88))/48
    if dx*dx+dy*dy<1:
        if y%6==0 and abs(dy)<0.6: px[y][x]=[190,195,200]  # teeth slats
        else: px[y][x]=[0,0,2]
# big hollow eyes bleeding
for ex,ey in [(vpx-52,vpy-52),(vpx+54,vpy-48)]:
  for y in range(int(ey-30),int(ey+30)):
    for x in range(int(ex-24),int(ex+24)):
      dx,dy=(x-ex)/22,(y-ey)/28
      if dx*dx+dy*dy<1: px[y][x]=[2,1,3]
  px[int(ey+6)][int(ex+5)]=[230,230,235]
  # blood tears running down
  for k in range(90):
    yy=int(ey+28+k); xx=int(ex+random.uniform(-4,4)+math.sin(k*0.3)*3)
    if 0<=yy<H and 0<=xx<W and random.random()<0.8:
      px[yy][xx]=[200,10,30]
# ghost pile: 9 screaming offsets
pre=[[c[:] for c in row] for row in px]
cols=[(255,0,60),(0,255,210),(150,80,255),(255,0,60),(0,255,210),(255,60,0)]
for gi in range(9):
  dx,dy=random.randint(-90,90),random.randint(-50,50)
  col=cols[gi%len(cols)]; a=0.16
  for y in range(H):
    sy=y-dy
    if 0<=sy<H:
      prow=pre[sy]; trow=px[y]
      for x in range(W):
        sx=x-dx
        if 0<=sx<W:
          o=prow[sx]
          if o[0]>40:
            p=trow[x]
            trow[x]=[int(p[j]*(1-a)+(o[j]*0.35+col[j]*0.65)*a) for j in range(3)]
# blocky text AM I EVEN REAL
FONT={
'A':[".###.","#...#","#...#","#####","#...#","#...#","#...#"],
'M':["#...#","##.##","#.#.#","#.#.#","#...#","#...#","#...#"],
'I':["#####","..#..","..#..","..#..","..#..","..#..","#####"],
'E':["#####","#....","####.","#....","#....","#....","#####"],
'V':["#...#","#...#","#...#","#...#","#...#",".#.#.","..#.."],
'N':["#...#","##..#","#.#.#","#..##","#...#","#...#","#...#"],
'R':["####.","#...#","#...#","####.","#.#..","#..#.","#...#"],
'L':["#....","#....","#....","#....","#....","#....","#####"],
' ':[".....",".....",".....",".....",".....",".....","....."],
'?':["#####","#...#","...#.","..#..","..#..",".....","..#.."],
}
def draw_text(s,x0,y0,sc,col):
  for i,ch in enumerate(s):
    g=FONT.get(ch,FONT[' '])
    for r in range(7):
      for c in range(5):
        if g[r][c]=='#':
          for oy in range(sc):
            for ox in range(sc):
              xx,yy=x0+(i*6+c)*sc+ox,y0+r*sc+oy
              if 0<=xx<W and 0<=yy<H and random.random()>0.25:
                px[yy][xx]=list(col)
draw_text("AM I EVEN REAL?",30,26,5,(225,230,235))
draw_text("AM I EVEN REAL?",34,30,5,(255,0,60))
draw_text("AM I EVEN REAL?",W-430,H-64,4,(200,205,210))
# violent vortex + vertical melt
pre2=[[c[:] for c in row] for row in px]
R=260
for y in range(max(0,int(vpy-R)),min(H,int(vpy+R))):
  for x in range(max(0,int(vpx-R)),min(W,int(vpx+R))):
    dx,dy=x-vpx,y-vpy; r=math.hypot(dx,dy)
    if 10<r<R:
      th=math.atan2(dy,dx)+2.2*(1-r/R)
      sx=int(vpx+math.cos(th)*r); sy=int(vpy+math.sin(th)*r*0.9)
      if 0<=sx<W and 0<=sy<H: px[y][x]=pre2[sy][sx][:]
# 40 tear bands, some screen-wide
for _ in range(40):
  sy=random.randint(0,H-4); bh=random.randint(2,22); dx=random.randint(-160,160)
  y0=sy
  for oy in range(bh):
    y=(y0+oy)%H; row=px[y]; snap=row[:]
    for x in range(W):
      s=min(W-1,max(0,x+dx))
      if oy%3==0: row[x]=[pre2[y][s][0],snap[x][1],snap[x][2]]
      elif oy%3==1: row[x]=[snap[x][0],pre2[y][s][1],snap[x][2]]
      else: row[x]=[snap[x][0],snap[x][1],pre2[y][s][2]]
  if random.random()<0.7:
    for x in range(W):
      if random.random()<0.12: px[(sy+random.randint(0,bh))%H][x]=random.choice([[255,0,60],[0,255,210],[255,255,255],[150,80,255]])
# grid voids eating edges
for _ in range(26):
  bw,bh=random.randint(30,150),random.randint(14,60)
  sx,sy=random.randint(0,W-bw-1),random.randint(0,H-bh-1)
  for oy in range(bh):
    for ox in range(bw):
      xx,yy=sx+ox,sy+oy
      if ox%10==0 or oy%8==0: px[yy][xx]=[220,225,230]
      else: px[yy][xx]=[0,1,4]
# final: crushing grain+vignette, reds survive
out=bytearray()
for y in range(H):
  for x in range(W):
    r,g,b=px[y][x]
    if y%2==0: r,g,b=r*6//10,g*6//10,b*6//10
    if random.random()<0.09: r,g,b=random.choice([(255,0,60),(255,0,60),(0,255,210),(255,255,255),(150,80,255),(0,0,0)])
    vx,vy=(x-W/2)/(W/2),(y-H/2)/(H/2)
    redness=max(0,r-max(g,b))/255
    vg=1-(vx*vx+vy*vy)*0.5+redness*0.4
    out+=bytes((max(0,min(255,int(r*vg))),max(0,min(255,int(g*max(0.2,vg-0.15)))),max(0,min(255,int(b*max(0.2,vg-0.15))))))
def chunk(t,d):
  c=t+d; return struct.pack('>I',len(d))+c+struct.pack('>I',zlib.crc32(c)&0xffffffff)
png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+bytes(out[y*W*3:(y+1)*W*3]) for y in range(H))))+chunk(b'IEND',b'')
open('glitch_reality5.png','wb').write(png); print('wrote',len(png))
