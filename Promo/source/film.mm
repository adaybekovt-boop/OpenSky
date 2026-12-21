// SKYNT launch film. Logical canvas 1920 x 1080. Time in seconds.
#import <AppKit/AppKit.h>
#include <algorithm>
#include <cmath>
#include <vector>
#include <random>
using namespace std;
using F=double;
constexpr F tau=2*M_PI;
F sat(F x){return clamp(x,0.,1.);}
F mix(F a,F b,F f){return a+(b-a)*f;}
F ramp(F a,F b,F t){return sat((t-a)/(b-a));}
F ease(F a,F b,F t){F x=ramp(a,b,t);return x*x*(3-2*x);}
F pop(F a,F d,F t){F x=max(0.,(t-a)/d);return 1-exp(-7*x)*(cos(9*x)+.78*sin(9*x));}
F bell(F a,F d,F t){F x=(t-a)/d;return exp(-x*x);}
struct V{
 F x,y,z=0;
 V operator+(V b)const{return {x+b.x,y+b.y,z+b.z};}
 V operator-(V b)const{return {x-b.x,y-b.y,z-b.z};}
 V operator*(F k)const{return {x*k,y*k,z*k};}
 V cross(V b)const{return {y*b.z-z*b.y,z*b.x-x*b.z,x*b.y-y*b.x};}
 V unit()const{return *this*(1/sqrt(x*x+y*y+z*z+1e-14));}
 V rot(F c,F s)const{return {x*c-y*s,y*c+x*s,z};}
};
CGContextRef g;
int W,H; F scale; bool portrait;
typedef unsigned char U;
U* px;
void blend(int x,int y,float r,float b1,float b2,float a){
 U* p=px+4*(y*W+x);
 p[0]+=a*(r-p[0])+.5f;p[1]+=a*(b1-p[1])+.5f;p[2]+=a*(b2-p[2])+.5f;
}
struct Fiber{V p,d;float light;};
vector<Fiber> pile;
V cubic(V a,V b,V c,V d,F u){
 F v=1-u;return a*(v*v*v)+b*(3*u*v*v)+c*(3*u*u*v)+d*(u*u*u);
}
V edge(F t){
 V A={-.44,-.298}, B={-.289,-.437}, C={.371,-.19}, D={.38,-.041}, E={.082,.093}, J={-.048,.372}, K={-.195,.361};
 t=(t-floor(t))*7; F u=t-floor(t);
 switch(int(t)){
 case 0:return cubic(A,{-.48,-.413},{-.406,-.483},B,u);
 case 1:return cubic(B,{-.055,-.347},{.13,-.276},C,u);
 case 2:return cubic(C,{.47,-.156},{.476,-.067},D,u);
 case 3:return cubic(D,{.268,-.009},{.15,.019},E,u);
 case 4:return cubic(E,{.019,.16},{-.012,.279},J,u);
 case 5:return cubic(J,{-.087,.47},{-.164,.47},K,u);
 default:return cubic(K,{-.272,.149},{-.375,-.11},A,u);
 }
}
void groom(){
 mt19937 rng(44); auto R=[&](){return rng()/4294967296.;};
 V mid={-.107,-.109};
 for(int i=0;i<230000;i++){
  F t=R(),phi=acos(R()),u=sin(phi),h=cos(phi);
  V e=edge(t)-mid, tangent=(edge(t+.0001)-edge(t-.0001)).unit();
  V p=mid+e*u+V{0,0,.189*h};
  V n=(e*h-V{0,0,.189*u}).cross(tangent).unit();
  F a=p.x,b=p.y;
  F clump=sin(84*a+39*b+sin(68*b))+sin(154*b-31*a+sin(67*a))+sin(216*a+163*b);
  F sweep=.19*clump+.17*sin(40*b+23*a)+1.1*(R()-.5);
  V flow=V{a+.38,b+.42}.unit().rot(cos(sweep),sin(sweep));
  V dir=(n*(.58+.47*R())+flow*.74+tangent*((R()-.5)*.6)).unit();
  F len=(.017+.034*R()+.002*clump)*(1+.09*sin(83*a+91*b));
  F l=sat(-n.x*.48-n.y*.81+n.z*.25);
  F rim=pow(1-h,3)*(.35+.65*sat(n.x-n.y));
  F light=(21+28*l+15*rim+27*pow(l,8)+4*clump)*(.55+.72*R()+.6*pow(R(),18));
  pile.push_back({p,dir*len,float(light)});
 }
 sort(pile.begin(),pile.end(),[](auto &a,auto &b){return a.p.z<b.p.z;});
}
void strand(V a,V b,F value,F width){
 float x=a.x,y=a.y,u=b.x-x,v=b.y-y;
 bool flip=abs(v)>abs(u);
 if(flip){swap(u,v);swap(x,y);}
 int count=int(abs(u))+1;
 float dx=u/count,dy=v/count;
 int X=flip?H:W,Y=flip?W:H;
 for(int i=0;i<=count;i++,x+=dx,y+=dy){
  int m=int(x),n=int(y);
  if(m<0||m>=X||n<1||n>=Y-1)continue;
  float s=float(i)/count, lum=value*(.45f+.74f*s),alpha=width*(.97f-.42f*s*s);
  float f=y-n;
  blend(flip?n:m,flip?m:n,lum,lum*.985,lum*1.018+2,(1-f)*alpha);
  blend(flip?n+1:m,flip?m:n+1,lum,lum*.985,lum*1.018+2,f*alpha);
 }
}
void hero(F t,F x,F y,F size,F angle,F yaw,F sx,F sy,F look,F up,F open){
 if(size<1)return;
 F c=cos(angle),s=sin(angle),cy=cos(yaw),sn=sin(yaw);
 V pos{x*scale,y*scale}; F z=size*scale;
 auto project=[&](V p){return pos+V{(p.x*cy+p.z*sn)*sx,p.y*sy}.rot(c,s)*z;};
 CGContextSetRGBFillColor(g,.076,.072,.086,1);
 CGContextBeginPath(g);
 for(int i=0;i<=240;i++){
  V v=project(edge(i/240.))*(1/scale);
  if(i)CGContextAddLineToPoint(g,v.x,v.y);
  else CGContextMoveToPoint(g,v.x,v.y);
 }
 CGContextFillPath(g);
 if(portrait)pos=pos+V{-240,740}*scale;
 CGContextFlush(g);
 int skip=z>760?1:z>370?2:z>205?5:z>120?10:17;
 F wind=.13*sin(t*4);
 for(int i=0;i<pile.size();i+=skip){
  const auto &f=pile[i]; V a=project(f.p);
  if(a.x<-.09*z||a.x>W+.09*z||a.y<-.09*z||a.y>H+.09*z)continue;
  V b=project(f.p+f.d.rot(1,wind*(f.p.y+.45)));
  strand(a,b,f.light,min(.98,.68+z*.0002));
 }
 for(int j=0;j<2;j++){
  V anchor=j?V{.028,-.116,.19}:V{-.154,-.081,.192};
  V o=project(anchor); F r=z*(j?.080:.086),rr=r*(1.19*(j&&t>16?1:open)+.009);
  F tilt=angle-.22,cc=cos(tilt),ss=sin(tilt);
  for(int Y=max(0,int(o.y-r*2));Y<min(H,int(o.y+r*2+1));Y++)
   for(int X=max(0,int(o.x-r*2));X<min(W,int(o.x+r*2+1));X++){
    V q=(V{X+.5,Y+.5}-o).rot(cc,-ss);
    F u=q.x/r,v=q.y/rr,dist=u*u+v*v;
    F ao=hypot(u,(q.y-r*.13)/(rr+.1*r));
    if(ao<1.85)blend(X,Y,3,2,6,.85*(1-ease(.73,1.75,ao)));
    if(dist>=1)continue;
    F nz=sqrt(1-dist),lit=sat(.67*nz-.37*u-.59*v);
    F col=173+51*lit+34*nz+7*pow(lit,12);
    F dx=(u-.39*(look+yaw)-(j?-.052:.052)),dy=(v-.37*up);
    F pupil=hypot(dx/.452,dy/.474);
    F ink=1-ease(.96,1.01,pupil);
    F spec=exp(-16*((dx+.14)*(dx+.14)+(dy+.25)*(dy+.25)));
    F black=19+7*nz+19*spec+8*pow(pupil,4);
    F shine=1-ease(.087,.118,hypot(dx-.117,dy+.218))+.53*(1-ease(.025,.05,hypot(dx-.22,dy+.102)));
    F color=mix(mix(col,black,ink),255,sat(shine));
    blend(X,Y,color,min(255.,color*.983),min(255.,color*.977+2),sat((1-dist)*min(rr,r)*.56));
   }
 }
}

