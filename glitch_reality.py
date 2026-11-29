import struct, zlib, random
W, H = 736, 420
random.seed(1337)
px = bytearray()
for y in range(H):
    # base: mono-yellow wallpaper top, carpet bottom, dark void right
    for x in range(W):
        # room perspective-ish bands
        v = int(190 + 30*random.random())
        r, g, b = v, int(v*0.88), int(v*0.55)
        # ceiling panels
        if y < 60 and (x//46)%2==0:
            r,g,b = 255,250,230
        # dark zone right side
        if x > W*0.62 + 20*random.random():
            d = (x - W*0.62)/(W*0.38)
            r = int(r*(1-d*0.95)); g = int(g*(1-d*0.95)); b = int(b*(1-d*0.9))
        # glitch tears: horizontal slices offset with RGB split
        if y % 37 < 3 and x > W*0.3 and x < W*0.9:
            shift = random.randint(-30,30)
            xs = max(0,min(W-1,x+shift))
            if shift % 3 == 0: r,g,b = 255,40,60
            elif shift % 3 == 1: r,g,b = 40,255,220
            else: r,g,b = 120,80,255
        # scanlines
        if y % 3 == 0:
            r,g,b = r*8//10, g*8//10, b*8//10
        # floating vertex fragments dissolving
        if random.random() < 0.004:
            r,g,b = random.choice([(255,0,80),(0,255,200),(150,100,255),(255,255,255)])
        px += bytes((r,g,b))
def chunk(t, d):
    c = t + d
    return struct.pack('>I', len(d)) + c + struct.pack('>I', zlib.crc32(c) & 0xffffffff)
ihdr = struct.pack('>IIBBBBB', W, H, 8, 2, 0, 0, 0)
raw = b''.join(b'\x00' + bytes(px[y*W*3:(y+1)*W*3]) for y in range(H))
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', ihdr) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')
open('glitch_reality.png','wb').write(png)
print('wrote glitch_reality.png', len(png))
