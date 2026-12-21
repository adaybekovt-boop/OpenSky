"""Original 120 BPM cue and foley. No sample libraries."""
import math, random, sys, wave
from array import array
from math import sin, cos, exp, pi, sqrt
rng = random.Random(8)
sr = 48000
length = 18*sr
def stereo():
    return [array('f', [0])*length for _ in range(2)]
music, fx = stereo(), stereo()
def hz(m): return 440*2**((m-69)/12)
def smooth(a,b,t):
    v=min(1,max(0,(t-a)/(b-a)))
    return v*v*(3-2*v)
def add(bus,start,samples,pan=0):
    j=round(start*sr)
    l,r=bus
    L,R=sqrt(1-pan),sqrt(1+pan)
    for i,v in enumerate(samples,j):
        if i>=length: break
        l[i]+=L*v
        r[i]+=R*v
def seq(duration):
    return (i/sr for i in range(round(duration*sr)))
def note(time,m,amp,d=.7,pan=0,bus=music,soft=1):
    w=2*pi*hz(m)
    # Two slightly detuned tines and a damped upper partial.
    def synth():
        for t in seq(d):
            phase=w*t
            env=(1-exp(-t*420))*exp(-t*2.4/d)*(1-smooth(d*.74,d,t))
            val=sin(phase+.36*exp(-12*t)*sin(phase*2))+.19*sin(phase*1.004)
            val+=soft*(.32*sin(2.001*phase)+.17*sin(3.014*phase)+.065*sin(6.02*phase))*exp(-6*t)
            yield amp*val*env
    add(bus,time,synth(),pan)
def air(bus,at,amp,d,cut,pan=0,attack=.002):
    def filt():
        a=b=0
        for t in seq(d):
            a+=cut*(rng.uniform(-1,1)-a)
            b+=cut*.30*(a-b)
            yield (a-b)*amp*smooth(0,attack,t)*exp(-6*max(0,t-attack)/(d-attack))*(1-smooth(.85*d,d,t))
    add(bus,at,filt(),pan)
def tap(at,freq,level,d=.11,pan=0):
    w=2*pi*freq
    add(fx,at,(level*(1-exp(-t*2400))*exp(-7*t/d)*(sin(w*t+2*(1-exp(-150*t)))+.25*sin(2.4*w*t)) for t in seq(d)),pan)
    air(fx,at,level*.8,.038,.42,pan)
def sweep(at,d=.61,level=.13,pan=.15):
    air(fx,at,level,d,.054,pan,d*.54)
    air(fx,at+.06,level*.42,d,.23,-pan,d*.46)
    add(fx,at,(level*.29*sin(2*pi*(148*t-62*t*t/d))*sin(pi*t/d)**4 for t in seq(d)))
def kick(at,amp):
    add(music,at,(amp*(1-exp(-t*1650))*exp(-13*t)*sin(2*pi*(54*t+2.6*(1-exp(-45*t)))) for t in seq(.43)))
    air(music,at,.085,.038,.47)
def snap(at,amp):
    for k in range(3):
        air(music,at+k*.008,amp,.066 if k<2 else .22,.46,(-.21,.23,.06)[k])
    add(music,at,(amp*.43*sin(1270*t)*exp(-38*t) for t in seq(.17)))
def bass(at,m,d,amp=.148):
    w=2*pi*hz(m)
    add(music,at,(amp*(sin(w*t)+.43*sin(2*w*t)+.15*sin(3*w*t))*smooth(0,.008,t)*(1-smooth(d-.09,d,t))*exp(-1.75*t) for t in seq(d)))
# A small blink, a close brush and two soft glass notes.
tap(.32,503,.049,.062,-.17)
tap(.457,778,.047,.059,.23)
sweep(.66,.95,.25)
tap(1.702,139,.215,.185)
tap(1.947,263,.107)
note(1.93,71,.084,.57,-.15,fx)
note(2.16,76,.078,.67,.13,fx)
for i,(at,m) in enumerate([(2.47,64),(2.65,68),(3,71),(3.18,68),(3.36,66)]):
    note(at,m,.066,.33,(i-2)*.13,fx,.3)
    tap(at,hz(m)*.5,.067,.089)
