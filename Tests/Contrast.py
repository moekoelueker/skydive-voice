import math
def channels(h):return [v/255 for v in bytes.fromhex(h)]
def luminance(rgb):
    return sum(w*(x/12.92 if x <= .04045 else ((x+.055)/1.055)**2.4) for w,x in zip([.2126,.7152,.0722],rgb))
def ratio(x,y):return (max(x,y)+.05)/(min(x,y)+.05)
def lum(h):return luminance(channels(h))
for mode,bg,fg,accent,on,detail in [('light','ffffff','12282d','075e57','ffffff','46595e'),('dark','202729','f4f8f7','72dfcd','0b2927','cdd8da')]:
    alpha=.92
    backdrops=[a for val in (0,1) for a in [alpha*lum(bg)+(1-alpha)*val,luminance([x*alpha+(1-alpha)*val for x in channels(bg)])]]
    for name,hexcode,target in [('type',fg,4.5),('controls',accent,3),('detail',detail,4.5)]:
        r=min(ratio(lum(hexcode),c) for c in backdrops)
        print(mode,name,round(r,2))
        assert r>=target
    print(mode,'button text',round(ratio(lum(on),lum(accent)),2))
    assert ratio(lum(on),lum(accent)) >= 4.5