using C=unsigned;
const C ink=0x1c1c20, blue=0x1472ff, white=0xffffff;
F R(C c){return (c>>16)/255.;}
F G(C c){return ((c>>8)&255)/255.;}
F B(C c){return (c&255)/255.;}
void save(){CGContextSaveGState(g);}
void restore(){CGContextRestoreGState(g);}
void move(F x,F y){CGContextTranslateCTM(g,x,y);}
void zoom(F s){CGContextScaleCTM(g,s,s);}
void turn(F a){CGContextRotateCTM(g,a);}
void opacity(F f){CGContextSetAlpha(g,sat(f));}
void fill(C c,F a=1){CGContextSetRGBFillColor(g,R(c),G(c),B(c),a);}
void line(F x,F y,F X,F Y,F w,C c,F a=1){
 CGContextSetRGBStrokeColor(g,R(c),G(c),B(c),a);CGContextSetLineWidth(g,w);
 CGContextSetLineCap(g,kCGLineCapRound);
 CGContextMoveToPoint(g,x,y);CGContextAddLineToPoint(g,X,Y);CGContextStrokePath(g);
}
void circle(F x,F y,F r,C c,F a=1){
 fill(c,a);CGContextFillEllipseInRect(g,{x-r,y-r,r*2,r*2});
}
void box(F x,F y,F w,F h,F rad,C c,F a=1,bool clip=false){
 auto path=CGPathCreateWithRoundedRect({x-w/2,y-h/2,w,h},rad,rad,nullptr);
 CGContextAddPath(g,path);CGPathRelease(path);
 if(clip)CGContextClip(g);else{fill(c,a);CGContextFillPath(g);}
}
void shade(F x,F y,F blur,C c,F a){
 auto color=CGColorCreateGenericRGB(R(c),G(c),B(c),a);
 CGContextSetShadowWithColor(g,{x*scale,y*scale},blur*scale,color); CGColorRelease(color);
}
void grad(F x,F y,F X,F Y,C a,C b,F alpha=1,F beta=1,bool radial=false){
 CGFloat stops[]={R(a),G(a),B(a),alpha,R(b),G(b),B(b),beta};
 auto rgb=CGColorSpaceCreateDeviceRGB();
 auto q=CGGradientCreateWithColorComponents(rgb,stops,nullptr,2);
 if(radial)CGContextDrawRadialGradient(g,q,{x,y},0,{x,y},X,0);
 else CGContextDrawLinearGradient(g,q,{x,y},{X,Y},3);
 CGGradientRelease(q);CGColorSpaceRelease(rgb);
}
void aura(F x,F y,F w,F h,C color,F a){
 save();move(x,y);CGContextScaleCTM(g,1,h/w);grad(0,0,w,0,color,color,a,0,true);restore();
}
F label(NSString *s,F x,F y,F size,F weight=0,F tracking=0,C color=ink,F align=.5,bool draw=true){
 NSFont *font=[NSFont systemFontOfSize:size weight:weight];
 NSColor *col=[NSColor colorWithDeviceRed:R(color) green:G(color) blue:B(color) alpha:1];
 NSDictionary *attrs=@{NSFontAttributeName:font,NSForegroundColorAttributeName:col,NSKernAttributeName:@(tracking)};
 auto l=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc]initWithString:s attributes:attrs]);
 F w=CTLineGetTypographicBounds(l,nullptr,nullptr,nullptr)-tracking;
 if(draw){
 save();move(x-w*align,y+font.capHeight*.5);CGContextScaleCTM(g,1,-1);
 CGContextSetTextMatrix(g,CGAffineTransformIdentity);CGContextSetTextPosition(g,0,0);
 CTLineDraw(l,g);restore();
 }
 CFRelease(l);return w;
}
F measure(NSString*s,F sz,F wt,F tr){return label(s,0,0,sz,wt,tr,ink,0,false);}
void glass(F x,F y,F w,F h){
 save();move(x,y);
 save();shade(0,-39,66,0x4a3840,.17);box(0,0,w,h,h/2,white);restore();
 save();shade(0,-7,11,0x514753,.15);box(0,0,w,h,h/2,white);restore();
 box(0,0,w,h,h/2,white,1,true);
 grad(0,-h/2,0,h/2,white,0xd3d2d6);
 box(0,-3,w-7,h-10,(h-10)/2,white,1,true);
 grad(0,-h/2,0,h/2,0xfffefe,0xf5f4f6);
 restore();
}
void mic(){
 box(0,-10,26,46,13,white);
 CGContextSetRGBStrokeColor(g,1,1,1,1);CGContextSetLineWidth(g,5);
 CGContextSetLineCap(g,kCGLineCapRound);
 CGContextMoveToPoint(g,-23,-7);CGContextAddArc(g,0,0,23,M_PI,0,true);CGContextAddLineToPoint(g,23,-7);CGContextStrokePath(g);
 line(0,23,0,33,5,white);line(-10,33,10,33,5,white);
}
void button(F x,F y,F size,bool arrow,F pulse){
 if(size<.005)return;
 save();move(x,y);zoom(size);
 if(pulse>0)circle(0,0,64+14*pulse,blue,.12*pulse);
 save();shade(0,-5,10,0x1245bb,.29);circle(0,0,61,0x095dd9);restore();
 save();CGContextAddEllipseInRect(g,{-60,-61,120,120});CGContextClip(g);grad(0,-62,0,61,0x469cff,0x0664f8);restore();
 if(arrow){
 line(0,-24,0,25,8,white);line(0,-24,-23,-1,8,white);line(0,-24,23,-1,8,white);
 }else mic();
 restore();
}
void heading(NSString*s,F start,F off,F t){
 F a=ease(start,start+.34,t)*(1-ease(off,off+.26,t));if(a<=0)return;
 save();opacity(a);move(960,(portrait?144:294)+49*(1-pop(start,.73,t))-28*ease(off,off+.26,t));
 F w=label(s,-21,0,149,.50,-1.2);
 circle(w/2+6,40,15,blue);restore();
}
void beatWave(F x,F y,F t,F amount){
 if(amount<.005)return;
 save();move(x,y);opacity(amount);
 for(int i=-15;i<=15;i++){
 F phase=sin(t*8+i*.52)+.68*sin(i*1.25-t*12)+.72*sin(t*10.1+i*.28);
 F h=10+amount*(.57+.43*cos(i*.21))*(86+48*phase+75*pow(max(0.,cos(t*4*M_PI)),8));
 h=max(h,12.);box(i*27.,0,14,h,7,blue,.91);
 }
 restore();
}
void ring(F r,F width,C color,F alpha=1){
 CGContextSetLineWidth(g,width);CGContextSetRGBStrokeColor(g,R(color),G(color),B(color),alpha);
 CGContextStrokeEllipseInRect(g,{-r,-r,2*r,2*r});
}
// Circular microgrooves with two anisotropic reflections from the studio lights.
void record(F x,F y,F r,F t){
 if(r<2)return;
 F ang=(t-4.63)*3.34;
 save();move(x,y);
 save();shade(12,-34,62,0x34180f,.39);circle(0,0,r,ink);restore();
 save();shade(3,-6,9,ink,.35);circle(0,0,r,ink);restore();
 CGContextFlush(g);
 F X=(x-(portrait?240:0))*scale,Y=(y+(portrait?740:0))*scale,S=r*scale,cs=cos(.89+sin(t*1.8)*.055),ss=sin(.89+sin(t*1.8)*.055);
 for(int j=max(0,int(Y-S));j<min(H,int(Y+S)+1);j++)for(int i=max(0,int(X-S));i<min(W,int(X+S)+1);i++){
  F u=(i-X)/S,v=(j-Y)/S,d=sqrt(u*u+v*v);
  if(d>1||d<.328)continue;
  F k=(u*cs+v*ss)/d;k*=k;
  F a=1-k;
  F gl=1/(1+50*a)+.36/(1+330*(a-.12)*(a-.12))+.37/(1+20*k);
  F groove=cos(1090*d+sin(148*d)*.54)+.6*sin(291*d)+.47*cos(564*d);
  F gap=(d>.938||d<.383||abs(d-.631)<.005||abs(d-.812)<.005||abs(d-.513)<.004);
  F val=18+gl*54+(gap?-8:groove*(5+8*gl))+4*sin(d*73+sin(d*41));
  if(d>.99)val=16+gl*17+64*bell(.994,.0018,d);
  blend(i,j,val,val+1,val+5+gl*6,1);
 }
 zoom(r/700);
 turn(ang);
 ring(240,3,0x555458,.6);circle(0,0,233,0x1044ba);circle(0,0,231,blue);
 ring(213,1.7,white,.69);ring(74,2,0x144daf,.47);ring(71,2,white,.25);
 label(@"SKYNT",0,-130,78,.63,-2,white);
 label(@"S T E R E O",0,128,20,.5,2,white);
 for(int i:{-1,1}){
  save();move(151*i,0);
  for(int k=-3;k<=3;k++){F h=30+22*cos(k*1.85);box(k*11,0,6,h,3,white);}
  restore();
 }
 turn(-ang);
 circle(0,0,18,0x0e48b1);
 circle(0,1,14,0x212127);circle(-2,-2,10,0xadc1dc);circle(-4,-5,6,white);
 restore();
}
F keyTimes[]={8.49,8.60,8.69,8.81,8.96,9.15,9.24,9.37,9.50,9.61,9.75};
NSString *phrase=@"Чуть потише";
void keyboard(F t){
 F in=pop(7.96,.95,t),out=ease(10.46,11.05,t);
 if(in<=0||out>=1)return;
 save();move(960,(portrait?874:715)+(portrait?1100:480)*(1-in+out));turn(-.015);zoom(portrait?.698:.87);
 NSArray *rows=@[@"ЙЦУКЕНГШЩЗХЪ",@"ФЫВАПРОЛДЖЭ",@"ЯЧСМИТЬБЮ"];
 for(int j=0;j<3;j++){
 NSString* row=rows[j];
 for(int i=0;i<row.length;i++){
  NSString *ch=[row substringWithRange:NSMakeRange(i,1)];
  F push=0;
  for(int k=0;k<phrase.length;k++)
   if([[[phrase substringWithRange:NSMakeRange(k,1)] uppercaseString] isEqualToString:ch])push+=bell(keyTimes[k],.052,t);
  save();move((i-(row.length-1)*.5)*157,147*j);
  save();shade(0,-18,24,0x584833,.28);box(0,12,143,131,28,0xb7b5b7);restore();
  box(0,10,143,130,28,0xd2d1d3);
  move(0,14*push);
  box(0,0,143,132,28,0xfdfdfd);
  save();box(0,0,139,128,27,0,1,true);grad(0,-64,0,65,0xf8f7f6,0xe9e8e9);restore();
  box(0,0,143,132,28,blue,push);
  label(ch,0,0,44,.28,0,push>.5?white:0x515057);
  restore();
 }}
 restore();
}
void speaker(F x,F y,F p){
 save();move(x,y);
 fill(ink);CGContextMoveToPoint(g,-44,-16);
 for(auto v:vector<V>{{-27,-16},{-3,-36},{-3,36},{-27,16},{-44,16}})CGContextAddLineToPoint(g,v.x,v.y);
 CGContextClosePath(g);CGContextFillPath(g);
 for(int i=0;i<3;i++){
  CGContextSetRGBStrokeColor(g,R(ink),G(ink),B(ink),i==2?1-p:1);
  CGContextSetLineWidth(g,6);CGContextSetLineCap(g,kCGLineCapRound);
  CGContextAddArc(g,-8,0,25+15*i,-.72,.72,false);CGContextStrokePath(g);
 }
 restore();
}
void scene(F t){
 F lp=ease(3.89,4.62,t)*(1-ease(7.24,7.98,t)),cool=ease(7.27,8.09,t)*(1-ease(13.22,14.52,t));
 grad(0,0,480,1080,0xfffbf7,0xeae3e0);
 aura(1080,520,1020,800,white,.59);
 if(lp>0)grad(210,0,1200,1080,0xffe7bb,0xff9869,lp,lp);
 if(cool>0)grad(420,0,1070,1080,0xebf5ff,0xadd1fc,cool,cool);
 F a=ease(.69,1.78,t),b=pop(1.89,.99,t),sz=exp(mix(log(3340),log(portrait?655:457),a))*(1-(portrait?.798:.71)*b);
 F x=960-472*b+.061*sz,y=540+sz*.092+(21-17*b)*sin(t*5)-36*a+45*b;
 F hit=bell(1.72,.088,t);
 F ang=.065-.16*a+.11*b+.09*sin(7*t)*a, yaw=-.08+.17*ease(.44,.58,t);
 F look=-.31+1.15*ease(.42,.55,t),up=-.19-.4*a+.49*b;
 F open=1-.995*(bell(.34,.068,t)+bell(1.69,.063,t)+bell(3.79,.06,t)+bell(5.85,.07,t)+bell(7.65,.064,t)+bell(10.45,.06,t)+bell(12.76,.06,t)+bell(14.18,.06,t)+bell(16.89,.073,t));
 if(t<4.4){
  aura(939-438*b,(portrait?871:774)-112*b,246-150*b,30-17*b,0x312833,.32*a*(1-sat(b)));
  heading(@"Скажи",1.98,3.79,t);
  F off=ease(3.82,4.33,t);
  if(b>.01)glass(960+(portrait?1610:550)*off,560+650*off,217+995*b,180);
  F speak=bell(2.57,.23,t)+bell(3.22,.29,t);
  button(1475+(portrait?1610:550)*off,560+650*off,pop(2.18,.7,t)*(1+.07*speak),false,speak);
  for(int i=0;i<2;i++){
   F z=2.46+.53*i;save();opacity(ease(z,z+.22,t));
   label(i?@"музыку":@"Включи",(i?915:590)+(portrait?1610:550)*off,551+24*(1-pop(z,.6,t))+650*off,88,.23,-1,ink,0);restore();
  }
  save();move(960,portrait?960:826);zoom(portrait?1:.54);beatWave(0,0,t,speak*(1-off));restore();
 }
 if(t>3.86&&t<8.05){
  F f=ease(3.88,4.67,t)*(1-ease(7.19,8.02,t));
  if(portrait)record(960,mix(-1610,-125+27*sin(t*2),f),767,t);
  else record(mix(-846,338+20*sin(t*2),f),550+40*cos(t*1.19),762-68*f,t);
  F hop=pow(.5+.5*cos(t*4*M_PI),2);
  F k=ease(3.84,4.62,t)*(1-ease(7.21,7.95,t));
  x=mix(x,(portrait?968:1450)+27*sin(t*tau),k);
  y=mix(y,(portrait?933:445)+52*hop,k)-198*sin(k*M_PI);
  sz=mix(sz,(portrait?515:437)+15*hop,k);ang+=k*(.17*sin(t*tau)-.06);
  hit+=k*.82*hop;look-=k*(portrait?.79:1.69);up+=k*(portrait?-.94:.29);yaw-=(portrait?.09:.24)*k;
  aura(portrait?950:1440,portrait?1253:744,259,38,0x5b1a0a,.33*k);
  save();move(portrait?960:1440,portrait?1440:864);zoom(portrait?1.12:.78);beatWave(0,0,t,k);restore();
 }
 if(t>=7.3){
  F p=pop(7.47,portrait?.99:.88,t),out=ease(13.22,13.87,t),vol=ease(10.50,11.16,t);
  F quiet=ease(11.28,12.23,t);
  heading(@"Или напиши",7.91,portrait?10.53:10.35,t);
  keyboard(t);
  if(p>.001&&out<1){
   F h=180+25*vol,yy=560-56*(1-vol)+(portrait?1450:700)*out;
   glass(960,yy+(portrait?1490:800)*(1-p),1212+(portrait?100:180)*vol,h);
   if(t>=7.74&&t<10.73){
    int n=0;while(n<phrase.length&&keyTimes[n]<=t)n++;
    save();move(0,(portrait?1490:800)*(1-p));opacity(ease(7.74,7.95,t)*(1-ease(10.49,10.72,t)));
    F w=label([phrase substringToIndex:n],590,yy-7,87,.23,-1,ink,0);
    if(t<10.20)box(598+w,yy,5,96,2.5,blue);
    button(1475,yy,p*(1-.19*bell(10.48,.068,t)),n>0,0);restore();
   }
   if(t>10.72){
    save();opacity(ease(10.72,11.08,t));
    speaker(portrait?424:395,yy,quiet);
    box(888,yy,788,24,12,0xdadbe1);
    F width=788*(.70-.10*quiet);
    box(494+width*.5,yy,width,24,12,blue);
    save();shade(0,-5,10,ink,.23);circle(494+width,yy,33,white);restore();
    label([NSString stringWithFormat:@"%d%%",70-int(round(quiet*10))],1446,yy,80,.47,-1);restore();
    save();move(960,(portrait?996:827)+(portrait?1450:700)*out);zoom(1.18);beatWave(0,0,t,ease(10.77,11.24,t)*(1-.64*quiet));restore();
   }
  }
  F fly=ease(10.44,11.24,t);
  x=mix(x,1078-79*quiet,fly);y=mix(y-56*p,portrait?208:324,fly)-139*sin(fly*M_PI);
  sz=mix(sz,portrait?478:262,fly);up+=fly*.98;look-=fly*1.08;
  F end=ease(13.20,14.17,t);
  x=mix(x,963,end);y=mix(y,(portrait?133:310)+10*sin(t*4),end)-131*sin(end*M_PI);
  sz=mix(sz,portrait?567:373,end);
  hit+=bell(14.18,.098,t);
  ang+=end*(-.09+.05*sin(t*4)-.12*bell(16.9,.23,t));look+=end*(.85-1.1*ease(15.32,15.51,t)+.41*ease(16.85,17.03,t));up-=end*.98;
  if(t>13.5){
   aura(944,portrait?427:503,202,26,0x342c38,.30*end);
   F reveal=pop(13.64,1.02,t);
   save();opacity(ease(13.64,14.14,t));move(960,666+144*(1-reveal));zoom(.8+.2*reveal);
   label(@"SKYNT",0,0,portrait?293:239,.64,1.5);restore();
   save();opacity(ease(14.17,14.68,t));label(@"Твой помощник для Mac",960,(portrait?927:866)+41*(1-pop(14.17,.99,t)),portrait?80:63,.18,-.4,0x353338);restore();
  }
 }
 hero(t,x,y,sz,ang,yaw,1+.10*hit,1-.16*hit,look,up,open);
}
#include "main.h"
