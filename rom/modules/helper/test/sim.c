// sim.c: a C64 or VIC-20 and a 1541, two 6502s that see each other's changes of the bus on the right cycle, and a disk of bits.  For ctypes, sim.py.
// Not simulated: the VIC-II, the edges of the lines, wobble of the disk's speed.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
typedef uint8_t u8; typedef uint16_t u16;
enum {IMP,ACC,IMM,ZP,ZPX,ZPY,ABS,ABX,ABY,IZX,IZY,IND,REL};
static u8 mode[256], cyc[256]; static char nm[256][4]; static int nmi[256];
static const char *T="ADC 69I2 65Z3 75X4 6DA4 7DB4 79C4 61J6 71K5|AND 29I2 25Z3 35X4 2DA4 3DB4 39C4 21J6 31K5|ASL 0AR2 06Z5 16X6 0EA6 1EB7|BCC 90L2|BCS B0L2|BEQ F0L2|BIT 24Z3 2CA4|BMI 30L2|BNE D0L2|BPL 10L2|BVC 50L2|BVS 70L2|CLC 18M2|CLD D8M2|CLI 58M2|CLV B8M2|CMP C9I2 C5Z3 D5X4 CDA4 DDB4 D9C4 C1J6 D1K5|CPX E0I2 E4Z3 ECA4|CPY C0I2 C4Z3 CCA4|DEC C6Z5 D6X6 CEA6 DEB7|DEX CAM2|DEY 88M2|EOR 49I2 45Z3 55X4 4DA4 5DB4 59C4 41J6 51K5|INC E6Z5 F6X6 EEA6 FEB7|INX E8M2|INY C8M2|JMP 4CA3 6CN5|JSR 20A6|LDA A9I2 A5Z3 B5X4 ADA4 BDB4 B9C4 A1J6 B1K5|LDX A2I2 A6Z3 B6Y4 AEA4 BEC4|LDY A0I2 A4Z3 B4X4 ACA4 BCB4|LSR 4AR2 46Z5 56X6 4EA6 5EB7|NOP EAM2|ORA 09I2 05Z3 15X4 0DA4 1DB4 19C4 01J6 11K5|PHA 48M3|PHP 08M3|PLA 68M4|PLP 28M4|ROL 2AR2 26Z5 36X6 2EA6 3EB7|ROR 6AR2 66Z5 76X6 6EA6 7EB7|RTS 60M6|RTI 40M6|SBC E9I2 E5Z3 F5X4 EDA4 FDB4 F9C4 E1J6 F1K5|SEC 38M2|SED F8M2|SEI 78M2|STA 85Z3 95X4 8DA4 9DB5 99C5 81J6 91K6|STX 86Z3 96Y4 8EA4|STY 84Z3 94X4 8CA4|TAX AAM2|TAY A8M2|TSX BAM2|TXA 8AM2|TXS 9AM2|TYA 98M2|";
enum {ADC,AND,ASL,BCC,BCS,BEQ,BIT,BMI,BNE,BPL,BVC,BVS,CLC,CLD,CLI,CLV,CMP,CPX,CPY,DEC_,DEX,DEY,EOR,INC,INX,INY,JMP,JSR,LDA,LDX,LDY,LSR,NOP,ORA,PHA,PHP,PLA,PLP,ROL,ROR,RTS,RTI,SBC,SEC,SED,SEI,STA,STX,STY,TAX,TAY,TSX,TXA,TXS,TYA};
static void init(void){static int d; if(d)return; d=1; memset(nmi,-1,sizeof nmi); const char*p=T; int k=0; while(*p){char n[4]={p[0],p[1],p[2],0}; p+=3; while(*p==' '){p++; int o=strtol((char[]){p[0],p[1],0},0,16); const char*mm="MRIZXYABCJKNL"; mode[o]=strchr(mm,p[2])-mm; cyc[o]=p[3]-'0'; nmi[o]=k; strcpy(nm[o],n); p+=4;} p++; k++;}}
typedef struct {u8 a,x,y,sp,c,z,n,v,i,d; u16 pc; double t,per; u8 m[65536]; int id; long steps;} cpu;
static cpu H, D;                                 // the computer and the drive
static int vic; static u8 hout, outa, dctl; static double now_;
// the bus: 1 is pulled
static int hatn,hclk,hdat, dorb,dddr=0; static u8 v1ier,v1ifr,v1pcr;
static u8 v2orb,v2ddrb,v2ddra,v2pcr,v2acr,v2ier,v2ifr,v2ll,v2lh; static double t1zero; static double a1zero; static u8 a1l=255,a1h=255; static int a1on;
static int extclk,extdat,extatn;
static int dclk(void){return dorb>>3&1;} static int is81; static int ddat(void){if(is81) return (dorb>>1&1)|((hatn|extatn)==(dorb>>4&1)); return (dorb>>1&1)|((hatn|extatn)!=((dorb>>4&1)));}   // ATN pulled with ATNA 0 pulls DATA, and the other way round
static int off;                                  // 1: the drive is switched off.  2: it hangs, and its lines stay
static int lclk(void){return hclk|extclk|(off!=1&&dclk());} static int ldat(void){return hdat|extdat|(off!=1&&ddat());} static int latn(void){return hatn|extatn;}
static u8 joy=0x7C, bank=0;
// disk
typedef struct {u8*b; float*l; int n,cap,zone;} trk;   // a bit in each b, and how long it is on the disk, in us at 300 rpm
 static trk TR[90]; static int ht=36; static int pos; static double nextbit; static int ones,bitn,sync_; static unsigned sh; static u8 latch; static int wp=1; static unsigned rnd=1;
