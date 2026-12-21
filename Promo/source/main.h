int main(int argc,char**argv){@autoreleasepool{
 portrait=argc>5;
 scale=atof(argv[1]); W=lround((portrait?1440:1920)*scale); H=lround((portrait?2560:1080)*scale);
 auto cs=CGColorSpaceCreateDeviceRGB(); px=new U[W*H*4];
 g=CGBitmapContextCreate(px,W,H,8,W*4,cs,kCGImageAlphaPremultipliedLast);
 CGContextTranslateCTM(g,0,H);CGContextScaleCTM(g,scale,-scale);
 if(portrait)move(-240,740);
 groom();
 for(int i=atoi(argv[2]);i<atoi(argv[3]);i+=atoi(argv[4])){@autoreleasepool{
  scene(i/60.);
  CGContextFlush(g);
  fwrite(px,1,W*H*4,stdout);
 }}
}}
