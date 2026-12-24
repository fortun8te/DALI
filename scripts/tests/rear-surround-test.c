/* The rear stream of Surround. The DSP itself is extracted from outputs/airplay.c by
 * rear-surround.sh, so this always tests the production code. */
enum {N=88200};
static uint8_t in[N*4], out[N*4];
static void put(uint8_t*b,int i,int l,int r){b[i*4]=(uint16_t)(int16_t)l&0xff;b[i*4+1]=(uint16_t)(int16_t)l>>8;b[i*4+2]=(uint16_t)(int16_t)r&0xff;b[i*4+3]=(uint16_t)(int16_t)r>>8;}
static int gl(uint8_t*b,int i){return (int16_t)(b[i*4]|(b[i*4+1]<<8));}
static int gr(uint8_t*b,int i){return (int16_t)(b[i*4+2]|(b[i*4+3]<<8));}
static struct rear_state st;
static double rms(const double*x,int n){double s=0;for(int i=0;i<n;i++)s+=x[i]*x[i];return sqrt(s/n);}
static double corr(const double*x,const double*y,int n){double xy=0,xx=0,yy=0;for(int i=0;i<n;i++){xy+=x[i]*y[i];xx+=x[i]*x[i];yy+=y[i]*y[i];}return xy/sqrt(xx*yy+1e-9);}
static double A[N],B[N],C[N],D[N];
static void measure(const char*name,double*rl,double*rr,double*c,int*peak){
  int s=8820,n=N-s,p=0; for(int i=0;i<n;i++){A[i]=gl(out,i+s);B[i]=gr(out,i+s);if(abs(gl(out,i+s))>p)p=abs(gl(out,i+s));if(abs(gr(out,i+s))>p)p=abs(gr(out,i+s));}
  *rl=rms(A,n);*rr=rms(B,n);*c=corr(A,B,n);*peak=p;
  printf("%-22s rearL %7.0f rearR %7.0f corr(L,R) %+.2f peak %d\n",name,*rl,*rr,*c,p);
}
static double rnd(void){return 2.0*rand()/RAND_MAX-1.0;}
enum {LAG=REAR_FFT_FRAMES, LONG=44100*20};
static double decibels(double a,double b){return 10*log10((a+1e-9)/(b+1e-9));}
static void render(const uint8_t*from,uint8_t*to,int frames,int mode,struct rear_state*s,bool direct){
  memcpy(to,from,(size_t)frames*4); channel_mix_apply(to,(size_t)frames*4,2,16,mode,s,direct); }
/* Power of the pair over the song as set, both channels, from frame `from` on. */
static double split(const uint8_t*song,const uint8_t*pair,int from,int to){
  double a=0,b=0; for(int i=from;i<to;i++){ double l=gl((uint8_t*)song,i-LAG),r=gr((uint8_t*)song,i-LAG),x=gl((uint8_t*)pair,i),y=gr((uint8_t*)pair,i); a+=l*l+r*r; b+=x*x+y*y; }
  return decibels(b,a); }