static int hmin=99,hmax,knocks,jumps,nstep,wrote,bad01,gates; static double motor_on,motor_total; 
static int noise(void){rnd=rnd*1103515245u+12345u; return rnd>>16&1;}
static const double CELL[4]={4.0,3.75,3.5,3.25};
static u8 lastorb; static double dspeed=1,settle,moved=-1e9,wob,wobus=2e5;   // the disk's speed, how long the head reads noise after a half step, and a change of the speed over a turn
void sim_disk(double speed,double settle_,double wobble){dspeed=speed; settle=settle_; wob=wobble;}
// Writing.  The write clock isn't the disk's: on a drive that is 3% fast a written cell is 3% longer on the disk
static int wgo,wn,wbad; static double wgate=8,wlen,wfirst,gap0; static u8 ora_,wsh; static int wnoise=4; static u8*wb; static float*wl; enum{WMAX=400000};
void sim_write(double gate,int noise_){wgate=gate; wnoise=noise_;}
static double ds(void){return dspeed*(1+wob*sin(nextbit/wobus*6.283185307));}
static void w_open(double t){ gates++;                     // the head is in cell pos, which ends at nextbit.  What is written starts there after the gate's delay
    trk*k=&TR[ht]; if(!wb){wb=malloc(WMAX);wl=malloc(WMAX*sizeof(float));}
    if(!wp||!(v2orb&4)||off) return; if(!k->n||nextbit<moved+settle||t<motor_on+3e5&&motor_on>0) wbad++; if(!k->n) return;
    wgo=1; wn=0; wsh=ora_; gap0=(nextbit-t)*ds(); u8*b=malloc(k->n); float*l=malloc(k->n*sizeof(float));  // cell pos to index 0
    for(int i=0;i<k->n;i++){int q=(pos+i)%k->n; b[i]=k->b[q]; l[i]=k->l[q];} memcpy(k->b,b,k->n); memcpy(k->l,l,k->n*sizeof(float)); free(b); free(l); pos=0; wfirst=k->l[0]-gap0; if(wfirst<0)wfirst=0; wlen=0; if(k->zone!=(v2orb>>5&3)) wbad++;
    wb[wn]=noise(); wl[wn++]=gap0; wlen=gap0;
}
static int lshare=100; static unsigned lrnd=1; void sim_share(int percent,unsigned seed){lshare=percent;lrnd=seed;}   // how many of the writes
static int lfirst,lstep,lcount; void sim_lose(int first,int step,int count){lfirst=first;lstep=step;lcount=count;}   // of each write, count 1s become 0, the first one from cell first on and the others step cells apart
static void w_close(double t){                    // what was written until t goes in the place of the cells there
    trk*k=&TR[ht]; if(!wgo) return; wgo=0; lrnd=lrnd*1103515245u+12345u; for(int i=lfirst,k=0;k<lcount&&(int)((lrnd>>16)%100)<lshare;i++){if(i+(lcount-1)*lstep>=wn)break; int all=1; for(int q=0;q<lcount;q++)all&=wb[i+q*lstep]; if(all){for(;k<lcount;k++)wb[i+k*lstep]=0;}} double rest=(nextbit-t)*ds(); if(wn){double c=wl[wn-1]; if(rest<c){wl[wn-1]-=rest; wlen-=rest;}}
    double g=wgate*dspeed, a=wfirst+g, e=wfirst+wlen; int i=0; double at=0; int s0=0; if(e<=a){pos=0; nextbit=t+0.01; return;}
    u8*b=malloc(k->n+wn+16); float*l=malloc((k->n+wn+16)*sizeof(float)); int n=0; double total=0; for(int q=0;q<k->n;q++)total+=k->l[q];
    if(e-a<total){ for(i=0;i<k->n&&at+k->l[i]<=a;i++){b[n]=k->b[i];l[n++]=k->l[i];at+=k->l[i];} if(a-at>.1){b[n]=k->b[i];l[n++]=a-at;} s0=n; }
    double w=wfirst; int first=1, w0=0; if(e-a>=total){double x=wlen; while(w0<wn&&x>total) x-=wl[w0++];}
    for(int q=w0;q<wn;q++){double c=wl[q]; if(w+c<=a){w+=c;continue;} if(w<a){c-=a-w;w=a;} if(c>.05){b[n]=wb[q];l[n++]=c;} w+=c;}
    for(int q=0;q<wnoise&&s0+q<n;q++) b[s0+q]=noise();
    int here=n;
    if(e-a<total){ while(i<k->n&&at+k->l[i]<=e){at+=k->l[i];i++;} if(i<k->n){double c=at+k->l[i]-e; if(c>1){b[n]=k->b[i];l[n++]=c;} else if(n)l[n-1]+=c; i++;} for(int q=0;i<k->n;i++,q++){b[n]=q<wnoise?noise():k->b[i];l[n++]=k->l[i];} }
    if(n+16>k->cap){k->cap=n+2000;k->b=realloc(k->b,k->cap);k->l=realloc(k->l,k->cap*sizeof(float));} memcpy(k->b,b,n);memcpy(k->l,l,n*sizeof(float));k->n=n; free(b);free(l); pos=here%n; nextbit=t+k->l[pos]/ds(); sync_=0; sh=0;
}
static void disk_to(double t){                    // the bits up to t, in us
    if(!(v2orb&4)||off){if(wgo)w_close(nextbit<t?nextbit:t); nextbit=t; return;}
    while(nextbit<=t){
        trk*k=&TR[ht]; int z=v2orb>>5&3; int bit; double cell=CELL[z];
        if(wgo){ if(++bitn>=8){bitn=0; wsh=ora_; if((v2pcr&0x0E)==0x0E) D.v=1;} else wsh<<=1; if(wn<WMAX-1){wb[wn]=wsh>>7;wl[wn++]=cell*ds();wlen+=cell*ds();} nextbit+=cell; sync_=0; continue; }
        if(!k->n||nextbit<moved+settle) {bit=noise(); if(k->n)pos=(pos+1)%k->n;} else {pos=(pos+1)%k->n; bit=k->b[pos]; if(k->zone!=z) bit&=noise(); cell=k->zone!=z?cell:k->l[pos];}
        nextbit+=cell/ds(); sh=(sh<<1|bit)&0x3FF;
        if(sh==0x3FF){sync_=1;bitn=0;} else {sync_=0; if(++bitn==8){bitn=0; latch=sh&255; if((v2pcr&0x0E)==0x0E) {D.v=1;}}}
    }
}
static int gate(void){return (v2pcr&0xE0)==0xC0&&v2ddra==0xFF;}
static int t1(double t){double e=t-t1zero; int l=v2ll|v2lh<<8; (void)l; return (int)(-e)&0xFFFF;}
static void t1_run(void){ while(D.t>=t1zero+1){v2ifr|=0x40; int l=v2ll|v2lh<<8; t1zero+=l+2;} }
static int dirq(void){t1_run(); return (v1ifr&v1ier&0x7F)||(v2ifr&v2ier&0x7F);}
static void a1(double t){ if(a1on&&t>=a1zero+1){a1on=0; v1ifr|=0x40;} }
// A 1581: its processor and lines, and its DOS's routines as far as helper1581 uses them.  The ROM is stubs that write to $7F00 on.  img81 is the disk,
// and bad81 the DOS's number for the error of each sector of 512 bytes
static u8*img81; static u8 bad81[1600], spoil81[1600]; static int out81,res81,jobs81,cmd81,n81,len81,sec81,hdr81; static double due81; static u8 buf81[520]; static int lastjob81;
// The head's track and the side are the drive's own.  fail81: the next job's first header fails (1), or the one after its step (2), before it has set the side, and 16 for each job after it that does too.  stick81: as in VICE, a
// protected disk's bit stays in the status of a header's read after a step, until a sector is read.  pre81 counts writes with the precompensation of the other half of the disk
static int head81,side81,fail81,stick81,bit81,pre81;
static void copy81(void); static int phys(int t,int side,int s){return (t*2+side)*10+s;}
static void copy81(void){int p=D.m[0x1F1]; if(p<0x20) memcpy(D.m+p*256,D.m+0xC00+D.m[0x0C]%20*256,256);}   // the DOS's job ends with a copy of its sector to the job's buffer
static int lost81(int r,double us){res81=r;D.m[0x95]=0x80;D.m[0x87]=0;D.t+=us;return 1;}
static int first81(int t){ if(fail81%16==1){fail81=fail81>16?fail81-16:0;return lost81(2,1e6);} if(bit81) return lost81(8,2e4); if(head81!=t){head81=t;D.t+=2e4;if(stick81&&!wp)bit81=1;} if(fail81%16==2){fail81=fail81>16?fail81-16:0;return lost81(2,1e6);} if(bit81) return lost81(8,2e4); D.m[0x6001]=t; return 0; }
static void job81(u8 a){ int t=D.m[0x0B]-1,s=D.m[0x0C]>=20; jobs81++; lastjob81=a; if(a==0x80&&D.m[0x87]&0x80){if(D.m[0x95]>=80){res81=2;return;} if(D.m[0x95]<80)memcpy(img81+phys(D.m[0x95],D.m[0x97]&1,0)*512,D.m+0xC00,5120); D.m[0x87]=0;}   /* any job writes the cache first if $87 says so */ out81=0; res81=0; if(a==0x80){ if(D.m[0x95]==t&&D.m[0x97]==s){D.t+=2300;copy81();return;} if(first81(t))return; side81=s; D.t+=274000; for(int i=0;i<10;i++)if(bad81[phys(t,s,i)]){res81=bad81[phys(t,s,i)];D.m[0x95]=0x80;D.m[0x87]=0;return;} memcpy(D.m+0xC00,img81+phys(t,s,0)*512,5120); D.m[0x95]=t; D.m[0x97]=s; copy81(); }
    else { if(first81(t))return; side81=s; D.m[0x1E0]=D.m[0x1E0]&~2|(t>=44?2:0); if(!wp){res81=8;D.m[0x95]=0x80;return;} if(!(D.m[0x87]&0x80)||D.m[0x95]!=t||D.m[0x97]!=s){res81=0x7E;return;} D.t+=515000; for(int i=0;i<10;i++){int p=phys(t,s,i); if(bad81[p]==2||spoil81[p]){if(D.m[0x8D]&0x80)res81=7; if(spoil81[p])spoil81[p]--; else continue; memset(img81+p*512,0x55,512); continue;} memcpy(img81+p*512,D.m+0xC00+i*512,512); bad81[p]=0;} D.m[0x87]=0; if(res81)D.m[0x95]=0x80; } }