sweep(3.56,.70,.18,-.28)
tap(3.86,231,.11)
# Rhodes voicings: Amaj9, C#m9, F#m9, B13, Emaj9.
for n,(root,chord) in enumerate([(33,[56,59,61,64]),(37,[56,59,63,64]),(30,[52,56,57,61]),(35,[51,57,61,68]),(28,[51,54,56,59])]):
    a=4+n*2
    for offset,d,amp in [(0,1.11,.057),(.765,.48,.033),(1.24,.77,.049)]:
        for k,m in enumerate(chord):
            note(a+offset+k*.011,m,amp,d,(k-1.5)*.29)
    for offset,interval,d in [(0,0,.39),(.765,12,.22),(1.01,7,.22),(1.26,0,.36),(1.77,7,.196)]:
        bass(a+offset,root+interval,d)
    for offset,gain in [(0,.28),(.751,.18),(1,.24),(1.38,.142)]:
        kick(a+offset,gain)
    for offset in [.506,1.506]:
        snap(a+offset,.113)
    for j in range(8):
        air(music,a+j*.25+.013*(j%2),.056 if j%2 else .023,.115 if j%2 else .054,.79,(-1)**j*.36)
    if n%2:
        air(music,a+1.887,.034,.077,.62,.38)
for at,m in [(4.27,76),(4.52,80),(4.89,83),(5.28,81),(5.78,76),(6.25,75),(6.63,73),(7.01,71),(7.53,68),(8.27,73),(8.77,76),(9.28,80),(10.28,78),(10.78,75),(11.27,71),(11.77,68),(12.27,71),(12.76,76)]:
    note(at,m,.067,.53,.21*sin(at*5))
sweep(7.22,.66,.135,.3)
tap(7.78,193,.125,.139)
tap(8.20,129,.11,.167)
for i,at in enumerate([8.49,8.60,8.69,8.81,8.96,9.15,9.24,9.37,9.50,9.61,9.75]):
    f=rng.uniform(235,372)
    pan=rng.uniform(-.34,.34)
    tap(at,f,.104,.095,pan)
    tap(at+.033,2.72*f,.034,.048,pan)
tap(10.475,173,.217,.18)
sweep(10.5,.64,.16)
tap(11.155,255,.114,.143)
for i in range(10):
    tap(11.28+.95*math.acos(1-2*(i+.5)/10)/pi,845-i*34,.038,.056,.15-.033*i)
sweep(13.15,.83,.21)
# Soft closing motif echoes the opening interval.
for i,m in enumerate([40,56,59,63,66]):
    note(13.69+i*.033,m,.077,2.57,.18*(i-2),fx,.68)
tap(14.17,160,.15,.195)
note(14.17,71,.084,1.40,-.19,fx)
note(14.41,76,.078,1.64,.18,fx)
tap(16.88,643,.059,.093,-.14)
note(16.935,83,.034,.77,.17,fx)
for bus in [fx,music]:
    # A few diffuse early reflections and quiet cross-channel echoes.
    for channel,delay,gain in [(0,.039,.088),(1,.051,.088),(0,.182,.084),(1,.243,.085)]:
        offset=int(delay*sr)
        dest,src=bus[channel],bus[1-channel]
        for j in range(offset,length):
            dest[j]+=gain*src[j-offset]
samples=array('h')
for j in range(length):
    t=j/sr
    vol=(1-.56*smooth(11.28,12.23,t))*(1-smooth(13.14,13.91,t))
    for ch in (0,1):
        val=music[ch][j]*vol+fx[ch][j]
        samples.append(round(29000*math.tanh(1.48*val)))
with wave.open(sys.argv[1],'wb') as w:
    w.setparams((2,2,sr,0,'NONE',''))
    w.writeframes(samples.tobytes())