int main(void){
  double rl,rr,c; int pk;
  static uint8_t song[LONG*4], back[LONG*4], ahead[LONG*4];

  /* 1. Off is the recording, sample for sample, and every kind of stream leaves
        with the same delay: extra speakers, both pairs, Surround off and tests. */
  srand(3); for(int i=0;i<N;i++)put(in,i,(int)(9000*rnd()),(int)(9000*rnd()));
  for(int mode=0;mode<3;mode++){ rear_state_init(&st,44100); st.wet=0; render(in,out,N,mode,&st,true);
    for(int i=0;i<N;i++){ int l=i<LAG?0:gl(in,i-LAG), r=i<LAG?0:gr(in,i-LAG); assert(gl(out,i)==l&&gr(out,i)==r); } }
  rear_state_init(&st,44100); render(in,out,N,0,&st,false); for(int i=LAG;i<N;i++)assert(gl(out,i)==gl(in,i-LAG));

  /* 2. The bass stays in the back, at full level and in step with the front. */
  { const double hz[]={30,45,60,80,100}; for(int k=0;k<5;k++){
      for(int i=0;i<LONG;i++){int x=(int)(9000*sin(2*M_PI*hz[k]*i/44100.0));put(song,i,x,x);}
      rear_state_init(&st,44100); render(song,back,LONG,1,&st,false); double level=split(song,back,44100,LONG);
      double sum=0,both=0; for(int i=44100;i<LONG;i++){double f=gl(song,i-LAG),b=gl(back,i);sum+=(f+b)*(f+b);both+=4*f*f;}
      printf("bass %3.0f Hz: back %+.2f dB, both pairs together %+.2f dB\n",hz[k],level,decibels(sum,both));
      assert(fabs(level)<0.3); assert(fabs(decibels(sum,both))<0.2); } }

  /* 3. The front/back split stays where it was set, for a voice, a normal mix, a wide
        one and a mix that keeps changing, and it never pumps from second to second. */
  { const char*name[]={"centre only","normal mix","very wide","changing"}; for(int kind=0;kind<4;kind++){
      double lm=0,ll=0,lr=0; srand(11); for(int i=0;i<LONG;i++){
        double wide=kind==0?0:kind==1?0.45:kind==2?1.0:((i/44100/4)%2?0.9:0.1);
        lm+=0.12*(rnd()-lm); ll+=0.12*(rnd()-ll); lr+=0.12*(rnd()-lr);
        put(song,i,(int)(30000*((1-wide)*lm+wide*ll)),(int)(30000*((1-wide)*lm+wide*lr))); }
      rear_state_init(&st,44100); render(song,back,LONG,1,&st,false);
      double all=split(song,back,44100*2,LONG),low=99,high=-99; for(int s=2;s<20;s++){double x=split(song,back,s*44100,(s+1)*44100);if(x<low)low=x;if(x>high)high=x;}
      printf("split, %-12s %+.1f dB overall, %+.1f to %+.1f per second\n",name[kind],all,low,high);
      assert(fabs(all)<1.5); assert(low>-3.0&&high<2.5); } }

  /* 4. Surround is still surround: ambience comes back well over the direct sound,
        with its own left and right, later than the front. */
  { double direct,ambient; struct rear_state*s=&st;
    srand(1); for(int i=0;i<N;i++){int x=(int)(6000*rnd());put(in,i,x,x);C[i]=x;}
    double plain=rms(C,N); rear_state_init(s,44100); s->makeup=1; s->makeup_step=0; render(in,out,N,1,s,false); measure("direct",&rl,&rr,&c,&pk); direct=rl/plain;
    srand(1); for(int i=0;i<N;i++)put(in,i,(int)(6000*rnd()),(int)(6000*rnd()));
    rear_state_init(s,44100); s->makeup=1; s->makeup_step=0; render(in,out,N,1,s,false); measure("ambient",&rl,&rr,&c,&pk); ambient=rl/plain;
    printf("ambience over direct in the back: %.1f dB\n",20*log10(ambient/direct)); assert(20*log10(ambient/direct)>5.0); assert(fabs(c)<0.1);
    for(int i=0;i<N-8820;i++){A[i]=gl(out,i+8820);B[i]=gl(in,i+8820-LAG);} double same=corr(A,B,N-8820); printf("ambience against the front: corr %+.2f\n",same); assert(fabs(same)<0.6); }

  /* 4b. You can hear it: even a plain centred song is not simply played twice, and it
         comes back with its own left and right. */
  { srand(6); double v=0; for(int i=0;i<N;i++){v+=0.35*(rnd()-v);int x=(int)(16000*v);put(in,i,x,x);}
    rear_state_init(&st,44100); render(in,out,N,1,&st,false); double la=0,lb=0,lc=0;
    for(int i=0;i<N-8820;i++){ /* above the bass only */ double a=gl(in,i+8820-LAG),b=gl(out,i+8820),c2=gr(out,i+8820); la+=0.08*(a-la);lb+=0.08*(b-lb);lc+=0.08*(c2-lc);A[i]=a-la;B[i]=b-lb;D[i]=c2-lc; }
    double same=corr(A,B,N-8820),sides=corr(B,D,N-8820); printf("centred song: back against front %+.2f, back left against right %+.2f\n",same,sides); assert(fabs(same)<0.3&&fabs(sides)<0.75); }

  /* 5. A hard-panned sound stays on its side of the back. */
  for(int side=0;side<2;side++){ srand(5); for(int i=0;i<N;i++){int x=(int)(6000*rnd());put(in,i,side?0:x,side?x:0);}
    rear_state_init(&st,44100); render(in,out,N,1,&st,false); measure(side?"hard right":"hard left",&rl,&rr,&c,&pk);
    assert(20*log10((side?rr:rl)/((side?rl:rr)+1e-9))>36); }

  /* 6. Full-scale anti-phase never wraps, silence stays silent. */
  rear_state_init(&st,44100); for(int i=0;i<N;i++)put(in,i,(i%100<50)?32767:-32768,(i%100<50)?-32768:32767);
  render(in,out,N,1,&st,false); measure("full-scale anti-phase",&rl,&rr,&c,&pk); assert(pk<=32001&&pk>10000);
  memset(in,0,sizeof in); render(in,out,N,1,&st,false); render(in,out,N,1,&st,false);
  for(int i=0;i<N;i+=99)assert(abs(gl(out,i))<=1&&abs(gr(out,i))<=1); assert(st.spec_re[3]==st.spec_re[3]);

  /* 7. The switch is seamless both ways: no step in a steady tone beyond the tone itself,
        and off is exact again right after the fade. */
  { for(int i=0;i<N;i++){int x=(int)(10000*sin(2*M_PI*500*i/44100.0));put(in,i,x,x);} double slope=10000*2*M_PI*500/44100;
    rear_state_init(&st,44100); int prev=0,worst=0; for(int at=0;at<N;at+=352){ int n=N-at<352?N-at:352; bool off=(at/352/40)%2; render(in+at*4,out+at*4,n,1,&st,off); }
    for(int i=LAG+2;i<N;i++){int d=abs(gl(out,i)-gl(out,i-1));if(d>worst)worst=d;prev=d;} (void)prev;
    printf("switching: largest step %d, the tone's own %.0f\n",worst,slope); assert(worst<slope*1.25);
    rear_state_init(&st,44100); render(in,out,N/2,1,&st,false); render(in+N/2*4,out+N/2*4,N/2,1,&st,true);
    for(int i=N/2+(int)(0.05*44100);i<N;i++)assert(gl(out,i)==gl(in,i-LAG)); }

  /* 8. Packet boundaries change nothing (352-frame packets, as the engine sends). */
  for(int mode=1;mode<3;mode++){ static struct rear_state a,b; static uint8_t w[N*4],p[N*4]; rear_state_init(&a,44100); rear_state_init(&b,44100); srand(4);
    for(int i=0;i<N;i++)put(w,i,(int)(9000*rnd()),(int)(9000*rnd())); memcpy(p,w,sizeof w);
    channel_mix_apply(w,sizeof w,2,16,mode,&a,false);
    for(int off=0;off<N;off+=352){int n=(N-off<352)?N-off:352;channel_mix_apply(p+off*4,n*4,2,16,mode,&b,false);} assert(memcmp(w,p,sizeof w)==0);}

  /* 9. Null state and formats this mix does not know are untouched. */
  rear_state_init(&st,44100); put(in,0,5,-7);
  memcpy(out,in,4); channel_mix_apply(out,4,2,16,1,NULL,false); assert(gl(out,0)==5&&gr(out,0)==-7);
  channel_mix_apply(out,4,2,24,1,&st,false); assert(gl(out,0)==5&&gr(out,0)==-7);
  channel_mix_apply(out,4,1,16,1,&st,false); assert(gl(out,0)==5&&gr(out,0)==-7);
  channel_mix_apply(out,4,2,16,3,&st,false); assert(gl(out,0)==5&&gr(out,0)==-7);

  /* 10. The front is the recording, sample for sample, for anything not mixed behind:
         mono, wide, panned, and a video with a few opposed bands. */
  for(int kind=0;kind<4;kind++){ double l=0,r=0; srand(2); for(int i=0;i<N;i++){ l+=0.08*(18000*rnd()-l); r+=0.08*(18000*rnd()-r);
      double odd=kind==3?700*sin(2*M_PI*5000*i/44100.0):0; put(in,i,(int)(l+odd),(int)((kind==0?l:kind==1?r:kind==2?0.63*l:l)-odd)); }
    rear_state_init(&st,44100); render(in,out,N,2,&st,false); for(int i=LAG;i<N;i++)assert(gl(out,i)==gl(in,i-LAG)&&gr(out,i)==gr(in,i-LAG)); }
  srand(1); for(int i=0;i<N;i++){int x=(int)(6000*rnd());put(in,i,x,-x);C[i]=x;}
  rear_state_init(&st,44100); render(in,out,N,2,&st,false); measure("front, opposite phase",&rl,&rr,&c,&pk);
  printf("front keeps %.1f dB of a sound steered behind\n",20*log10(rl/rms(C,N))); assert(20*log10(rl/rms(C,N))<-12);
  (void)ahead; (void)D;

  /* Preserve the exact centre even when phase-opposed effects share its bins. */
  srand(7);
  for (int i = 0; i < N; i++) {
    int voice = (int)(8000 * rnd());
    int effect = (int)(15000 * rnd());
    put(in, i, voice + effect, voice - effect);
  }
  rear_state_init(&st, 44100);
  memcpy(out, in, sizeof out);
  channel_mix_apply(out, sizeof out, 2, 16, 2, &st, false);
  for (int i = 8820; i < N; i++) {
    int at = i - REAR_FFT_FRAMES;
    assert(abs(gl(out, i) + gr(out, i) - gl(in, at) - gr(in, at)) <= 1);
  }

  /* Near-full-scale centre runs without the old soft-knee distortion. */
  for (int i = 0; i < N; i++) {
    int sample = (int)(32767 * sin(2 * M_PI * 1200 * i / 44100.0));
    put(in, i, sample, sample);
  }
  rear_state_init(&st, 44100);
  memcpy(out, in, sizeof out);
  channel_mix_apply(out, sizeof out, 2, 16, 2, &st, false);
  for (int i = 8820; i < N; i++) {
    assert(gl(out, i) == gl(in, i - REAR_FFT_FRAMES));
    assert(gr(out, i) == gr(in, i - REAR_FFT_FRAMES));
  }
  /* a matrix-encoded sound: all the way round, the loudest corner follows the sound. Each position is
     encoded the way matrix surround is: side is balance, ahead or behind is phase. */
  { static const struct { const char*name; double deg; int corner; } at[]={{"front right",45,1},{"back right",135,3},{"back left",225,2},{"front left",315,0}};
    enum {M=44100}; static double xi[M],xq[M]; srand(9);
    { double a[4]={0.6923878,0.9360654322959,0.9882295226860,0.9987488452737},b[4]={0.4021921162426,0.8561710882420,0.9722909545651,0.9952884791278},sa[4][4]={{0}},sb[4][4]={{0}},pq=0;
      for(int i=0;i<M;i++){double n=rnd(),x=n; for(int k=0;k<4;k++){double y=a[k]*a[k]*(x+sa[k][3])-sa[k][1]; sa[k][1]=sa[k][0];sa[k][0]=x;sa[k][3]=sa[k][2];sa[k][2]=y;x=y;} xi[i]=x; xq[i]=pq; x=n; for(int k=0;k<4;k++){double y=b[k]*b[k]*(x+sb[k][3])-sb[k][1]; sb[k][1]=sb[k][0];sb[k][0]=x;sb[k][3]=sb[k][2];sb[k][2]=y;x=y;} pq=x; } }
    for(int p=0;p<4;p++){ double th=at[p].deg*M_PI/180,side=sin(th),ahead=cos(th),bal=(side+1)*M_PI/4,ph=(1-ahead)*M_PI/2;
      static uint8_t fin[M*4],fo[M*4],ro[M*4]; for(int i=0;i<M;i++) put(fin,i,(int)(6000*cos(bal)*xi[i]*sqrt(2)),(int)(6000*sin(bal)*(cos(ph)*xi[i]+sin(ph)*xq[i])*sqrt(2)));
      memcpy(fo,fin,sizeof fo); memcpy(ro,fin,sizeof ro); rear_state_init(&st,44100); channel_mix_apply(fo,sizeof fo,2,16,2,&st,false); rear_state_init(&st,44100); channel_mix_apply(ro,sizeof ro,2,16,1,&st,false);
      double e[4]={0,0,0,0}; for(int i=8820;i<M;i++){ double v[4]={gl(fo,i),gr(fo,i),gl(ro,i),gr(ro,i)}; for(int k=0;k<4;k++)e[k]+=v[k]*v[k]; }
      int best=0; for(int k=1;k<4;k++) if(e[k]>e[best])best=k;
      printf("%-12s FL %5.1f FR %5.1f BL %5.1f BR %5.1f dB -> loudest %d\n",at[p].name,10*log10(e[0]+1)-80,10*log10(e[1]+1)-80,10*log10(e[2]+1)-80,10*log10(e[3]+1)-80,best);
      assert(best==at[p].corner);
      /* front and back must differ enough to hear the sound move, not just win by a hair */
      int across=at[p].corner^2; printf("  %.1f dB over the same side of the other pair\n",10*log10((e[at[p].corner]+1)/(e[across]+1))); assert(10*log10((e[at[p].corner]+1)/(e[across]+1))>3.0); } }
  /* 12. the speaker test circle: constant loudness, no steps, opposite speakers silent,
     and not one sample touched when it is off */
  { enum {R=44100*CIRCLE_SECONDS}; static uint8_t f[R*4],b[R*4]; struct circle_state cf={0},cb={0}; const int P=8000;
    for(int i=0;i<R;i++){put(f,i,P,P);put(b,i,P,P);}
    for(int i=0;i+352<=R;i+=352){circle_apply(f+i*4,352*4,2,16,44100,2,&cf,true);circle_apply(b+i*4,352*4,2,16,44100,1,&cb,true);}
    int jump=0; double lo=9,hi=0;
    for(int i=4410;i<R-352;i++){ double g[4]={gl(f,i)/(double)P,gr(f,i)/(double)P,gl(b,i)/(double)P,gr(b,i)/(double)P},p=0; for(int k=0;k<4;k++)p+=g[k]*g[k];
      if(p<lo)lo=p; if(p>hi)hi=p;
      int d[4]={gl(f,i)-gl(f,i-1),gr(f,i)-gr(f,i-1),gl(b,i)-gl(b,i-1),gr(b,i)-gr(b,i-1)}; for(int k=0;k<4;k++)if(abs(d[k])>jump)jump=abs(d[k]); }
    printf("circle: loudness %.4f to %.4f, largest step %d of %d\n",lo,hi,jump,P); assert(lo>0.998&&hi<1.002&&jump<=2);
    int q=R/4; /* right, behind, left */
    assert(abs(gl(f,q))<=1&&abs(gl(b,q))<=1&&gr(f,q)>5600&&gr(b,q)>5600);
    assert(abs(gl(f,2*q))<=1&&abs(gr(f,2*q))<=1&&gl(b,2*q)>5600&&gr(b,2*q)>5600);
    assert(abs(gr(f,3*q))<=1&&abs(gr(b,3*q))<=1&&gl(f,3*q)>5600&&gl(b,3*q)>5600);
    struct circle_state off={0}; for(int i=0;i<N;i++)put(in,i,(i*7919)%60000-30000,(i*4099)%60000-30000); memcpy(out,in,sizeof out);
    circle_apply(out,sizeof out,2,16,44100,2,&off,false); assert(!memcmp(in,out,sizeof out));
    off.blend=1; circle_apply(out,sizeof out,2,16,44100,2,&off,false); assert(off.blend==0&&!memcmp(in+4410*4,out+4410*4,sizeof out-4410*4));
    struct circle_state lost={0}; for(int s=0;s<24;s+=2){memcpy(out,in,sizeof out);circle_apply(out,sizeof out,2,16,44100,2,&lost,true);} assert(!memcmp(in,out,sizeof out));
    memcpy(out,in,sizeof out); off.blend=0; circle_apply(out,sizeof out,2,16,44100,0,&off,true); assert(!memcmp(in,out,sizeof out)); }
  /* 11. other sample rates stay in bounds */
  rear_state_init(&st,192000); assert(st.delay<REAR_HISTORY_FRAMES&&st.allpass_len[1][1]<REAR_ALLPASS_FRAMES);
  rear_state_init(&st,0); assert(st.allpass_len[0][0]>=1);
  printf("rear surround: all checks passed\n");
  return 0;
}