static void command81(u8 c){ cmd81=c&0xF0; n81=0; due81=D.t+((cmd81==0x80||cmd81==0xA0)?19000:20000); int t=head81,p=phys(t,side81,D.m[0x6002]-1); res81=0; sec81=p; len81=512;
    if(cmd81==0xC0){ int q=(t*2+side81)*10; len81=0; for(int i=0;i<10;i++){int k=q+(hdr81=(hdr81+1)%10); if(bad81[k]!=2){buf81[0]=t;buf81[1]=0;buf81[2]=k%10+1;buf81[3]=2;buf81[4]=1;len81=5;break;}} if(!len81)res81=2; else if(bit81)res81=8; return; }
    bit81=0; if(D.m[0x6001]!=t){res81=2;len81=0;due81+=8e5;return;} if(cmd81==0xA0&&(c>>1&1)!=(t>=44))pre81++;
    if(bad81[p]==2){res81=2;len81=0;due81+=8e5;return;} if(cmd81==0x80){memcpy(buf81,img81+p*512,512); res81=bad81[p];} }
static u8 st81(double t){ int k=(int)((t-due81)/32); if(t<due81)return 1; if(n81>=len81){ if(cmd81==0xA0&&len81){len81=0;if(!wp){res81=8;return 0;}memcpy(img81+sec81*512,buf81,512);bad81[sec81]=0; if(spoil81[sec81]){spoil81[sec81]--;img81[sec81*512+9]^=4;}} return 0;} return k>=n81?3:1; }
static u8 status81(double t){ u8 v=st81(t); return v&1?v:v|(res81==5?8:res81==2?16:res81==8?64:res81==9?4:0); }   // 9: a byte was lost
static u8 rd81(u16 a,double t){ if(a<0x2000||a>=0x8000) return D.m[a]; if(a==0x4000) return (out81?0:0x80)|side81; if(a==0x4001) return (dorb&0x1A)|(ldat()?1:0)|(lclk()?4:0)|(latn()?0x80:0)|(wp?0x40:0); if(a==0x6000) return status81(t); if(a==0x6003) return buf81[n81++]; if(a==0x7F01) return res81; return 0xFF; }
static void wr81(u16 a,u8 v,double t){ if(a<0x2000){D.m[a]=v;return;} if(a==0x4001)dorb=v; else if(a==0x4000)side81=v&1; else if(a==0x7F00)job81(v); else if(a==0x6000)command81(v); else if(a==0x6003)buf81[n81++]=v; else if(a==0x6001||a==0x6002)D.m[a]=v; }
void sim_81(u8*img){is81=1;img81=img;D.m[0x1F1]=3;dorb=0x10;memset(bad81,0,sizeof bad81);memset(spoil81,0,sizeof spoil81);out81=jobs81=hdr81=0;head81=39;side81=0;fail81=stick81=bit81=pre81=0;} void sim_fail81(int how){fail81=how;} void sim_stick81(int on){stick81=on;} int sim_pre81(void){return pre81;} int sim_failed81(void){return !fail81;} u8*sim_bad81(int w){return w?spoil81:bad81;} void sim_out81(void){out81=1;D.m[0x25]=1;D.m[0x95]=0x80;D.m[0x87]=0;} int sim_jobs81(void){return jobs81;}
static u8 drd(u16 a,double t){
    if(is81) return rd81(a,t);
    if(a>=0xC000) return D.m[a]; if(a<0x800) return D.m[a];
    if(a>=0x1800&&a<0x1C00){switch(a&15){case 0:{u8 v=(dorb&0x1A)|(ldat()?1:0)|(lclk()?4:0)|(latn()?0x80:0); return v;} case 1:v1ifr&=~2; return 0xFF; case 4: a1(t); v1ifr&=~0x40; return (int)(a1zero-t)&255; case 5: return ((int)(a1zero-t)&0xFFFF)>>8; case 6: return a1l; case 7: return a1h; case 12:return v1pcr; case 13:a1(t); return v1ifr|((v1ifr&v1ier)?0x80:0); case 14:return v1ier|0x80;} return 0;}
    if(a>=0x1C00&&a<0x2000){disk_to(t); switch(a&15){case 0: return (v2orb&0x6F)|(wp?0x10:0)&0x10|(sync_?0:0x80)&0x80; case 1: v2ifr&=~2; return latch; case 4:{u8 v=t1(t)&255; v2ifr&=~0x40; return v;} case 5:return t1(t)>>8; case 6:return v2ll; case 7:return v2lh; case 11:return v2acr; case 12:return v2pcr; case 13:return v2ifr|((v2ifr&v2ier)?0x80:0); case 14:return v2ier|0x80;} return 0;}
    return 0xFF;
}
static void dwr(u16 a,u8 v,double t){
    if(is81){wr81(a,v,t);return;}
    if(a<0x800){D.m[a]=v;return;}
    if(a>=0x1800&&a<0x1C00){switch(a&15){case 0:dorb=v;break; case 1:v1ifr&=~2;break; case 4: case 6: a1l=v; break; case 5: a1h=v; v1ifr&=~0x40; a1on=1; a1zero=t+1+(a1l|v<<8); break; case 7: a1h=v; break; case 12:v1pcr=v;break; case 13:v1ifr&=~v;break; case 14:if(v&0x80)v1ier|=v&0x7F;else v1ier&=~v;break;} return;}
    if(a>=0x1C00&&a<0x2000){disk_to(t); switch(a&15){
        case 0:{int s=((v&3)-(ht+2))&3; lastorb=v;   /* the phase against the one that holds the head where it is, track 18 at 2.  Two apart doesn't move it, and the next step can go the wrong way */ if(s==1||s==3){int n=ht+(s==1?1:-1); nstep++; if(wgo){wbad++; w_close(t);} moved=t; if(n<2){knocks++; n=2;} if(n>84)n=84; if(TR[ht].n&&TR[n].n) pos=(int)((double)pos/TR[ht].n*TR[n].n); ht=n; if(ht<hmin)hmin=ht; if(ht>hmax)hmax=ht;} if(s==2)jumps++;   /* the DOS does this at a reset */
            if((v&4)&&!(v2orb&4))motor_on=t; if(!(v&4)&&(v2orb&4))motor_total=t; v2orb=v; break;}
        case 1:case 15:ora_=v; v2ifr&=~2; break; case 3:{int g=gate(); v2ddra=v; if(v)wrote++; if(gate()&&!g)w_open(t); if(!gate()&&g)w_close(t); break;} case 4:case 6:v2ll=v;break; case 5:v2lh=v; v2ifr&=~0x40; t1zero=t+1+(v2ll|v<<8); break; case 7:v2lh=v;v2ifr&=~0x40;break; case 11:v2acr=v;break; case 12:{int g=gate(); v2pcr=v; if((v&0xE0)==0xC0)wrote++; if(gate()&&!g)w_open(t); if(!gate()&&g)w_close(t); break;} case 13:v2ifr&=~v;break; case 14:if(v&0x80)v2ier|=v&0x7F;else v2ier&=~v;break;} return;}
}
static void atn_edge(int was){ if(!was&&latn()){ if(v1pcr&1) v1ifr|=2; } }
static int hport(u16 a){ return vic? a==0x911F||a==0x912C : a==0xDD00; }
static int palv; static int line_(void){int c=palv?63:65,l=palv?312:263; return (long)(H.t/H.per/c)%l;}
static u8 hrd(u16 a){
    if(!vic&&a==0xD012) return line_()&255; if(!vic&&a==0xD011) return (H.m[a]&0x7F)|(line_()>>8)<<7;
    if(vic){ if(a==0x911F) return joy&0x7C|(lclk()?0:1)|(ldat()?0:2)|(hatn?0x80:0); if(a==0x912C) return hout; }
    else { if(a==0xDD00) return hout&0x3F|(lclk()?0:0x40)|(ldat()?0:0x80);}
    if(!vic&&a>=0xA000&&a<0xC000&&(H.m[1]&2)) {bad01++; return 0xFF;}
    return H.m[a];
}
static void hwr(u16 a,u8 v){
    int w=latn();
    if(vic){ if(a==0x911F){hatn=v>>7;} if(a==0x912C){hout=v; hclk=v>>1&1; hdat=v>>5&1;} }
    else if(a==0xDD00){hout=v; hatn=v>>3&1; hclk=v>>4&1; hdat=v>>5&1;}
    else if(a>=0xA000&&a<0xC000&&(H.m[1]&2)) bad01++;
    atn_edge(w); H.m[a]=v;
}
static int isport(cpu*c,u16 a);
// one wrong bit: fm has 1 at the address of an instruction that reads the lines, and 2 where A is changed before it.  The one with the number ftarget goes wrong
static u8 fm[2][65536]; static int fcount,ftarget=-1,fstop=-1,fx,fpend;
static u8 rd(cpu*c,u16 a,double t){u8 v=c==&D?drd(a,t):hrd(a); if(fpend&&isport(c,a)){v^=fpend;fpend=0;} return v;} static void wr(cpu*c,u16 a,u8 v,double t){if(c==&D)dwr(a,v,t);else hwr(a,v);}
static u16 ea(cpu*c,u8 o,int*cross){u16 p=c->pc+1; u8 l=c->m[p],h=c->m[(u16)(p+1)]; *cross=0; u16 b,e;
    switch(mode[o]){case ZP:return l; case ZPX:return (u8)(l+c->x); case ZPY:return (u8)(l+c->y); case ABS:return l|h<<8; case ABX:b=l|h<<8;e=b+c->x;*cross=(b^e)>>8!=0;return e; case ABY:b=l|h<<8;e=b+c->y;*cross=(b^e)>>8!=0;return e;
    case IZX:l+=c->x;return c->m[l]|c->m[(u8)(l+1)]<<8; case IZY:b=c->m[l]|c->m[(u8)(l+1)]<<8;e=b+c->y;*cross=(b^e)>>8!=0;return e; case IND:b=l|h<<8;return c->m[b]|c->m[(b&0xFF00)|((b+1)&255)]<<8;} return p;}
