// Offline animation on a 1440 x 900 Mac display. Times are in seconds.
#include "drawing.h"
#include <map>
#include <string>
map<string,CGImageRef> loaded;
CGImageRef img(string name) {
 auto &im=loaded[name];
 if(!im){
  auto url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:(name+(name=="wall"||name=="soft"||name=="son"?".jpg":".png")).c_str()]];
  auto src=CGImageSourceCreateWithURL((__bridge CFURLRef)url,nullptr);
  if(!src){fprintf(stderr,"missing %s\n",name.c_str());exit(2);}
  im=CGImageSourceCreateImageAtIndex(src,0,nullptr);CFRelease(src);
 }
 return im;
}
void picture(string name,F x,F y,F w,F h=0,F alpha=1){
 if(w<=.01||alpha<=.001)return;
 auto im=img(name);if(!h)h=w*CGImageGetHeight(im)/CGImageGetWidth(im);
 save();move(x,y);CGContextScaleCTM(g,1,-1);if(alpha<1)opacity(alpha);
 CGContextDrawImage(g,{-w/2,-h/2,w,h},im);restore();
}
void symbol(string name,F x,F y,F size,C c=ink){
 auto im=img(name);
 F h=size*CGImageGetHeight(im)/CGImageGetWidth(im);
 save();move(x,y);CGContextScaleCTM(g,1,-1);
 CGRect fr={-size/2,-h/2,size,h};
 CGContextClipToMask(g,fr,im);fill(c);CGContextFillRect(g,fr);restore();
}
void arc(F x,F y,F r,F w,C c,F a=1,F start=0,F length=tau){
 CGContextSetRGBStrokeColor(g,R(c),G(c),B(c),a);
 CGContextSetLineWidth(g,w);CGContextSetLineCap(g,kCGLineCapRound);
 CGContextAddArc(g,x,y,r,start,start+length,false);CGContextStrokePath(g);
}
F now,mag,ox,oy;bool tall=false;
V screen(V v){return {ox+mag*v.x,oy+mag*v.y};}
void drop(F x,F y,F blur,C c,F a){shade(x*mag,y*mag,blur*mag,c,a);}
F E(F a,F b){return ease(a,b,now);}
F P(F a,F d){return pop(a,d,now);}
F Q(F a,F d=.06){return bell(a,d,now);}
void frame(F x,F y,F w,F h,F r,C c,F a=1){box(x,y,w,h,r,c,a);}
void cut(F x,F y,F w,F h,F r){box(x,y,w,h,r,0,1,true);}
void wallpaper(){
 picture("wall",720,450,1440,900);
 F blur=E(.95,2.6)*(1-E(5.38,6.43))*.62+E(12.7,13.79)*(1-E(18.36,19.68))*.86;
 if(blur>.001)picture("soft",720,450,1440,900,blur);
}
void menu(){
 bool safari=now>=6.79&&now<12.81;
 grad(0,0,0,37,0x141421,0x141421,.20,0);
 symbol("apple.logo",21,13,13.6,white);
 F x=43;
 for(NSString*s in @[(safari?@"Safari":@"Finder"),@"Файл",@"Правка",@"Вид",(safari?@"История":@"Переход"),@"Окно",@"Справка"]){
  x+=label(s,x,13,13.1,x==43?.48:.11,0,white,0)+20;
 }
 label(@"Пн, 9 июня   21:45",1425,13,13,.18,0,white,1);
 symbol("switch.2",1290,13,16,white);symbol("magnifyingglass",1260,13,14,white);
 symbol("wifi",1229,13,17,white);symbol("battery.100percent",1194,13,24,white);
 if(now>1.73&&now<18.9)circle(1164,13,3,0xffac25);
 // The opaque camera housing has a shallow shoulder at each corner.
 frame(720,5,165,41,9,0x060608);
 circle(720,11.5,3.7,0x101016);circle(720,11.5,2.2,0x131522);circle(719.6,10.7,.67,0x354359);
}
constexpr F safariX=432;
void dock(){
 if(oy+mag*760>H/scale)return;
 save();
 drop(0,-5,11,0x101221,.28);
 frame(720,854,762,74,25,white,.37);restore();
 save();cut(720,854,760,72,24);
 picture("soft",720,450,1440,900,.82);
 grad(0,818,0,895,white,white,.24,.36);restore();
 F hover=E(6.35,6.69)*(1-E(6.80,7.13));
 for(int i=0;i<12;i++){
  F bump=(i==1?1:(i==0||i==2?.4:0))*hover;
  F dx=(i==0?-1:i==1?0:1)*8*hover;
  F x=377+55*i+dx,y=852-10*bump-(i==1?15*Q(6.9,.083):0);
  F w=56+18*bump;
  if(i==11)picture("icon",x,y,w*.894);
  else picture("dock"+to_string(i),x,y,w);
  if(i==0||i==11||(i==1&&now>6.8))circle(x,883,2.05,0x222226,.78);
 }
 line(1018,829,1018,880,1,ink,.28);
 // Translucent wastebasket.
 save();move(1055,852);
 frame(0,1,34,43,7,white,.75);
 for(int i=-3;i<=3;i++)line(i*4,-15,i*3.52,18,1.3,0x9a9fa5,.64);
 frame(0,-18,37,7,3.5,0xdddde0);frame(0,-18,33,4.7,2.3,0x8e929e);restore();
 if(hover>.22){
  save();opacity(hover);
  frame(safariX,779,65,27,7,0xfaf9fc,.91);
  label(@"Safari",safariX,779,13,.18);restore();
 }
}
void bezel(){
 if(tall){
  grad(0,0,320,1920,0x14131e,0x211e26);
  aura(895,840,1190,997,0x9e6c59,.57);
  aura(145,660,670,812,0x4c7299,.37);
  aura(540,oy+mag*940,1010,118,0x07050a,.69);
 }else grad(0,0,650,1080,0x33313b,0x131219);
 save();move(ox,oy);zoom(mag);
 save();drop(0,-8,27,0,.67);frame(720,451,1463,924,25,0x939496);restore();
 frame(720,451,1461,922,24,0x070708);
 frame(720,913,1660,8,3,0xc6c4c5);frame(720,916,1657,8,4,0x72717a);
 frame(720,911,220,6,3,0x45444a);
 restore();
}
void panel(){
 F hover=E(1.18,1.4)*(1-E(1.67,1.92));
 F open=P(1.695,.67)*(1-(tall?E(13.66,13.98):E(18.79,19.09)));
 F w=mix(76+16*hover,380,open)-4*Q(1.67,.045);
 F h=mix(26+2*hover,44,open)-2*Q(1.67,.045);
 F y=32+2*open+h/2;
 F listen=E(1.69,1.88)*(1-E(5.25,5.45));
 save();move(720,y);
 save();drop(0,-4,11,0x14112c,.26);frame(0,0,w,h,h/2,0xf7f6ff,.74+.12*open);restore();
 save();cut(0,0,w,h,h/2);
 grad(0,-h/2,0,h/2,white,0xeff5ff,.72,.32);
 frame(0,0,w,h,h/2,0x76bcff,.13*listen);
 if(listen>.01){
   F energy=Q(2.98,.16)+Q(3.43,.14)+Q(3.83,.19)+Q(4.26,.13)+Q(4.64,.16);
   circle(167,0,13+5.8*energy,blue,energy*.18);
 }
 if(open>.07){
  int mode=0;
  for(F z:{3.10,3.73,4.18,4.62,5.31,6.10,7.18,8.94,10.91,12.26,13.41})if(now>=z)mode++;
  picture("panel"+to_string(mode),0,0,380,44,sat((open-.64)*3.1));
 }
 restore();
 if(now<5.56||now>13.31){
  F x=-167*open;
  save();move(x,0);turn(.1*sin(now*5)*listen);
  if(now<19.04)picture("mark",0,0,(16+6*open)*(1+.045*sin(now*9)*listen),0,(1-E(5.46,5.56))+E(13.31,13.42));
  restore();
  if(now>13.42&&open>.9){
   circle(x+6,6,6.3,white);circle(x+6,6,5.3,0x2aba6a);symbol("checkmark",x+6,6,7,white);
  }
 }else {
  arc(-167,0,11,1.8,0x6f7998,.25);arc(-167,0,11,1.8,0x1774ff,1,now*8,4.03);
 }
 restore();
}
void google(F x,F y,F s){
 save();move(x,y);zoom(s);
 NSArray *letters=@[@"G",@"o",@"o",@"g",@"l",@"e"];
 C cols[]={0x4285f4,0xea4335,0xfbbc05,0x4285f4,0x34a853,0xea4335};
 for(int i=0;i<6;i++)move(label(letters[i],0,0,36,.42,0,cols[i],0)-.9,0);
 restore();
}
void results(){
 google(206,234,.94);
 save();drop(0,-2,6,0x171927,.17);frame(711,238,697,46,23,white);restore();
 label(@"Apple WWDC 2025 последние новости",387,238,16,.05,0,ink,0);
 symbol("magnifyingglass",1033,238,20,0x4285f4);symbol("mic.fill",992,238,14,0x4285f4);
 circle(1230,236,17,0x4285f4);label(@"S",1230,236,17,.28,0,white);
 F x=383;
 for(NSString *s in @[@"Все",@"Новости",@"Видео",@"Картинки",@"Короткие видео",@"Ещё"]){
  x+=label(s,x,291,14,.16,0,x==383?ink:0x66686f,0)+24;
 }
 line(153,310,1287,310,1,0xe4e4e7);line(382,309,413,309,3,ink);
 NSArray *titles=@[@"Apple представила macOS Tahoe 26 на WWDC",@"Что изменится в Spotlight на Mac",@"WWDC 2025. Главное с презентации Apple"];
 NSArray *sites=@[@"Apple Newsroom",@"TechCrunch",@"WWDC25"];
 NSArray *links=@[@"https://www.apple.com  ›  newsroom  ›  2025  ›  06",@"https://techcrunch.com  ›  2025  ›  06  ›  09",@"https://developer.apple.com  ›  wwdc25"];
 NSArray *a=@[@"В новой версии macOS появились дизайн Liquid Glass, приложение «Телефон»",@"Spotlight научится выполнять сотни действий. Прямо из поиска можно будет",@"Запись презентации и анонсы новых инструментов для разработчиков."];
 NSArray *b=@[@"и перевод разговоров в реальном времени.",@"отправить письмо или поставить напоминание.",@""];
 for(int i=0;i<3;i++){
  F y=357+146*i;
  circle(400,y,16,0xf4f5f6);
  if(i==1)label(@"TC",400,y,14,.75,-1,0x00a043);else symbol("apple.logo",400,y,14);
  label(sites[i],427,y-9,14,.16,0,ink,0);label(links[i],427,y+10,12,0,0,0x55565b,0);
  symbol("ellipsis",764,y,14);
  F u=label(titles[i],382,y+40,22,.10,0,0x1a0dab,0);
  if((i==0&&now>8.39)||(i==1&&now>8.70))line(382,y+53,382+u,y+53,1,0x1a0dab);
  label(a[i],382,y+73,14,.08,0,0x434550,0);
  label(b[i],382,y+95,14,.08,0,0x434550,0);
 }
}
void highlight(F x,F y,NSString*s,F start){
 F width=measure(s,21,.12,0);
 F amount=E(start,start+.29);
 if(amount>0)frame(x+width*amount/2,y+2,width*amount,29,1,0xb4d7ff);
 label(s,x,y,21,.12,0,ink,0);
}
void newsroom(){
 F scroll=E(9.55,10.03)*271;
 save();move(0,-scroll);
 label(@"ПРЕСС-РЕЛИЗ      9 июня 2025 г.",355,303,13,.40,0,0x757579,0);
 label(@"Apple представила",353,362,55,.56,-1.2,ink,0);
 label(@"macOS Tahoe 26",353,426,55,.56,-1.2,ink,0);
 save();cut(720,625,866,285,17);
 picture("son",720,627,866);
 grad(0,500,0,775,0x19255d,0x230032,.05,.39);
 save();drop(0,-4,22,0x1b132e,.27);
 symbol("apple.logo",539,619,69,white);
 label(@"macOS",731,616,82,.51,-2,white);restore();
 frame(944,619,118,106,31,white,.35);label(@"26",944,617,72,.54,-2,white);
 restore();
 label(@"В macOS Tahoe появится перевод в реальном времени.",355,821,21,.12,0,ink,0);
 highlight(355,862,@"В FaceTime можно будет читать субтитры с переводом",10.03);
 label(@"и при этом слышать голос собеседника.",355,897,21,.12,0,ink,0);
 label(@"Новые функции также появятся в «Сообщениях» и «Телефоне».",355,946,21,.12,0,ink,0);
 restore();
 frame(720,227,1134,53,0,0xf7f8fa,.97);symbol("apple.logo",244,226,19);
 label(@"Newsroom",266,227,22,.5,0,ink,0);
 label(@"Новости     Пресс-релизы     Поиск",1179,227,14,.14,0,ink,1);
}
void tech(){
 F scroll=E(11.49,11.97)*275;
 save();move(0,-scroll);
 label(@"APPS",294,309,15,.55,0,0x078443,0);
 label(@"Что теперь умеет",291,369,52,.64,-.7,ink,0);
 label(@"Spotlight на Mac",291,425,52,.64,-.7,ink,0);
 label(@"Maxwell Zeff     •     9 июня 2025",294,491,15,.22,0,0x55555c,0);
 save();cut(720,670,854,275,14);
 grad(310,538,1060,799,0x183c71,0x46bbc4);
 aura(621,782,450,295,0xbe8cfe,.92);
 frame(720,666,619,73,36.5,white,.88);
 symbol("magnifyingglass",455,666,31,0x606571);
 label(@"Написать письмо",490,664,27,.15,0,0x505356,0);
 picture("dock3",975,666,54);restore();
 label(@"В macOS Tahoe поиск сможет выполнять сотни действий.",294,864,21,.12,0,ink,0);
 highlight(294,906,@"Отправить письмо можно будет прямо из Spotlight.",11.93);
 label(@"Для частых команд можно задать короткие сочетания клавиш.",294,947,21,.12,0,ink,0);
 restore();
 frame(720,231,1134,61,0,white);
 label(@"TC",217,231,38,.8,-3,0x08a34b);label(@"TechCrunch",268,230,24,.63,-.5,ink,0);
 label(@"Новости      Стартапы      ИИ      Приложения",1162,231,15,.26,0,ink,1);
 symbol("magnifyingglass",1212,231,19);line(153,260,1287,260,1,0xe7e7e7);
}
void safari(){
 F k=(E(6.78,7.105)+.019*Q(7.104,.089)*E(6.78,7.07))*(1-E(12.49,13.09));
 if(k<.003)return;
 save();move(mix(safariX,720,k),mix(849,450,k));zoom(k);move(-720,-450);
 save();drop(0,-19,38,0x101324,.38);frame(720,450,1134,692,20,white);restore();
 cut(720,450,1134,692,20);
 int page=(now>=8.06)+(now>=9.04)+(now>=10.95);
 if(page==1)results();
 else if(page==2)newsroom();
 else if(page==3)tech();
 else{
  grad(0,192,250,800,0xf6f6fa,0xe3e7ee);
  label(@"Избранное",422,364,25,.54,0,ink,0);
  NSArray *apps=@[@"Apple",@"iCloud",@"Карты",@"Почта",@"Музыка",@"Заметки"];
  for(int i=0;i<6;i++){
   F x=458+104*i;
   frame(x,444,73,73,16,white);
   if(i==0)symbol("apple.logo",x,443,35);
   else picture("dock"+to_string(vector<int>{0,5,4,3,8,7}[i]),x,444,63);
   label(apps[i],x,503,13,.1);
  }
 }
 frame(720,151,1134,96,0,0xf4f5f8);
 for(int j=0;j<3;j++)circle(176+19*j,135,6.4,vector<C>{0xff5e58,0xfdbb2e,0x26c840}[j]);
 symbol("sidebar.left",255,135,20);symbol("chevron.down",281,135,10);
 symbol("chevron.left",320,135,10);symbol("chevron.right",358,135,10,0xadaeb1);
 symbol("square.and.arrow.up",1160,134,16);symbol("plus",1207,135,17);symbol("square.on.square",1251,135,19);
 bool focus=now>7.24&&page==0;
 if(focus)frame(720,135,568,36,15,0x69b0fc);
 frame(720,135,563,31,13,white);
 NSString* query=@"Apple WWDC 2025 последние новости";
 if(focus){
  int n=round(E(7.29,7.96)*query.length);
  F w=label([query substringToIndex:n],467,135,14,.13,0,ink,0);
  line(468+w,127,468+w,143,1.3,blue);
 }else label((@[ @"Поиск или имя веб-сайта",query,@"apple.com",@"techcrunch.com"])[page],720,135,14,.13,0,page?ink:0x87868a);
 symbol("arrow.clockwise",981,135,13);symbol("macwindow",459,135,14,0x76787f);
 int n=1+(now>8.56)+(now>8.89);
 F w=1122./n;
 for(int i=0;i<n;i++){
  F x=159+w*(i+.5);
  if(i==max(page-1,0))frame(x,181,w-5,29,10,white);
  if(i==1)symbol("apple.logo",x-116,181,12);
  else if(i==2)label(@"TC",x-114,181,13,.78,-.8,0x008735);
  label((@[page?@"Apple WWDC 2025 — Поиск":@"Начальная страница",@"macOS Tahoe 26 — Apple",@"Spotlight — TechCrunch"])[i],x,181,12.8,.14);
 }
 for(F start:{7.91,8.90,10.82}){
  F v=ramp(start,start+.376,now);if(v>0&&v<1)line(154,199,154+1130*v,199,2.5,blue);
 }
 restore();
}
struct Key{F t,x,y,z;};
V path(initializer_list<Key> keys,bool camera=false){
 auto prev=*keys.begin();
 for(auto k:keys){
  if(now<=k.t&&prev.t<k.t){
   F a=E(prev.t,k.t);
   F z=mix(prev.z,k.z,a);
   if(camera)return {mix(prev.x*prev.z,k.x*k.z,a)/z,mix(prev.y*prev.z,k.y*k.z,a)/z,z};
   return {mix(prev.x,k.x,a),mix(prev.y,k.y,a),z};
  }
  prev=k;
 }
 return {prev.x,prev.y,prev.z};
}
void foreground(){
 // System cursor is a separate layer. The pointer hotspot is (5,5) at 28 x 40.
 V hand=path({{0,929,496,1.34},{.31,913,484,1.34},{1.25,735,49,1.21},{1.52,727,48,1.18},{1.85,727,48,1.18},{2.54,883,164,1.1},{5.7,906,186,1.1},{6.58,1311,378,1.3},{14.62,1311,378,1.3},{16.15,805,226,1.17},{17.60,801,167,1.15},{18.16,808,136,1.1},{18.49,808,136,1.1},{19.5,963,308,1.25}});
 V p=screen(hand);
 F tap=Q(1.68,.05)+Q(18.33,.054);
 F u=hand.z*mag*(1-.15*tap);
 if(now>13.63&&now<18.65){
  F r=P(13.63,.75),close=E(18.33,18.54);
  F a=E(13.63,13.75)*(1-close);
  F size=(1+.083*(1-r)-.057*close);
  V note=screen({720,211+6*(1-r)});
  picture(now>15.97?"hover":"sticker",note.x,note.y,226*mag*size,0,a);
 }
 if(now>5.46&&now<13.42){
  V h=path({{5.46,553,56,22},{5.9,632,142,87},{6.24,671,279,117},
   {6.71,448,866,55},{6.78,448,866,55},{7.24,713,156,66},{7.38,713,156,66},
   {7.93,857,157,56},{8.46,604,418,63},{8.55,604,418,63},{8.82,634,568,67},
   {8.90,634,568,67},{9.23,770,351,71},{9.49,821,450,68},{10.03,386,610,62},
   {10.34,901,612,61},{10.53,901,612,61},{10.93,1119,201,60},{11.05,1119,201,60},
   {11.46,795,521,82},{11.92,325,653,61},{12.22,816,651,61},{12.32,816,651,61},
   {12.81,878,393,117},{13.34,553,56,22}});
  F hit=0;
  for(F click:{6.71,7.24,8.46,8.82,10.03,10.93,11.92}){
   F a=ramp(click,click+.31,now);hit+=Q(click,.058);
   if(a>0&&a<1){
    V q=screen(h+V{-h.z*.345,-h.z*.338});
    arc(q.x,q.y,(9+a*40)*mag,2.5*mag,blue,.84*(1-a));
   }
  }
  V loc=screen(h);F size=mag*h.z;
  F twist=sin(now*8)*.065+.38*Q(5.89,.222)-.22*Q(6.33,.20)+.30*Q(12.84,.23);
  if(now<7.16||now>12.54)aura(loc.x,loc.y,size*.97,size*.94,0xfff9ea,.31);
  aura(loc.x,loc.y+size*.37,size*.59,size*.27,0x090911,.20);
  hero(now,loc.x,loc.y,size*(1-hit*.19),twist,.09*cos(now*5),1+.08*hit,1-.08*hit,.75*sin(now*4),-.55,1-.98*(Q(6.14)+Q(9.34)+Q(12.88)));
 }
 picture("arrow",p.x+9*u,p.y+15*u,28*u,40*u,(1-E(2.42,2.78))+E(15.19,15.66));
}
void endcard(){
 F alpha=E(18.93,19.72);if(!alpha)return;
 grad(0,0,150,tall?1920:1080,0xfffbf7,0xebe3e0,alpha,alpha);
 F z=P(19.01,1.38);
 if(z<.001)return;
 V dest=screen({720,45});
 F x=mix(dest.x,tall?540:965,z),y=mix(dest.y,tall?701:309,z)+8*sin(now*4);
 F sz=mix(16*mag,356,z);
 aura(tall?526:943,tall?904:503,205,31,0x453a44,.27*alpha);
 hero(now,x,y,sz,-.09+.09*sin(now*3),.06,1,1,.4+.38*sin(now*4),-.28,1-.993*Q(20.96,.076));
 save();if(tall)move(-420,425);opacity(E(19.31,19.84));
 label(@"SKYNT",960,655+82*(1-P(19.31,1)),233,.64,1.5);
 opacity(E(19.55,20.14));label(@"Твой помощник для Mac",960,848+54*(1-P(19.55,1)),63,.18,-.4,0x353338);restore();
}
void scene(F t){
 now=t;
 // Camera positions are in display points. Keep the notch in view during speech.
 V cam=path({{0,720,450,1.116},{.56,720,450,1.143},{1.62,720,211,2.52},{2.69,720,135,3.97},
 {5.38,720,128,4.19},{5.93,663,178,3.05},{6.64,720,450,1.17},{6.88,720,450,1.17},
 {7.53,720,267,2.05},{8.52,688,412,1.94},{8.94,690,451,1.92},{9.45,720,453,1.68},
 {10.25,708,535,2.08},{10.94,750,406,1.69},{11.39,710,433,1.75},{12.19,653,543,2.14},
 {12.91,720,450,1.18},{13.33,720,272,1.98},{14.13,720,213,4.12},{18.35,720,211,4.41},{19.37,720,170,3.25}},true);
 mag=cam.z;ox=960-cam.x*mag;oy=540-cam.y*mag;
 if(tall){
  V phone=path({{0,720,450,.627},{.56,720,450,.651},{1.65,720,195,1.98},
   {2.68,720,125,2.46},{5.36,720,132,2.56},{6.06,656,267,2.18},
   {6.64,558,555,1.44},{6.86,558,555,1.44},{7.55,720,306,1.76},
   {8.49,674,425,1.48},{9,667,466,1.42},{9.54,714,431,1.20},{10.24,667,520,1.48},
   {10.96,793,367,1.30},{11.52,699,447,1.23},{12.18,652,540,1.39},
   {12.80,720,450,.78},{13.36,720,302,1.84},{14.07,720,205,3.67},
   {18.36,720,204,3.87},{19.37,720,157,2.84}},true);
  mag=phone.z;ox=540-phone.x*mag;oy=960-phone.y*mag;
 }
 if(t<19.75){
  bezel();
  save();move(ox,oy);zoom(mag);cut(720,450,1440,900,16);
  wallpaper();menu();dock();safari();panel();restore();
  foreground();
 }
 endcard();
}
#include "output.h"
