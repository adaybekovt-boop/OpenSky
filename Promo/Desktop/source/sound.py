"""SKYNT desktop demo. Keep the native alerts in the foreground."""
from pathlib import Path
import subprocess
root=Path(__file__).resolve().parents[3]
sounds=root/'Resources'/'Sounds'
import math, random, sys, wave
from array import array
from math import sin, cos, exp, pi, sqrt
rng = random.Random(8)
sr = 48000
length = 22*sr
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
    level*=.56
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
def sample(path,at,amp):
    raw=subprocess.check_output(['ffmpeg','-loglevel','error','-i',str(path),'-ac','2','-ar','48000','-f','s16le','-'])
    for ch in (0,1):
        for j,v in enumerate(array('h',raw)[ch::2],round(sr*at)):
            fx[ch][j]+=amp*v/32768
def cue(name,at):
    sample(sounds/(name+'.wav'),at,.68)
cue('call_start',1.73)
cue('heard',5.31)
cue('done',13.355)
cue('sticker',13.635)
cue('call_end',18.79)
sweep(.53,1.07,.081)
tap(1.666,331,.094,.08)
sweep(5.31,.73,.162,-.24)
tap(5.73,206,.145,.186)
sweep(6.07,.76,.187,.25)
sweep(6.66,.62,.127)
for i,t in enumerate([6.71,7.24,8.46,8.82,10.03,10.93,11.92,18.33]):
    tap(t,260+i*18,.143,.106,.18*(-1)**i)
    tap(t+.04,612+i*14,.043,.055)
for i in range(13):
    tap(7.31+i*.047,rng.uniform(420,820),.046,.046,-.22+.034*i)
for i in [9.5,11.45,12.45,13.08,18.25]:
    sweep(i,.566,.115)
for at in (10.03,11.92):
    air(fx,at,.063,.40,.19,.17,.21)
    for i in range(5):
        tap(at+i*.058,480+i*61,.024,.042,-.21+i*.104)
# Sparse electric piano until the character leaps, then a quicker syncopated groove.
for start,tones,amp,duration in [
    (0,[45,52,56,59,64],.031,3.6),(2.3,[49,54,57,61],.012,3.62),
    (13.21,[45,52,59,61,64],.035,4.01),(16.02,[49,56,59,64],.021,2.66),
    (19.16,[40,52,56,59,63,66],.055,2.74)]:
    for i,m in enumerate(tones):
        note(start+i*.044,m,amp,duration,(i-2)*.11,fx,.55)
for j,(base,chord) in enumerate([(33,[56,59,61,64]),(37,[56,59,63,64]),(30,[52,56,57,61]),(35,[51,57,61,68])]):
    a=5.46+j*1.98
    for offset,amp,d in [(0,.039,.92),(.74,.029,.49),(1.24,.035,.74)]:
        for i,m in enumerate(chord): note(a+offset+i*.01,m,amp,d,(i-1.5)*.24)
    for offset,m,d in [(0,0,.401),(.745,12,.22),(1.01,7,.22),(1.26,0,.35),(1.74,7,.19)]:
        bass(a+offset,base+m,d,.106)
    for off in [0,.739,1.236]:kick(a+off,.172)
    for off in [.498,1.484]:snap(a+off,.061)
    for i in range(8):
        air(music,a+i*.2475+.008*(i%2),.035 if i%2 else .014,.085,.73,(-1)**i*.33)
    for i,m in enumerate(chord[::-1]):
        note(a+.245+i*.377,m+12,.039,.52,-.17+i*.11)
note(19.43,71,.064,1.52,-.15,fx)
note(19.66,76,.064,1.73,.22,fx)
tap(20.97,657,.074,.083)
for bus in (fx,music):
    for ch,d,amount in [(0,.031,.056),(1,.048,.051),(0,.181,.043),(1,.238,.049)]:
        offset=int(d*sr)
        for j in range(offset,length):
            bus[ch][j]+=amount*bus[1-ch][j-offset]
pcm=array('h')
for j in range(length):
    t=j/sr
    for ch in (0,1):
        v=music[ch][j]*(1-smooth(13.08,13.46,t))+fx[ch][j]
        pcm.append(round(30100*math.tanh(v*1.42)*(1-smooth(21.48,21.97,t))))
with wave.open('master.wav','wb') as out:
    out.setparams((2,2,sr,0,'NONE',''))
    out.writeframes(pcm.tobytes())