static int isport(cpu*c,u16 a){return c==&D? (is81?a==0x4001:a>=0x1800&&a<0x1C00) : hport(a);}
static char err[300]; static int trap;
// when the next instruction reaches the bus, or when it ends
static double when(cpu*c,int*port){u8 o=c->m[c->pc]; int x; *port=0; if(nmi[o]<0){return c->t;} int m=mode[o]; if(m<ZP||m>IZY||nmi[o]==JMP||nmi[o]==JSR) return c->t; u16 a=ea(c,o,&x); if(!isport(c,a)) return c->t; *port=1; int n=cyc[o]+((x&&(m==ABX||m==ABY||m==IZY)&&nmi[o]!=STA)?1:0); return c->t+(n-1)*c->per;}
#define NZ(v) (c->z=(u8)(v)==0,c->n=(u8)(v)>>7)
static u8 tm[2][65536]; static int tn; static double tt[100000]; static int tv[100000]; u8*sim_tm(int d){return tm[d];} int sim_tn(void){return tn;} void sim_tclear(void){tn=0;} double sim_tt(int i){return tt[i];} int sim_tv(int i){return tv[i];}
static void step(cpu*c){
    if(tm[c==&D][c->pc]&&tn<100000){tt[tn]=c->t;tv[tn++]=(c==&D)<<24|c->pc<<8|c->a;}
    {int f=fm[c==&D][c->pc]; if(f&&++fcount==ftarget){if(f==2)c->a^=fx;else fpend=fx;}}
    u16 pc=c->pc; u8 o=c->m[pc]; int k=nmi[o],m=mode[o],x=0; c->steps++;
    if(k<0){snprintf(err,sizeof err,"%s: bad opcode %02X at %04X",c==&D?"drive":"computer",o,pc);return;}
    static const u8 len[]={1,1,2,2,2,2,3,3,3,2,2,3,2}; u16 e=m>IMM&&m!=REL?ea(c,o,&x):pc+1; int n=cyc[o]; if(x&&(m==ABX||m==ABY||m==IZY)&&k!=STA&&n<6) n++;
    double ta=c->t+(n-1)*c->per; c->pc=pc+len[m]; u8 v; int r;
#define RD() (m==IMM?c->m[pc+1]:rd(c,e,ta))
    switch(k){
    case LDA:c->a=RD();NZ(c->a);break; case LDX:c->x=RD();NZ(c->x);break; case LDY:c->y=RD();NZ(c->y);break;
    case STA:wr(c,e,c->a,ta);break; case STX:wr(c,e,c->x,ta);break; case STY:wr(c,e,c->y,ta);break;
    case AND:c->a&=RD();NZ(c->a);break; case ORA:c->a|=RD();NZ(c->a);break; case EOR:c->a^=RD();NZ(c->a);break;
    case ADC:v=RD();if(c->d){int l=(c->a&15)+(v&15)+c->c,h=(c->a>>4)+(v>>4);if(l>9){l+=6;h++;}if(h>9)h+=6;c->c=h>15;c->a=(h<<4|l&15);NZ(c->a);break;}r=c->a+v+c->c;c->v=(~(c->a^v)&(c->a^r))>>7&1;c->c=r>>8;c->a=r;NZ(c->a);break;
    case SBC:v=~RD();if(c->d){v=~v;int l=(c->a&15)-(v&15)-!c->c,h=(c->a>>4)-(v>>4);if(l<0){l-=6;h--;}c->c=h>=0;if(h<0)h-=6;c->a=(h<<4|l&15);NZ(c->a);break;}r=c->a+v+c->c;c->v=(~(c->a^v)&(c->a^r))>>7&1;c->c=r>>8;c->a=r;NZ(c->a);break;
    case CMP:v=RD();r=c->a-v;c->c=r>=0;NZ(r);break; case CPX:v=RD();r=c->x-v;c->c=r>=0;NZ(r);break; case CPY:v=RD();r=c->y-v;c->c=r>=0;NZ(r);break;
    case BIT:v=RD();c->z=!(v&c->a);c->n=v>>7;c->v=v>>6&1;break;
    case ASL:if(m==ACC){c->c=c->a>>7;c->a<<=1;NZ(c->a);}else{v=rd(c,e,ta);c->c=v>>7;v<<=1;wr(c,e,v,ta);NZ(v);}break;
    case LSR:if(m==ACC){c->c=c->a&1;c->a>>=1;NZ(c->a);}else{v=rd(c,e,ta);c->c=v&1;v>>=1;wr(c,e,v,ta);NZ(v);}break;
    case ROL:if(m==ACC){r=c->a<<1|c->c;c->c=r>>8;c->a=r;NZ(c->a);}else{r=rd(c,e,ta)<<1|c->c;c->c=r>>8;wr(c,e,r,ta);NZ(r);}break;
    case ROR:if(m==ACC){r=c->a|c->c<<8;c->c=r&1;c->a=r>>1;NZ(c->a);}else{r=rd(c,e,ta)|c->c<<8;c->c=r&1;r>>=1;wr(c,e,r,ta);NZ(r);}break;
    case INC:v=rd(c,e,ta)+1;wr(c,e,v,ta);NZ(v);break; case DEC_:v=rd(c,e,ta)-1;wr(c,e,v,ta);NZ(v);break;
    case INX:c->x++;NZ(c->x);break; case INY:c->y++;NZ(c->y);break; case DEX:c->x--;NZ(c->x);break; case DEY:c->y--;NZ(c->y);break;
    case TAX:c->x=c->a;NZ(c->x);break; case TAY:c->y=c->a;NZ(c->y);break; case TXA:c->a=c->x;NZ(c->a);break; case TYA:c->a=c->y;NZ(c->a);break; case TSX:c->x=c->sp;NZ(c->x);break; case TXS:c->sp=c->x;break;
    case CLC:c->c=0;break; case SEC:c->c=1;break; case CLI:c->i=0;break; case SEI:c->i=1;break; case CLD:c->d=0;break; case SED:c->d=1;break; case CLV:c->v=0;break; case NOP:break;
    case PHA:c->m[0x100+c->sp--]=c->a;break; case PHP:c->m[0x100+c->sp--]=c->c|c->z<<1|c->i<<2|c->d<<3|0x30|c->v<<6|c->n<<7;break; case PLA:c->a=c->m[0x100+(u8)++c->sp];NZ(c->a);break;
    case RTI:case PLP:v=c->m[0x100+(u8)++c->sp];c->c=v&1;c->z=v>>1&1;c->i=v>>2&1;c->d=v>>3&1;c->v=v>>6&1;c->n=v>>7; if(k==RTI){c->pc=c->m[0x100+(u8)++c->sp];c->pc|=c->m[0x100+(u8)++c->sp]<<8;}break;
    case JMP:c->pc=e;break; case JSR:c->m[0x100+c->sp--]=(pc+2)>>8;c->m[0x100+c->sp--]=(pc+2)&255;c->pc=e;break; case RTS:c->pc=c->m[0x100+(u8)++c->sp];c->pc|=c->m[0x100+(u8)++c->sp]<<8;c->pc++;break;
    default:{int t=k==BCC?!c->c:k==BCS?c->c:k==BEQ?c->z:k==BNE?!c->z:k==BMI?c->n:k==BPL?!c->n:k==BVC?!c->v:c->v; if(t){u16 to=pc+2+(int8_t)c->m[pc+1]; n+=1+((to^(pc+2))>>8!=0); c->pc=to;}}
    }
    c->t+=n*c->per;
}
static double limit_; static int dbreak=-1; static int hist[64],hi; static int dstack=255, dwatch; static int nlog; static double logt[200000]; static u8 logv[200000]; static int logging;
static void dstep(void){ if(off){D.t+=1;return;} if(is81){step(&D);return;} disk_to(D.t); if(!D.i&&dirq()){D.m[0x100+D.sp--]=D.pc>>8;D.m[0x100+D.sp--]=D.pc&255;D.m[0x100+D.sp--]=D.c|D.z<<1|D.d<<3|0x20|D.v<<6|D.n<<7;D.i=1;D.pc=D.m[0xFFFE]|D.m[0xFFFF]<<8;D.t+=7;} step(&D); if(D.pc<0x800&&D.sp<dstack&&D.sp<0x30)dstack=D.sp; }
// runs until the computer gets to a trap, or the time is until, or the drive gets to dbreak.  Returns 1, 0, 2, or -1 for an error
int sim_run(double until,u8*traps,int host){
    err[0]=0;
    for(;;){
        if(host&&traps[H.pc]) return 1; if(D.pc==dbreak&&!off) return 2; if(fcount==fstop) return 3;
        int ph=0,pd=0; double th=host?when(&H,&ph):1e18, td=off?D.t:when(&D,&pd);
        if((host?H.t:D.t)>=until) return 0;
        u8 before=lclk()|ldat()<<1|latn()<<2;
        if(host&&(th<td||(th==td&&ph))) step(&H); else dstep();
        if(logging){u8 a=lclk()|ldat()<<1|latn()<<2; if(a!=before&&nlog<200000){logt[nlog]=H.t>D.t?D.t:H.t;logv[nlog++]=a;}}
        if(err[0]) return -1;
    }
}
void sim_new(int v,double hz,double dhz){init(); vic=v; memset(&H,0,sizeof H); memset(&D,0,sizeof D); palv=hz<1e6; a1on=0; H.per=1e6/hz; D.per=1e6/dhz; H.sp=0xF0; hout=v?0xCC:7; hatn=hclk=hdat=extclk=extdat=extatn=0; dorb=0; v1ier=v1ifr=v1pcr=0; v2orb=v2ddra=v2pcr=v2acr=v2ier=v2ifr=0; v2ll=v2lh=255; wgo=0; wbad=0; t1zero=1e5; off=0; wp=1; hmin=99;hmax=0;knocks=nstep=wrote=bad01=0; dstack=255; nlog=0; ht=36; lastorb=0; dbreak=-1; nextbit=0; H.m[1]=0x27; H.i=1;
    // and all that a case before this one can have left
    for(int i=0;i<90;i++)TR[i].n=0; pos=ones=bitn=sync_=0; sh=0; latch=0; rnd=1; motor_on=motor_total=0; dspeed=1; settle=wob=0; wobus=2e5; moved=-1e9; wgate=8; wnoise=4; wn=0; wlen=wfirst=gap0=0; ora_=wsh=0; gates=jumps=0;
    v2ddrb=0; a1zero=0; a1l=a1h=255; joy=0x7C; dctl=outa=0; memset(fm,0,sizeof fm); memset(tm,0,sizeof tm); fcount=fpend=fx=0; ftarget=fstop=-1; lcount=0; is81=0; tn=0; logging=0; err[0]=0;}
void sim_angle(double a){pos=(int)(a*TR[ht].n);}   /* where on the track the head is, 0 to 1 */
void sim_reset_drive(void){w_close(D.t);dorb=0;v1ier=v1ifr=v1pcr=0;v2orb&=3;v2pcr=v2ier=v2ifr=0;D.i=1;D.pc=D.m[0xFFFC]|D.m[0xFFFD]<<8;D.sp=0xFF;}
u8*sim_mem(int d){return d?D.m:H.m;}
void sim_track(int half,u8*b,int bits,int zone){trk*k=&TR[half]; if(half==ht)wgo=0; k->cap=bits*11/10+4000; k->b=realloc(k->b,k->cap); k->l=realloc(k->l,k->cap*sizeof(float)); for(int i=0;i<bits;i++){k->b[i]=b[i>>3]>>(7-(i&7))&1;k->l[i]=CELL[zone];} k->n=bits; k->zone=zone;}
int sim_get(int half,u8*out){trk*k=&TR[half]; if(half==ht&&wgo)w_close(D.t); for(int i=0;i<k->n;i++)out[i]='0'+k->b[i]; return k->n;}   /* out: 100,000 */
void sim_no_track(int half){TR[half].n=0;}
void sim_hset(int pc,int a,int x,int y,int sp){if(pc>=0)H.pc=pc;H.a=a;H.x=x;H.y=y;if(sp>=0)H.sp=sp;}
int sim_hget(int w){switch(w){case 0:return H.pc;case 1:return H.a;case 2:return H.x;case 3:return H.y;case 4:return H.sp;case 5:return H.c;case 6:return D.pc;case 7:return D.sp;case 8:return ht;case 9:return v2orb;case 10:return lclk()|ldat()<<1|latn()<<2;case 11:return D.i;case 12:return dorb;} return -1;}
void sim_carry(int c){H.c=c;} double sim_time(int d){return d?D.t:H.t;} void sim_add(double us){H.t+=us;} void sim_sync(void){if(H.t<D.t)H.t=D.t;}
void sim_ext(int c,int d,int a){int w=latn();extclk=c;extdat=d;extatn=a;atn_edge(w);} void sim_off(int o){off=o;} void sim_wp(int w){wp=w;} void sim_joy(int j){joy=j;} void sim_dbreak(int a){dbreak=a;} void sim_host(int c,int d,int a){int w=latn();hclk=c;hdat=d;hatn=a;atn_edge(w);}
int sim_stat(int w){int*p[]={&hmin,&hmax,&knocks,&nstep,&wrote,&bad01,&dstack,&wbad,&gates}; return *p[w];} void sim_clear(void){gates=0;wbad=0;hmin=99;hmax=0;knocks=nstep=wrote=bad01=0;dstack=255;} const char*sim_err(void){return err;} double sim_motor(int w){return w?motor_total:motor_on;}
void sim_head(int h){ht=h;} void sim_dpc(int pc){D.pc=pc;} void sim_log(int on){logging=on;nlog=0;} int sim_logn(void){return nlog;} double sim_logt(int i){return logt[i];} int sim_logv(int i){return logv[i];}
u8*sim_fm(int d){return fm[d];} int sim_fcount(void){return fcount;} void sim_flip(int stop,int target,int x){fstop=stop;ftarget=target;fx=x;} void sim_fzero(void){fcount=0;fpend=0;}
int sim_port(int v){int o=v2orb; if(v>=0)dwr(0x1C00,v,D.t); return o;}   /* the drive's port, as M-W writes it */
