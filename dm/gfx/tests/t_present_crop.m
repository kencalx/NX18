// Present crop regression: colored 8×8 texture, closed-form RGBA expectations; real Metal rendering, no dependence on the game or on cross-run determinism.
// nvn_mtl.m's nvn_game_fps is a weak default and hle_nvn.c gives the strong definition; in one translation unit that is a redefinition, so the weak one is renamed (this test does not look at the frame-rate target)
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle   // both files have a static g_ft (nvn_mtl.m's fragment argument table, hle_nvn.c's textures a flush can mark CPU-written), so hle_nvn.c's is renamed too
#include "../nvn/hle_nvn.c"
#undef g_ft
#include "t_mtl4.h"
static dispatch_semaphore_t g_t_cap_sem;
static size_t g_t_cap_thumb[2];   // the last capture's notice picture: width, height (0 when none)
static void t_cap_done(void *ctx, const char *path, int ok, void *thumb) {
    (void)path; *(int *)ctx = ok; g_t_cap_thumb[0] = thumb ? CGImageGetWidth((CGImageRef)thumb) : 0; g_t_cap_thumb[1] = thumb ? CGImageGetHeight((CGImageRef)thumb) : 0;
    dispatch_semaphore_signal(g_t_cap_sem);
}
static uint8_t *t_rgba(CGImageRef img, size_t w, size_t h) {   // the picture as 8-bit sRGB bytes, as a viewer shows it
    uint8_t *p = calloc(w * h, 4); CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(p, w, h, 8, w * 4, cs, kCGImageAlphaNoneSkipLast);
    if (c) CGContextDrawImage(c, CGRectMake(0, 0, w, h), img);
    CGContextRelease(c); CGColorSpaceRelease(cs); return p;
}
// dB over R, G and B; 99 for the same bytes, -1 for pictures of different sizes. edge > 0 leaves out the pixels within edge of the picture's middle lines (the test frame's
// quadrant edges, pure red against green and blue, where HEIC's half-resolution colour, 4:2:0, blurs the hue: about 28 dB there whatever the quality below 1)
static double t_psnr(CGImageRef a, CGImageRef b, int edge) {
    size_t w = CGImageGetWidth(a), h = CGImageGetHeight(a);
    if (CGImageGetWidth(b) != w || CGImageGetHeight(b) != h) return -1;
    uint8_t *x = t_rgba(a, w, h), *y = t_rgba(b, w, h); double se = 0, n = 0;
    for (size_t py = 0; py < h; py++) for (size_t px = 0; px < w; px++) {
        if (edge > 0 && (labs((long)px - (long)w / 2) <= edge || labs((long)py - (long)h / 2) <= edge)) continue;
        for (int c = 0; c < 3; c++) { size_t i = 4 * (py * w + px) + c; double d = (double)x[i] - y[i]; se += d * d; n++; }
    }
    free(x); free(y);
    return se == 0 ? 99 : n == 0 ? -1 : 10 * log10(255.0 * 255.0 / (se / n));
}
uint64_t g_t0_ns;   // process start time from host main.c (used by hle_nvn's per-frame @t_s); unit test stub
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int g_layer_crop[4];   // what the vi layer crop (hle_vi.c) answers: x, y, w, h, all 0 = none
void dm_vi_layer_crop(int c[4]) { memcpy(c, g_layer_crop, sizeof g_layer_crop); }
static int failed, cases;
#define EXPECT(n, w, v) do { int a=(w),b=(v); cases++; printf("%s expected %d → got %d %s\n",n,a,b,a==b?"✓":"✗");failed+=a!=b; } while(0)
static const uint8_t colors[4][4]={{255,0,0,255},{0,255,0,255},{0,0,255,255},{255,255,0,255}};
extern int g_shape_w,g_shape_h,g_size_w,g_size_h;   // t_host_stubs.c: the last shape and render size the present reported to the front end

// Exercise the persistent scaler used by real presents (the live present's: g_fx_present, which also takes the in-game menu's picks), completing each command buffer before its
// allocator and output leave scope. crop: as a window's (NULL = the whole texture); bgra: the output's w x h BGRA bytes when not NULL
static int check_present_live(id<MTLTexture> src, const int crop[4], int w, int h, uint8_t *bgra) {
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    d.storageMode=MTLStorageModeShared;d.usage=MTLTextureUsageRenderTarget;
    id<MTLTexture> out=[g_dev newTextureWithDescriptor:d];res_add(out);res_commit();
    id<MTL4CommandAllocator> al=[g_dev newCommandAllocator];id<MTL4CommandBuffer> cb=[g_dev newCommandBuffer];id<MTLSharedEvent> ev=[g_dev newSharedEvent];
    [cb beginCommandBufferWithAllocator:al];int kind=present_encode_m4(cb,src,out,crop,g_present_uv[0],&g_fx_present,&g_aa_present);[cb endCommandBuffer];
    [g_q4 commit:&cb count:1];[g_q4 signalEvent:ev value:1];
    EXPECT("live present completes",1,[ev waitUntilSignaledValue:1 timeoutMS:10000]);
    if (bgra) [out getBytes:bgra bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    res_remove(out);return kind;
}
static int check_present_resize(id<MTLTexture> src, int w, int h) { return check_present_live(src,NULL,w,h,NULL); }
// The present (present_offscreen_wait, as screenshots use it) into a w x h RGBA8 texture; returns its kind, the bytes in o
static int present_rgba(id<MTLTexture> src, const int crop[4], int w, int h, uint8_t *o) {
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    d.storageMode=MTLStorageModeShared;d.usage=MTLTextureUsageRenderTarget;id<MTLTexture> out=[g_dev newTextureWithDescriptor:d];
    int kind=present_offscreen_wait(src,crop,out);[out getBytes:o bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];return kind;
}
// A w x h RGBA8 (or RGBA16Float, f16) texture with value lo left of column edge and hi from it, alpha a; magenta outside the rectangle in (x, y, w, h; NULL = none)
static id<MTLTexture> step_tex(int w, int h, int edge, uint8_t lo, uint8_t hi, uint8_t a, const int in[4], int f16) {
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f16?MTLPixelFormatRGBA16Float:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    d.storageMode=MTLStorageModeShared;d.usage=MTLTextureUsageShaderRead;id<MTLTexture> t=[g_dev newTextureWithDescriptor:d];
    uint8_t *p=malloc(w*h*4);__fp16 *q=malloc(w*h*8);
    for(int y=0;y<h;y++)for(int x=0;x<w;x++){
        int out=in&&(x<in[0]||y<in[1]||x>=in[0]+in[2]||y>=in[1]+in[3]);uint8_t v=x<edge?lo:hi,*px=p+4*(y*w+x);
        px[0]=out?255:v;px[1]=out?0:v;px[2]=out?255:v;px[3]=a;for(int c=0;c<4;c++)q[4*(y*w+x)+c]=px[c]/255.0f;
    }
    if(f16)[t replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:q bytesPerRow:w*8];else [t replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:p bytesPerRow:w*4];
    free(p);free(q);res_add(t);res_commit();return t;
}
// The bilinear present pass (present.metal fs) on the CPU: src's w x h RGBA8 bytes s, its crop (NULL or zero: whole), drawn into a full ow x oh viewport (top-left origin); RGBA8 out
static void fs_ref(const uint8_t *s, int w, int h, const int crop[4], int ow, int oh, uint8_t *out) {
    double cx=0,cy=0,cw=w,ch=h; if(crop&&(crop[2]||crop[3])){cx=crop[0];cy=crop[1];cw=crop[2];ch=crop[3];}
    for(int y=0;y<oh;y++)for(int x=0;x<ow;x++){
        double u=(x+0.5)/ow*cw/w+cx/w, v=(y+0.5)/oh*ch/h+cy/h;   // uv * rect.zw + rect.xy
        u=fmin(fmax(u,(cx+0.5)/w),(cx+cw-0.5)/w); v=fmin(fmax(v,(cy+0.5)/h),(cy+ch-0.5)/h);   // clamped to the edge texels' centres
        double tx=u*w-0.5, ty=v*h-0.5; int x0=(int)floor(tx), y0=(int)floor(ty); double fx=tx-x0, fy=ty-y0;
        int x1=x0+1<w?x0+1:w-1, y1=y0+1<h?y0+1:h-1; if(x0<0)x0=0; if(y0<0)y0=0;
        for(int c=0;c<4;c++){
            double a=s[4*(y0*w+x0)+c]*(1-fx)+s[4*(y0*w+x1)+c]*fx, b=s[4*(y1*w+x0)+c]*(1-fx)+s[4*(y1*w+x1)+c]*fx;
            out[4*(y*ow+x)+c]=(uint8_t)lround(a*(1-fy)+b*fy);
        }
    }
}
// Bytes of a and b (n bytes) that differ by more than 1 (the GPU's filter weights are not exact)
static int bytes_off(const uint8_t *a, const uint8_t *b, int n) { int bad=0; for(int i=0;i<n;i++) bad+=abs(a[i]-b[i])>1; return bad; }

static void check(id<MTLTexture> src, const char *name, const int crop[4], int w, int h, int color) {
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    d.storageMode=MTLStorageModeShared;d.usage=MTLTextureUsageRenderTarget;
    id<MTLTexture> dst=[g_dev newTextureWithDescriptor:d];
    EXPECT("the bilinear present pass completes",PRESENT_STANDARD,present_offscreen_wait(src,crop,dst));
    uint8_t *out=malloc(w*h*4);[dst getBytes:out bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    int bad=0;
    for(int y=0;y<h;y++)for(int x=0;x<w;x++) {
        int q=color;
        if(q==4) { // square valid area onto a 2:1 target: 4 black columns on each side, the middle 8 columns all red.
            static const uint8_t black[4]={0,0,0,255};
            const uint8_t *want=x<4||x>=12?black:colors[0];bad+=memcmp(out+4*(y*w+x),want,4)!=0;continue;
        }
        if(q==-2) { // crop=(1,1,4,4): 3×3 red, last column green, last row blue, bottom-right 1 cell yellow.
            q=(x+1>=4)+2*(y+1>=4);
        } else if(q<0) { // same-size default whole frame: the boundary is dead center.
            q=(x>=w/2)+2*(y>=h/2);
        }
        bad+=memcmp(out+4*(y*w+x),colors[q],4)!=0;
    }
    EXPECT(name,0,bad);free(out);
}

// This fixture is the only present producer. A window now holds a logical queue receipt;
// wait for replay, then for the display ticket (snapshots do not return that ticket).
static uint64_t display_ticket(uint64_t receipt, uint64_t before) {
    EXPECT("present returned a logical receipt",1,receipt!=0);
    if (!receipt) return 0;
    nvn_queue_present_wait(receipt);
    uint64_t queued, done; mtl_present_progress(&queued,&done);
    EXPECT("one frame reached the display queue",1,queued==before+1);
    if (queued!=before+1) return 0;
    mtl_present_wait(queued);
    return queued;
}

int main(void) { @autoreleasepool {
    mtl_init();
    mtl_present_layer(1,1);   // square fixtures: a sized square layer, so the checks below see the crop's texels and the bars of that shape; the display's own shape is checked at the end
    g_fx_mode=0;atomic_store(&g_sharp_mode,0);   // the plain bilinear pass (present.metal fs) for the closed-form checks; the live present's choice is made again below
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];d.storageMode=MTLStorageModeShared;d.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> src=[g_dev newTextureWithDescriptor:d];uint8_t px[8*8*4];
    for(int y=0;y<8;y++)for(int x=0;x<8;x++)memcpy(px+4*(y*8+x),colors[(x>=4)+2*(y>=4)],4);
    [src replaceRegion:MTLRegionMake2D(0,0,8,8) mipmapLevel:0 withBytes:px bytesPerRow:32];
    int zero[4]={0},tl[4]={0,0,4,4},tr[4]={4,0,4,4},bl[4]={0,4,4,4},br[4]={4,4,4,4},one[4]={3,3,1,1},inset[4]={1,1,4,4};
    check(src,"default whole frame 64 pixels",zero,8,8,-1);
    check(src,"NULL default whole frame 64 pixels",NULL,8,8,-1);
    check(src,"top-left crop scaled up, 256 pixels all red",tl,16,16,0);
    check(src,"non-zero x crop scaled up, 256 pixels all green",tr,16,16,1);
    check(src,"non-zero y crop scaled up, 256 pixels all blue",bl,16,16,2);
    check(src,"bottom-right crop at the edge, 256 pixels all yellow",br,16,16,3);
    check(src,"single texel scaled up without crossing edges, 256 pixels all red",one,16,16,0);
    check(src,"non-zero x and y offset, 16 pixels byte-identical to a hand-written sub-rectangle",inset,4,4,-2);
    check(src,"aspect of the valid area kept, 128 pixels red in the middle / black on both sides",tl,16,8,4);
    g_fx_mode=-1;atomic_store(&g_sharp_mode,-1);
    {
        // sRGB swapchain: present sends the raw bytes (as the Switch's scan-out does) without decoding first; unfixed, 128/64/200 decode to about 55/13/148
        MTLTextureDescriptor *sd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:8 height:8 mipmapped:NO];sd.storageMode=MTLStorageModeShared;sd.usage=MTLTextureUsageShaderRead;
        id<MTLTexture> s8=[g_dev newTextureWithDescriptor:sd];uint8_t g[8*8*4];
        for(int i=0;i<64;i++){g[4*i]=128;g[4*i+1]=64;g[4*i+2]=200;g[4*i+3]=255;}
        [s8 replaceRegion:MTLRegionMake2D(0,0,8,8) mipmapLevel:0 withBytes:g bytesPerRow:32];
        MTLTextureDescriptor *od=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];od.storageMode=MTLStorageModeShared;od.usage=MTLTextureUsageRenderTarget;
        id<MTLTexture> dst=[g_dev newTextureWithDescriptor:od];
        EXPECT("sRGB source present completes",1,present_offscreen_wait(s8,zero,dst)!=PRESENT_FAILED);
        uint8_t o[8*8*4];[dst getBytes:o bytesPerRow:32 fromRegion:MTLRegionMake2D(0,0,8,8) mipmapLevel:0];
        int bad=0;for(int i=0;i<64;i++)bad+=abs(o[4*i]-128)>1||abs(o[4*i+1]-64)>1||abs(o[4*i+2]-200)>1;
        EXPECT("sRGB swapchain present sends raw bytes, 64 pixels",0,bad);
    }
    {   // Sharpening (DM_PRESENT_SHARPEN, present_sharpen): Off is fs as before; a level sharpens edges, leaves flat areas and alpha alone, and reads nothing outside the crop
        g_fx_mode=0;atomic_store(&g_sharp_mode,0);
        const int N=32;uint8_t *pa=malloc(4*N*N*4),*pb=malloc(4*N*N*4);
        id<MTLTexture> st=step_tex(N,N,N/2,64,192,200,NULL,0);
        int whole[4]={0},half[4]={0,0,N/2,N};
        // Off: the bilinear pass (present.metal fs) as a CPU computes it, 1:1 and scaled
        const struct { const int *crop; int w,h; } offc[]={{whole,N,N},{whole,2*N,2*N},{half,N,N}};
        uint8_t *sb=malloc(N*N*4);[st getBytes:sb bytesPerRow:N*4 fromRegion:MTLRegionMake2D(0,0,N,N) mipmapLevel:0];
        for(int i=0;i<3;i++){
            EXPECT("sharpening off: the bilinear pass",PRESENT_STANDARD,present_rgba(st,offc[i].crop,offc[i].w,offc[i].h,pa));
            fs_ref(sb,N,N,offc[i].crop,offc[i].w,offc[i].h,pb);
            EXPECT("sharpening off: the bilinear pass computed on the CPU, within 1 in every byte",0,bytes_off(pa,pb,offc[i].w*offc[i].h*4));
        }
        free(sb);
        // Levels on a 64 | 192 grey step, 1:1: the pixels beside the edge move apart, more at each level; columns two or more from it, and alpha, stay as they are
        present_rgba(st,whole,N,N,pb);
        int prev_lo=64,prev_hi=192;
        for(int lv=1;lv<=3;lv++){
            atomic_store(&g_sharp_mode,lv);
            EXPECT("sharpening: the bilinear pass with sharpening",PRESENT_SHARPENED,present_rgba(st,whole,N,N,pa));
            int flat=0,alpha=0,grey=0;
            for(int y=0;y<N;y++)for(int x=0;x<N;x++){const uint8_t *p=pa+4*(y*N+x);
                if(x<N/2-1||x>N/2)flat+=memcmp(p,pb+4*(y*N+x),4)!=0;alpha+=p[3]!=200;grey+=p[0]!=p[1]||p[1]!=p[2];}
            int lo=pa[4*(N/2-1)],hi=pa[4*(N/2)];
            printf("  sharpening level %d on a 64 | 192 step, 1:1: %d | %d\n",lv,lo,hi);
            EXPECT("sharpening: flat areas unchanged",0,flat);EXPECT("sharpening: alpha passes through",0,alpha);EXPECT("sharpening: grey stays grey",0,grey);
            EXPECT("sharpening: the dark side of the edge darker than the level below",1,lo<prev_lo);EXPECT("sharpening: the bright side brighter",1,hi>prev_hi);
            EXPECT("sharpening: within RCAS's limit of a quarter of the step (32)",1,64-lo<=32&&hi-192<=32);
            prev_lo=lo;prev_hi=hi;
        }
        // Scaled 2x (the crop smaller than the drawable: RCAS of the bilinear field): flat areas unchanged, the edge's ramp steeper
        atomic_store(&g_sharp_mode,0);present_rgba(st,whole,2*N,2*N,pb);atomic_store(&g_sharp_mode,2);
        EXPECT("sharpening scaled: the bilinear pass with sharpening",PRESENT_SHARPENED,present_rgba(st,whole,2*N,2*N,pa));
        int flat=0,edge=0;for(int y=0;y<2*N;y++)for(int x=0;x<2*N;x++){int i=4*(y*2*N+x);if(x<N-4||x>=N+4)flat+=memcmp(pa+i,pb+i,4)!=0;else edge+=pa[i]!=pb[i];}
        EXPECT("sharpening scaled: flat areas unchanged",0,flat);EXPECT("sharpening scaled: the edge changed",1,edge>0);
        // Nothing from outside the crop: magenta around a 16x16 crop (1:1 and scaled 2x, both origins) never reaches the picture
        int in[4]={5,7,16,16};id<MTLTexture> mt=step_tex(N,N,13,64,192,255,in,0);atomic_store(&g_sharp_mode,3);
        for(int ll=0;ll<2;ll++)for(int sz=16;sz<=32;sz+=16){
            atomic_store(&g_origin_ll,ll);EXPECT("sharpening inside a crop",PRESENT_SHARPENED,present_rgba(mt,in,sz,sz,pa));
            int bad=0;for(int i=0;i<sz*sz;i++)bad+=abs(pa[4*i]-pa[4*i+1])>1||abs(pa[4*i+1]-pa[4*i+2])>1;
            EXPECT("sharpening reads nothing outside the crop (no magenta)",0,bad);
        }
        atomic_store(&g_origin_ll,0);
        // Not over a float source: RCAS's limiter assumes 0..1
        id<MTLTexture> ft=step_tex(N,N,N/2,64,192,200,NULL,1);
        atomic_store(&g_sharp_why,0);
        EXPECT("sharpening skips a float swapchain",PRESENT_STANDARD,present_rgba(ft,whole,N,N,pa));
        EXPECT("  a capture leaves the in-game menu's note (front.h mtl_present_sharp_why)",0,mtl_present_sharp_why());
        EXPECT("  the live present's note: the format",PRESENT_STANDARD,check_present_live(ft,NULL,N,N,NULL));EXPECT("  says why",DM_SHARP_FORMAT,mtl_present_sharp_why());
        // Not over a frame the game's upscaler drew through MetalFX (DM_UPSCALER=metalfx): the present sees a plain 1:1 picture
        atomic_store(&g_up_mfx_drawn,1);
        EXPECT("sharpening skips the game's upscaler drawn by MetalFX",PRESENT_STANDARD,present_rgba(st,whole,N,N,pa));
        atomic_store(&g_sharp_mode,0);present_rgba(st,whole,N,N,pb);EXPECT("  byte-identical to Off",0,memcmp(pa,pb,N*N*4));
        atomic_store(&g_up_mfx_drawn,0);
        // The in-game menu's pick (mtl_present_sharpen_set): the live present takes it at its next present, a capture leaves it, a value that is no level is ignored
        mtl_present_sharpen_set("2");
        EXPECT("menu sharpening: a capture leaves the pick",PRESENT_STANDARD,present_rgba(st,whole,N,N,pa));EXPECT("  still waiting",2,atomic_load(&g_sharp_req));
        EXPECT("menu sharpening: from the live present's next present",PRESENT_SHARPENED,check_present_live(st,NULL,N,N,NULL));
        EXPECT("  drawn: no note",0,mtl_present_sharp_why());
        EXPECT("menu sharpening: taken",-1,atomic_load(&g_sharp_req));EXPECT("  medium in force",2,atomic_load(&g_sharp_mode));
        mtl_present_sharpen_set("Medium");EXPECT("menu sharpening: a label is no level",-1,atomic_load(&g_sharp_req));
        mtl_present_sharpen_set("0");EXPECT("menu sharpening: off again",PRESENT_STANDARD,check_present_live(st,NULL,N,N,NULL));
        res_remove(st);res_remove(mt);res_remove(ft);free(pa);free(pb);
    }
    {   // DM_PRESENT_UPSCALE: which content MetalFX scales, and to which size (the picture's rectangle on the canvas)
        const struct { unsigned cw,ch,dw,dh,w,h; int upscale; } sizes[] = {
            {1280,720,2868,1320,2347,1320,1},   // handheld, letterboxed on an iPhone
            {1952,900,2868,1320,2868,1320,1},   // ratios within 1 % fill the canvas
            {1280,720,2560,1440,2560,1440,1},   // Retina window
            {1280,720,1280,720,1280,720,0},     // native size
            {1600,900,1280,720,1280,720,0},     // downscale
            {8,8,16,8,8,8,0},                  // larger canvas, native-size picture
        };
        for (unsigned i=0;i<sizeof sizes/sizeof *sizes;i++) {
            MTLViewport vp=present_viewport(sizes[i].cw,sizes[i].ch,sizes[i].dw,sizes[i].dh);
            EXPECT("MetalFX only upscales the picture",sizes[i].upscale,fx_wanted(vp,sizes[i].cw,sizes[i].ch));
            EXPECT("picture width",sizes[i].w,(int)vp.width);EXPECT("picture height",sizes[i].h,(int)vp.height);
        }
        {   // 1600 * (1710 / 1600) is 1710.0000000000002, so centring the unrounded size gave x = -1 and cut the picture's first column off the left edge
            MTLViewport vp=present_viewport(1600,900,1710,1112);
            EXPECT("size that rounds up a hair keeps the picture inside the canvas: x",0,(int)vp.originX);EXPECT("  y",75,(int)vp.originY);
            EXPECT("  width",1710,(int)vp.width);EXPECT("  height",962,(int)vp.height);
            vp=present_viewport(1280,720,3456,2234);   // 720 * 2.7 is 1944.0000000000002: the picture is 1944 high and centred on that, 145 rows from the top (144 from the unrounded size)
            EXPECT("size that rounds down a hair is centred on the rounded size: y",145,(int)vp.originY);EXPECT("  height",1944,(int)vp.height);
        }
        EXPECT("empty content is not upscaled",0,fx_wanted((MTLViewport){0,0,2868,1320,0,1},0,720));
        EXPECT("native size: not shown larger",DM_FX_NOT_LARGER,fx_why(present_viewport(1280,720,1280,720),1280,720));
        mtl_present_stretch(1);   // Picture Stretch: the whole canvas, and the bilinear pass for a picture stretched to another shape
        MTLViewport st=present_viewport(1280,720,2868,1320);
        EXPECT("stretch: whole canvas, x",0,(int)st.originX);EXPECT("stretch: whole canvas, y",0,(int)st.originY);
        EXPECT("stretch: whole canvas, width",2868,(int)st.width);EXPECT("stretch: whole canvas, height",1320,(int)st.height);
        EXPECT("stretch: no MetalFX for another shape",0,fx_wanted(st,1280,720));
        EXPECT("  the reason the in-game menu gives",DM_FX_STRETCHED,fx_why(st,1280,720));
        EXPECT("stretch: MetalFX for the same shape",1,fx_wanted(present_viewport(1280,720,2560,1440),1280,720));
        // The iPhone's stretched drawable is the texture's size (front_ios.m dm_drawable_size), and Core Animation stretches it: a crop that fills the texture is not
        // upscaled, and the in-game menu says it is because of the stretch; a smaller crop of the same shape (Breath of the Wild's handheld 1280x720 in 1920x1080) still is
        MTLViewport tex=present_viewport(1920,1080,1920,1080);
        EXPECT("stretch at the texture's size: whole crop not upscaled",0,fx_wanted(tex,1920,1080));
        EXPECT("  the reason the in-game menu gives: stretched",DM_FX_STRETCHED,fx_why(tex,1920,1080));
        EXPECT("  a smaller crop of the same shape: upscaled",DM_FX_UPSCALED,fx_why(tex,1280,720));
        mtl_present_stretch(0);
        EXPECT("stretch off: letterboxed again",2347,(int)present_viewport(1280,720,2868,1320).width);
        EXPECT("stretch off: an anamorphic crop drawn at 16:9 keeps MetalFX",1,fx_wanted(present_viewport(1920,1080,2868,1320),1200,960));
    }
    if([MTLFXSpatialScalerDescriptor supportsMetal4FX:g_dev]) {   // the present pass through MetalFX into an offscreen canvas (present_offscreen_m4, as DM_NVN_SHOT_OUT uses it)
        g_fx_mode=1;
        const int N=64;MTLTextureDescriptor *bd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:N height:N mipmapped:NO];bd.storageMode=MTLStorageModeShared;bd.usage=MTLTextureUsageShaderRead;
        id<MTLTexture> big=[g_dev newTextureWithDescriptor:bd];uint8_t *bp=malloc(N*N*4);
        for(int y=0;y<N;y++)for(int x=0;x<N;x++)memcpy(bp+4*(y*N+x),colors[(x>=N/2)+2*(y>=N/2)],4);
        for(int y=N/2;y<N;y++)for(int x=0;x<N/2;x++){uint8_t g[4]={128,64,200,255};memcpy(bp+4*(y*N+x),g,4);}   // lower-left quadrant: a mid grey-violet the sRGB bytes must keep
        [big replaceRegion:MTLRegionMake2D(0,0,N,N) mipmapLevel:0 withBytes:bp bytesPerRow:N*4];free(bp);
        res_add(big);res_commit();
        const int W=4*N,H=2*N;MTLTextureDescriptor *od=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        od.storageMode=MTLStorageModePrivate;od.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;id<MTLTexture> out=[g_dev newTextureWithDescriptor:od];
        const int crops[4][4]={{0},{8,8,48,48},{8,8,48,48},{8,8,48,48}};
        for (int mode=0;mode<4;mode++) {
            g_fx_mode=mode==3?0:1;atomic_store(&g_origin_ll,mode==2);
            EXPECT("offscreen present reports the scaler actually used",mode==3?PRESENT_STANDARD:PRESENT_METALFX,present_offscreen_wait(big,crops[mode],out));
            id<MTLBuffer> rb=[g_dev newBufferWithLength:W*H*4 options:MTLResourceStorageModeShared];T4 *cb=t4_begin();id<MTL4ComputeCommandEncoder> bl=t4_copy(cb);t4_use(cb,out);t4_use(cb,rb);
            [bl copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(W,H,1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:W*4 destinationBytesPerImage:W*H*4];
            t4_end(cb,bl);EXPECT("  readback completes",MTLCommandBufferStatusCompleted,t4_wait(cb));
            const uint8_t *o=rb.contents;   // BGRA
        #define PX(x,y,c) o[4*((y)*W+(x))+(c)]
            int bars=0;for(int y=0;y<H;y++)for(int x=0;x<W;x++)if(x<64||x>=192)bars+=PX(x,y,0)||PX(x,y,1)||PX(x,y,2);
            EXPECT("  black bars beside the square picture, 0 lit pixels",0,bars);
            int bad=0;const int cxs[2]={64+32,64+96},cys[2]={32,96};
            for(int q=0;q<4;q++){int x=cxs[q&1],y=cys[q>>1],sq=mode==2?q^2:q;const uint8_t *want=sq==2?(const uint8_t[4]){128,64,200,255}:colors[sq];
                bad+=abs(PX(x,y,2)-want[0])>3||abs(PX(x,y,1)-want[1])>3||abs(PX(x,y,0)-want[2])>3;}
            EXPECT("  quadrant centres keep their colours, raw bytes of the sRGB source (4 checked)",0,bad);
        #undef PX
        }
        atomic_store(&g_origin_ll,0);g_fx_mode=1;
        MTLTextureDescriptor *smallD=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:32 height:32 mipmapped:NO];
        smallD.storageMode=MTLStorageModePrivate;smallD.usage=MTLTextureUsageRenderTarget;
        id<MTLTexture> small=[g_dev newTextureWithDescriptor:smallD];int whole[4]={0},invalidCrop[4]={63,0,2,2};
        EXPECT("MetalFX requested but downscaling uses standard",PRESENT_STANDARD,present_offscreen_wait(big,whole,small));
        EXPECT("offscreen rejects an invalid crop before submission",PRESENT_FAILED,present_offscreen_wait(big,invalidCrop,out));

        uint64_t savedPresent=g_present_n;g_present_n=1;
        EXPECT("initial present makes its scaler",PRESENT_METALFX,check_present_resize(big,W,H));
        id<MTL4FXSpatialScaler> first=g_fx_present.sc;
        g_present_n=2;
        EXPECT("resizing within 30 presents falls back to standard",PRESENT_STANDARD,check_present_resize(big,192,96));
        EXPECT("resizing keeps the previous scaler until replacement",1,g_fx_present.sc==first);
        g_present_n=31;
        EXPECT("stable new size makes its scaler",PRESENT_METALFX,check_present_resize(big,192,96));
        EXPECT("replacement has the new picture size",96,(int)g_fx_present.out.width);
        EXPECT("exactly two scalers made",2,g_fx_present.made);
        g_present_n=32;
        EXPECT("same size reuses its scaler",PRESENT_METALFX,check_present_resize(big,192,96));
        EXPECT("reuse makes no new scaler",2,g_fx_present.made);
        // The in-game menu's Upscaling (mtl_present_upscale_set, the main thread's): the live present takes it at its next present and keeps the scaler it made; a capture
        // (present_offscreen_wait) reads the mode in force and leaves the pick for the live present
        int madeBefore=g_fx_present.made;
        mtl_present_upscale_set("off");
        present_offscreen_wait(big,whole,out);
        EXPECT("menu: a capture leaves the pick for the live present",0,atomic_load(&g_fx_req));
        EXPECT("menu: Standard from the next present",PRESENT_STANDARD,check_present_resize(big,192,96));
        EXPECT("  the in-game menu's note: off (front.h mtl_present_fx_why)",DM_FX_OFF,mtl_present_fx_why());
        EXPECT("menu: Standard in force",0,(int)g_fx_mode);
        EXPECT("menu: the pick was taken",-1,atomic_load(&g_fx_req));
        mtl_present_upscale_set("metalfx");
        EXPECT("menu: MetalFX from the next present",PRESENT_METALFX,check_present_resize(big,192,96));
        EXPECT("  the note: upscaled",DM_FX_UPSCALED,mtl_present_fx_why());
        present_offscreen_wait(big,whole,small);EXPECT("  a capture that does not upscale leaves the note",DM_FX_UPSCALED,mtl_present_fx_why());
        EXPECT("  the live present at the picture's size: not shown larger",PRESENT_STANDARD,check_present_resize(big,64,64));EXPECT("  says so",DM_FX_NOT_LARGER,mtl_present_fx_why());
        EXPECT("menu: the kept scaler, none made for the picks",madeBefore,g_fx_present.made);
        mtl_present_upscale_set("sharp");check_present_resize(big,192,96);
        EXPECT("menu: a value that is no mode is ignored",1,(int)g_fx_mode);
        atomic_store(&g_fx_req,-1);
        {   // DM_PRESENT_UPSCALE unset or empty: the profile's present_upscale (DM_GAME_PRESENT_UPSCALE: off without the key, Fire Emblem Fortune's Weave's metalfx); a value set wins
            const char *e0=getenv("DM_PRESENT_UPSCALE");char *was=e0?strdup(e0):NULL;int keep=g_fx_mode,prof=up_parse(DM_GAME_PRESENT_UPSCALE);
            unsetenv("DM_PRESENT_UPSCALE");g_fx_mode=-1;EXPECT("upscale unset: the profile's present_upscale",prof,fx_mode(0));
            setenv("DM_PRESENT_UPSCALE","",1);g_fx_mode=-1;EXPECT("upscale empty: the profile's present_upscale",prof,fx_mode(0));
            setenv("DM_PRESENT_UPSCALE","off",1);g_fx_mode=-1;EXPECT("upscale off: Standard over the profile",UP_OFF,fx_mode(0));
            setenv("DM_PRESENT_UPSCALE","metalfx",1);g_fx_mode=-1;EXPECT("upscale metalfx over the profile",UP_METALFX,fx_mode(0));
            if(was){setenv("DM_PRESENT_UPSCALE",was,1);free(was);}else unsetenv("DM_PRESENT_UPSCALE");
            g_fx_mode=keep;
        }
        {   // Sharpening is not drawn over MetalFX's picture (its perceptual mode sharpens already): the same bytes as with Sharpening off
            uint8_t *x=malloc(192*96*4),*y=malloc(192*96*4);
            atomic_store(&g_sharp_mode,2);EXPECT("sharpening skipped under MetalFX",PRESENT_METALFX,check_present_live(big,NULL,192,96,x));
            EXPECT("  the in-game menu's note",DM_SHARP_METALFX,mtl_present_sharp_why());
            atomic_store(&g_sharp_mode,0);check_present_live(big,NULL,192,96,y);
            EXPECT("  byte-identical to Sharpening off",0,memcmp(x,y,192*96*4));free(x);free(y);
        }
        {   // The scaler takes the window texture's size (fx_input_size): a crop moving inside the texture keeps it, with no bilinear frame, and the log counts the moves
            int madeNow=g_fx_present.made;uint64_t moves=atomic_load(&g_present_crop_moves);
            const int seq[4][4]={{0,0,64,64},{8,8,48,48},{4,4,56,56},{0,0,64,64}};
            for(int i=0;i<4;i++){g_present_n++;EXPECT("moving crop: every present through MetalFX",PRESENT_METALFX,check_present_live(big,seq[i],192,96,NULL));}
            EXPECT("moving crop: no new scaler",madeNow,g_fx_present.made);
            EXPECT("moving crop: the scaler's input is the texture's size",64,(int)g_fx_present.in.width);
            EXPECT("moving crop: three moves counted",3,(int)(atomic_load(&g_present_crop_moves)-moves));
            // Texels left in the scaler's input by a larger crop before stay out of the picture (fx_encode's FX_PAD): magenta around a 48x48 crop, presented whole first
            const int in48[4]={0,0,48,48};id<MTLTexture> mt=step_tex(64,64,24,64,192,255,in48,0);
            uint8_t *x=malloc(192*96*4),*y=malloc(192*96*4);
            g_present_n++;check_present_live(mt,NULL,192,96,NULL);
            g_present_n++;EXPECT("moving crop: the smaller crop through MetalFX",PRESENT_METALFX,check_present_live(mt,in48,192,96,x));
            EXPECT("  still no new scaler",madeNow,g_fx_present.made);
            int bad=0;for(int yy=0;yy<96;yy++)for(int xx=48;xx<144;xx++){const uint8_t *p=x+4*(yy*192+xx);bad+=abs(p[0]-p[1])>3||abs(p[1]-p[2])>3;}
            EXPECT("moving crop: nothing from outside the content (no magenta)",0,bad);
            // Against a scaler made for the crop's size (DM_NVN_PRESENT_FX_EXACT=1, a capture's own scaler): the same picture
            atomic_store(&g_fx_exact,1);
            MTLTextureDescriptor *od2=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:192 height:96 mipmapped:NO];od2.storageMode=MTLStorageModeShared;od2.usage=MTLTextureUsageRenderTarget;
            id<MTLTexture> ex=[g_dev newTextureWithDescriptor:od2];
            EXPECT("exact-size scaler",PRESENT_METALFX,present_offscreen_wait(mt,in48,ex));[ex getBytes:y bytesPerRow:192*4 fromRegion:MTLRegionMake2D(0,0,192,96) mipmapLevel:0];
            atomic_store(&g_fx_exact,0);
            double se=0;for(int yy=0;yy<96;yy++)for(int xx=48;xx<144;xx++)for(int c=0;c<3;c++){double dd=x[4*(yy*192+xx)+c]-y[4*(yy*192+xx)+c];se+=dd*dd;}
            double psnr=se>0?10*log10(255.0*255.0/(se/(96*96*3))):99;printf("  texture-sized scaler against an exact-size one, 48x48 content of 64x64 → 96x96: PSNR %.1f dB\n",psnr);
            EXPECT("moving crop: the texture-sized scaler's picture is byte-identical to an exact-size scaler's (FX_PAD)",0,memcmp(x,y,192*96*4));
            free(x);free(y);res_remove(mt);
            // A texture larger than the picture's rectangle (a narrow layout): the crop's size, as before, and a new crop size waits FX_REMAKE_PRESENTS presents
            const int c32[4]={8,8,32,32},c40[4]={8,8,40,40};
            g_present_n+=FX_REMAKE_PRESENTS;EXPECT("narrow: through MetalFX",PRESENT_METALFX,check_present_live(big,c32,96,48,NULL));
            EXPECT("narrow: the scaler's input is the crop's size",32,(int)g_fx_present.in.width);
            g_present_n++;EXPECT("narrow: a new crop size within 30 presents is bilinear",PRESENT_STANDARD,check_present_live(big,c40,96,48,NULL));
            g_present_n+=FX_REMAKE_PRESENTS;EXPECT("narrow: then its own scaler",PRESENT_METALFX,check_present_live(big,c40,96,48,NULL));
            EXPECT("narrow: the new crop's size",40,(int)g_fx_present.in.width);
        }
        g_present_n=savedPresent;

        // Whole-window capture uses the same upscale and remains asynchronous; its completion includes the final BGRA readback.
        dispatch_semaphore_t grabbed=dispatch_semaphore_create(0);
        mtl_grab_next_present(^(CGImageRef img) {
            EXPECT("whole-window capture produces an image",1,img!=NULL);
            if (img) {
                EXPECT("whole-window image width",W,(int)CGImageGetWidth(img));
                CFDataRef data=CGDataProviderCopyData(CGImageGetDataProvider(img));const uint8_t *p=CFDataGetBytePtr(data);
                size_t off=96*CGImageGetBytesPerRow(img)+96*4;
                EXPECT("whole-window capture preserves sRGB bytes",1,abs(p[off]-200)<=3&&abs(p[off+1]-64)<=3&&abs(p[off+2]-128)<=3);
                CFRelease(data);
            }
            dispatch_semaphore_signal(grabbed);
        });
        grab_present(big,whole,CGSizeMake(W,H));
        EXPECT("whole-window capture callback completes",0,(int)dispatch_semaphore_wait(grabbed,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
        {   // The player's screenshot (dm_gfx_capture, capture_present): one at a time, the picture's shape fitted in the screen, a whole PNG or HEIC (by the name) only under its name
            NSString *dir=[NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];[NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *png=[dir stringByAppendingPathComponent:@"2026-11-25 21.04.17.png"];
            static dispatch_semaphore_t capDone;capDone=dispatch_semaphore_create(0);static int capOk;
            EXPECT("capture: asked",1,dm_gfx_capture(png.fileSystemRepresentation,t_cap_done,&capOk));
            EXPECT("capture: a second while one is pending is refused",0,dm_gfx_capture(png.fileSystemRepresentation,t_cap_done,&capOk));
            g_t_cap_sem=capDone;
            capture_present(big,whole,CGSizeMake(W*2,H));   // a screen twice as wide: the picture keeps its shape
            capture_present(big,whole,CGSizeMake(W*2,H));   // taken already: nothing more
            EXPECT("capture: done",0,(int)dispatch_semaphore_wait(capDone,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
            EXPECT("capture: written",1,capOk);
            EXPECT("capture: no part file left",0,(int)[NSFileManager.defaultManager fileExistsAtPath:[png stringByAppendingString:@".part"]]);
            CGImageSourceRef is=CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:png],NULL);CGImageRef im=is?CGImageSourceCreateImageAtIndex(is,0,NULL):NULL;
            EXPECT("capture: a PNG",1,im!=NULL);
            double k=fmin(2.0*W/big.width,(double)H/big.height);   // the source's shape fitted in the screen
            if (im) { EXPECT("capture: width keeps the shape",(int)floor(big.width*k),(int)CGImageGetWidth(im));EXPECT("capture: height",(int)floor(big.height*k),(int)CGImageGetHeight(im)); }
            if (is) { EXPECT("capture: a .png name is a PNG file",1,[(__bridge NSString *)CGImageSourceGetType(is) isEqualToString:UTTypePNG.identifier]);CFRelease(is); }
            // the notice's small picture, drawn from the frame (capture_thumb): the picture's shape fitted in 208 x 120
            EXPECT("capture: a thumbnail with the file",1,g_t_cap_thumb[0]>0&&g_t_cap_thumb[0]<=208&&g_t_cap_thumb[1]<=120);
            if (im) EXPECT("capture: the thumbnail keeps the shape",1,fabs((double)g_t_cap_thumb[0]/g_t_cap_thumb[1]-(double)CGImageGetWidth(im)/CGImageGetHeight(im))<0.05);
            {   // a .heic name (front_capture.h's default): a HEIC of the same frame, near-lossless against the PNG (capture_encode, quality 0.9)
                NSString *heic=[dir stringByAppendingPathComponent:@"2026-11-25 21.04.18.heic"];
                EXPECT("capture: HEIC asked",1,dm_gfx_capture(heic.fileSystemRepresentation,t_cap_done,&capOk));
                capture_present(big,whole,CGSizeMake(W*2,H));
                EXPECT("capture: HEIC done",0,(int)dispatch_semaphore_wait(capDone,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
                EXPECT("capture: HEIC written",1,capOk);
                EXPECT("capture: no HEIC part file left",0,(int)[NSFileManager.defaultManager fileExistsAtPath:[heic stringByAppendingString:@".part"]]);
                CGImageSourceRef hs=CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:heic],NULL);CGImageRef hm=hs?CGImageSourceCreateImageAtIndex(hs,0,NULL):NULL;
                EXPECT("capture: a .heic name is a HEIC file",1,hs&&[(__bridge NSString *)CGImageSourceGetType(hs) isEqualToString:UTTypeHEIC.identifier]);
                EXPECT("capture: the HEIC decodes",1,hm!=NULL);
                if (hm&&im) {
                    double all=t_psnr(im,hm,0),flat=t_psnr(im,hm,6);printf("capture: HEIC against the PNG of the same frame: %.1f dB PSNR, %.1f dB away from the quadrant edges\n",all,flat);
                    EXPECT("capture: the HEIC is the frame (PSNR at least 40 dB against the PNG away from the hard colour edges)",1,flat>=40);
                    EXPECT("capture: and at least 25 dB with them",1,all>=25);
                }
                EXPECT("capture: a thumbnail with the HEIC too",1,g_t_cap_thumb[0]>0);
                CGImageRelease(hm);if (hs) CFRelease(hs);
            }
            CGImageRelease(im);
            EXPECT("capture: the next is taken again",1,dm_gfx_capture([dir stringByAppendingPathComponent:@"b.png"].fileSystemRepresentation,NULL,NULL));
            pthread_mutex_lock(&g_shotq_mu);g_pshot.pending=0;pthread_mutex_unlock(&g_shotq_mu);
            [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        }
        {   // DM_PRESENT_FX_DIRECT: a crop that is its whole texture is scaled from the texture itself, with the same bytes out as through the copy into fx->in. Sources: the sRGB
            // picture above (shared), a private copy of it, an RGBA16Float one, and a texture whose size is not a multiple of 8; the live present and a capture; a crop that is
            // not the whole texture goes through the copy (counted apart)
            g_fx_mode=1;int keep=fx_direct_on();
            MTLTextureDescriptor *pd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:big.pixelFormat width:N height:N mipmapped:NO];pd.storageMode=MTLStorageModePrivate;pd.usage=MTLTextureUsageShaderRead;
            id<MTLTexture> priv=[g_dev newTextureWithDescriptor:pd];res_add(priv);res_commit();
            { T4 *cb=t4_begin();id<MTL4ComputeCommandEncoder> bl=t4_copy(cb);t4_use(cb,big);t4_use(cb,priv);
              [bl copyFromTexture:big sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(N,N,1) toTexture:priv destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
              t4_end(cb,bl);t4_wait(cb); }
            id<MTLTexture> half=step_tex(N,N,N/3,30,220,255,NULL,1),odd=step_tex(50,38,17,10,240,255,NULL,0);res_add(half);res_add(odd);res_commit();
            id<MTLTexture> shared=[g_dev newTextureWithDescriptor:bd];{uint8_t *q=malloc(N*N*4);[big getBytes:q bytesPerRow:N*4 fromRegion:MTLRegionMake2D(0,0,N,N) mipmapLevel:0];
                [shared replaceRegion:MTLRegionMake2D(0,0,N,N) mipmapLevel:0 withBytes:q bytesPerRow:N*4];free(q);}res_add(shared);res_commit();   // big's picture in a texture no earlier case marked
            id<MTLTexture> srcs[4]={priv,shared,half,odd};
            mtl_present_upscale_set("metalfx");for(int w_=0;w_<4;w_++){g_present_n+=FX_REMAKE_PRESENTS;check_present_live(priv,NULL,192,96,NULL);}   // the live present's pick taken, its scaler made (the cases before leave it unsettled)
            const char *names[4]={"sRGB private","sRGB shared","RGBA16Float","50x38"};
            const int sz[2][2]={{192,96},{256,128}};
            uint8_t *pa_=malloc(256*128*4),*pb_=malloc(256*128*4);
            for(int i=0;i<4;i++)for(int k=0;k<2;k++){
                int w=sz[k][0],h=sz[k][1];char nm[160];
                atomic_store(&g_fx_direct,0);g_present_n+=FX_REMAKE_PRESENTS;int ka=check_present_live(srcs[i],NULL,w,h,pa_);uint64_t n0=atomic_load(&g_fx_direct_n);
                atomic_store(&g_fx_direct,1);g_present_n+=FX_REMAKE_PRESENTS;int kb=check_present_live(srcs[i],NULL,w,h,pb_);uint64_t n1=atomic_load(&g_fx_direct_n);
                snprintf(nm,sizeof nm,"MetalFX in place: %s at %dx%d, both through MetalFX",names[i],w,h);EXPECT(nm,PRESENT_METALFX*16+PRESENT_METALFX,ka*16+kb);
                snprintf(nm,sizeof nm,"MetalFX in place: %s at %dx%d, read in place once (counted), the same bytes as through the copy",names[i],w,h);
                EXPECT(nm,1,n1==n0+1&&!memcmp(pa_,pb_,(size_t)w*h*4));
            }
            {   // a capture (its own scaler, not counted) the same way; a crop that is not the whole texture copies (not counted)
                uint8_t *c=malloc(192*96*4),*e=malloc(192*96*4);
                atomic_store(&g_fx_direct,0);present_rgba(big,NULL,192,96,c);atomic_store(&g_fx_direct,1);uint64_t n0=atomic_load(&g_fx_direct_n);present_rgba(big,NULL,192,96,e);
                EXPECT("MetalFX in place: a capture gives the same bytes, not counted as the live present's",1,!memcmp(c,e,192*96*4)&&atomic_load(&g_fx_direct_n)==n0);
                const int part[4]={8,8,48,48};g_present_n+=FX_REMAKE_PRESENTS;check_present_live(big,part,192,96,NULL);
                EXPECT("MetalFX in place: a crop inside the texture goes through the copy",1,atomic_load(&g_fx_direct_n)==n0&&g_fx_present.in!=nil);
                free(c);free(e);
            }
            {   // fx_direct_plain: a source the copy reads differently from the texture itself keeps the copy, with the same bytes as =0: a swizzled texture (the copy takes
                // the stored bytes, a read applies the swizzle), a 2D array of one slice and a texture with mips (the copy takes slice 0, level 0)
                const int W=64,H=64;uint8_t *px=malloc(W*H*4);for(int y=0;y<H;y++)for(int x=0;x<W;x++){uint8_t *q=px+4*(y*W+x);q[0]=x<W/3?230:20;q[1]=40+y;q[2]=x<W/2?10:180;q[3]=255;}
                MTLTextureDescriptor *sd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];sd.storageMode=MTLStorageModeShared;sd.usage=MTLTextureUsageShaderRead;
                sd.swizzle=MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue,MTLTextureSwizzleGreen,MTLTextureSwizzleRed,MTLTextureSwizzleAlpha);
                id<MTLTexture> swz=[g_dev newTextureWithDescriptor:sd];
                MTLTextureDescriptor *ad=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];ad.storageMode=MTLStorageModeShared;ad.usage=MTLTextureUsageShaderRead;
                ad.textureType=MTLTextureType2DArray;ad.arrayLength=1;id<MTLTexture> arr=[g_dev newTextureWithDescriptor:ad];
                MTLTextureDescriptor *md=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:YES];md.storageMode=MTLStorageModeShared;md.usage=MTLTextureUsageShaderRead;
                id<MTLTexture> mip=[g_dev newTextureWithDescriptor:md];
                [swz replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:px bytesPerRow:W*4];
                [arr replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 slice:0 withBytes:px bytesPerRow:W*4 bytesPerImage:W*H*4];
                [mip replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:px bytesPerRow:W*4];
                { uint8_t *z=calloc(W*H*4,1);for(NSUInteger l=1;l<mip.mipmapLevelCount;l++){NSUInteger lw=MAX(W>>l,1),lh=MAX(H>>l,1);[mip replaceRegion:MTLRegionMake2D(0,0,lw,lh) mipmapLevel:l withBytes:z bytesPerRow:lw*4];}free(z); }
                res_add(swz);res_add(arr);res_add(mip);res_commit();free(px);
                id<MTLTexture> odd_srcs[3]={swz,arr,mip};const char *odd_names[3]={"a swizzled texture","a 2D array of one slice","a texture with mips"};
                uint8_t *oa=malloc(192*96*4),*ob=malloc(192*96*4);
                for(int i=0;i<3;i++){char nm[160];
                    atomic_store(&g_fx_direct,0);g_present_n+=FX_REMAKE_PRESENTS;int ka=check_present_live(odd_srcs[i],NULL,192,96,oa);uint64_t n0=atomic_load(&g_fx_direct_n);
                    atomic_store(&g_fx_direct,1);g_present_n+=FX_REMAKE_PRESENTS;int kb=check_present_live(odd_srcs[i],NULL,192,96,ob);uint64_t n1=atomic_load(&g_fx_direct_n);
                    snprintf(nm,sizeof nm,"MetalFX in place: %s goes through the copy (not counted), the same bytes as =0",odd_names[i]);
                    EXPECT(nm,1,ka==PRESENT_METALFX&&kb==PRESENT_METALFX&&n1==n0&&!memcmp(oa,ob,192*96*4));
                }
                free(oa);free(ob);res_remove(swz);res_remove(arr);res_remove(mip);
            }
            free(pa_);free(pb_);res_remove(shared);res_remove(priv);res_remove(half);res_remove(odd);atomic_store(&g_fx_direct,keep);
        }
        res_remove(big);g_fx_mode=0;
    } else printf("no Metal 4 MetalFX spatial scaler on this GPU: the MetalFX present is not checked\n");
    int invalid[4][4]={{-1,0,4,4},{0,-1,4,4},{0,0,0,4},{7,0,4,4}};
    for(int i=0;i<4;i++) {
        MTLTextureDescriptor *dd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];dd.usage=MTLTextureUsageRenderTarget;dd.storageMode=MTLStorageModeShared;
        id<MTLTexture> dst=[g_dev newTextureWithDescriptor:dd];
        EXPECT("invalid crop is not encoded and does not fake success by stretching the whole image",0,present_offscreen_wait(src,invalid[i],dst));
    }
    // Real QueuePresent entry: set crop and enqueue first, then immediately change the window; the present ticket must keep that frame's copy.
    PFNNVNDEVICEGETPROCADDRESSPROC get=(PFNNVNDEVICEGETPROCADDRESSPROC)h_nvnBootstrapLoader("nvnDeviceGetProcAddress");
    NVNT_nvnWindowSetCrop set=(NVNT_nvnWindowSetCrop)get(NULL,"nvnWindowSetCrop");
    NVNT_nvnQueuePresentTexture present=(NVNT_nvnQueuePresentTexture)get(NULL,"nvnQueuePresentTexture");
    NVNqueueBuilder builder={0}; NVNqueue queue={0};
    h_nvnQueueBuilderSetDefaults(&builder);
    EXPECT("fixture queue initialized",1,h_nvnQueueInitialize(&queue,&builder));
    uint64_t before, done;
    tex_t tex={.magic=MAGIC('T', 'E', 'X', 0), .serial =10001};tex.d.width=tex.d.height=8;tex.d.depth=tex.d.levels=1;tex.d.format=NVN_FORMAT_RGBA8;tex.d.target=NVN_TEXTURE_TARGET_2D;serial_put(tex.serial,src);
    win_t win={.ntex=1};win.tex[0]=(NVNtexture *)&tex;set((NVNwindow *)&win,4,4,4,4);
    mtl_present_progress(&before,&done);
    // Replay is held until the window changes: QueuePresent must take this frame's crop when it queues the frame, not when replay presents it
    nvn_queue_test_hold(1);
    present(&queue,(NVNwindow *)&win,0);set((NVNwindow *)&win,0,0,8,8);
    {   // without a working hold the crop check below would pass whenever replay ran first
        uint64_t held; usleep(20000); mtl_present_progress(&held,&done);
        EXPECT("the held replay queues no frame for the display",1,held==before);
    }
    nvn_queue_test_hold(0);
    uint64_t tk=display_ticket(win.ticket[0],before);
    pthread_mutex_lock(&g_pq_mu);
    int saved=tk && memcmp(g_pq[(tk-1)%PQ].crop,br,sizeof br)==0;pthread_mutex_unlock(&g_pq_mu);
    EXPECT("real QueuePresent: the frame's crop copy does not change with the window",1,saved);
    {   // The window textures' render area (nvn_win_area.h): a crop held for WA_HOLD presents through the real QueuePresent becomes the texture's pass area, also when the present
        // takes a snapshot (DM_PRESENT_SNAP=1: the area is the window texture's, not the snapshot's)
        set((NVNwindow *)&win,0,0,4,4);
        for(int i=0;i<=WA_HOLD;i++)present(&queue,(NVNwindow *)&win,0);
        uint32_t a=0;for(int i=0;i<400&&!(a=wa_area(&g_wa,tex.serial));i++)usleep(5000);
        EXPECT("window area: the presented 4x4 crop of the 8x8 window texture, once held",4<<16|4,(int)a);
        set((NVNwindow *)&win,0,0,6,6);present(&queue,(NVNwindow *)&win,0);
        for(int i=0;i<400&&(a=wa_area(&g_wa,tex.serial));i++)usleep(5000);
        EXPECT("window area: a larger crop turns it off",0,(int)a);
        nvn_queue_present_wait(win.ticket[0]);uint64_t qd,dd;mtl_present_progress(&qd,&dd);mtl_present_wait(qd);   // every one of these presents out of the way of the checks below
    }
    h_nvnWindowFinalize((NVNwindow *)&win);
    {   // A window without a crop of its own presents by the vi layer crop (Link's Awakening in handheld mode: 1280x720 of its 1920x1080 window textures, cropped through vi::SetLayerCrop)
        int none[4]={0},lay[4]={0,4,4,4},over[4]={0,0,16,16},lc[4];
        memset(g_layer_crop,0,sizeof g_layer_crop);EXPECT("no window or layer crop: the whole texture",1,present_crop(none,8,8,lc)==none);
        memcpy(g_layer_crop,lay,sizeof lay);const int *r=present_crop(none,8,8,lc);EXPECT("no window crop: the layer crop",1,r==lc&&!memcmp(lc,lay,sizeof lay));
        EXPECT("the window's own crop wins over the layer crop",1,present_crop(br,8,8,lc)==br);
        memcpy(g_layer_crop,over,sizeof over);EXPECT("a layer crop larger than the texture: the whole texture",1,present_crop(none,8,8,lc)==none);
        memcpy(g_layer_crop,lay,sizeof lay);win_t w2={.ntex=1};w2.tex[0]=(NVNtexture *)&tex;
        mtl_present_progress(&before,&done);
        nvn_queue_test_hold(1);
        present(&queue,(NVNwindow *)&w2,0);memset(g_layer_crop,0,sizeof g_layer_crop);
        nvn_queue_test_hold(0);
        uint64_t t2=display_ticket(w2.ticket[0],before);
        pthread_mutex_lock(&g_pq_mu);int got=t2 && memcmp(g_pq[(t2-1)%PQ].crop,lay,sizeof lay)==0;pthread_mutex_unlock(&g_pq_mu);
        EXPECT("real QueuePresent: a window without a crop queues the layer crop",1,got);
        h_nvnWindowFinalize((NVNwindow *)&w2);
    }
    {   // The crop only picks texels; the picture has the layer's shape (Super Mario Galaxy 2's storybook cutscenes: 1200x960 of a 1920x1080 swapchain, shown at 16:9, issue #949)
        const int W=64,H=36,TW=64,TH=36;MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:TW height:TH mipmapped:NO];td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead;
        id<MTLTexture> sw=[g_dev newTextureWithDescriptor:td];uint8_t *sp=malloc(TW*TH*4);
        const int crop54[4]={0,0,40,32};   // 5:4 in the top-left corner: red inside, green outside
        for(int y=0;y<TH;y++)for(int x=0;x<TW;x++)memcpy(sp+4*(y*TW+x),colors[x>=crop54[2]||y>=crop54[3]],4);
        [sw replaceRegion:MTLRegionMake2D(0,0,TW,TH) mipmapLevel:0 withBytes:sp bytesPerRow:TW*4];free(sp);res_add(sw);res_commit();
        double sa,sb;
        mtl_present_layer(0,0);present_shape(sw,&sa,&sb);EXPECT("no sized layer: the display's width",1920,(int)sa);EXPECT("no sized layer: the display's height",1080,(int)sb);
        {
            int outH[2]={H,40};   // 16:9 fills; a 16:10 canvas keeps the bars above and below
            for(int k=0;k<2;k++) {
                MTLTextureDescriptor *od=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:outH[k] mipmapped:NO];od.storageMode=MTLStorageModeShared;od.usage=MTLTextureUsageRenderTarget;
                id<MTLTexture> ot=[g_dev newTextureWithDescriptor:od];res_add(ot);res_commit();
                EXPECT("present of a 5:4 crop",1,present_offscreen_wait(sw,crop54,ot)!=PRESENT_FAILED);
                uint8_t *o=malloc(W*outH[k]*4);[ot getBytes:o bytesPerRow:W*4 fromRegion:MTLRegionMake2D(0,0,W,outH[k]) mipmapLevel:0];
                int bad=0,top=(outH[k]-H)/2;static const uint8_t black[4]={0,0,0,255};
                for(int y=0;y<outH[k];y++)for(int x=0;x<W;x++)bad+=memcmp(o+4*(y*W+x),y<top||y>=top+H?black:colors[0],4)!=0;
                EXPECT(k?"5:4 crop on a 16:10 canvas: 16:9 of red, black above and below":"5:4 crop on a 16:9 canvas: all red, no side bars",0,bad);free(o);res_remove(ot);
            }
        }
        mtl_present_layer(4,3);present_shape(sw,&sa,&sb);EXPECT("a sized layer gives its own shape",4*(int)sb,3*(int)sa);mtl_present_layer(0,0);
        MTLTextureDescriptor *td2=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1920 height:1344 mipmapped:NO];td2.storageMode=MTLStorageModePrivate;td2.usage=MTLTextureUsageShaderRead;
        id<MTLTexture> tall=[g_dev newTextureWithDescriptor:td2];
        present_shape(tall,&sa,&sb);EXPECT("a taller texture without DM_SCREEN_ASPECT: 16:9",1080,(int)sb);
        mtl_present_screen(1920,1344);present_shape(tall,&sa,&sb);EXPECT("DM_SCREEN_ASPECT: a texture that follows it keeps the taller shape",1344,(int)sb);
        present_shape(sw,&sa,&sb);EXPECT("DM_SCREEN_ASPECT: a 16:9 texture of a build without stubs stays 16:9",1080,(int)sb);mtl_present_screen(0,0);
        {   // The render size for the iPhone's drawable (front_picture_size): a source's pixels in the picture's shape, whichever direction needs more
            int rw,rh;present_render_size(sw.width,sw.height,1920,1080,&rw,&rh);EXPECT("render size of a 64x36 texture shown at 16:9, width",64,rw);EXPECT("render size of a 64x36 texture shown at 16:9, height",36,rh);
            present_render_size(tall.width,tall.height,1920,1080,&rw,&rh);EXPECT("render size of a 1920x1344 texture shown at 16:9 keeps its 1344 rows, width",2389,rw);EXPECT("height",1344,rh);
            present_render_size(sw.width,sw.height,4,3,&rw,&rh);EXPECT("render size of a 64x36 texture shown at 4:3: its 64 columns, width",64,rw);EXPECT("height",48,rh);
            present_render_size(1920,1080,1920,1080,&rw,&rh);EXPECT("a 1920x1080 crop of a 3840x2160 texture (Fortune's Weave): the crop's 1920 columns",1920,rw);EXPECT("and 1080 rows",1080,rh);
        }
        {   // present_size_step: the largest crop since the texture's size last changed, a new size after 30 presents (the first at once)
            present_size_hold z={0};int pw=0,ph=0,n,i;
            EXPECT("the first present reports at once",1,present_size_step(&z,3840,2160,1920,1080,&pw,&ph));EXPECT("the crop's width, not the texture's",1920,pw);EXPECT("height",1080,ph);
            for(n=0,i=0;i<200;i++)n+=present_size_step(&z,3840,2160,1280+(i%7)*80,720+(i%7)*45,&pw,&ph);
            EXPECT("a dynamic resolution's smaller crops resize nothing",0,n);
            for(n=0,i=0;i<29;i++)n+=present_size_step(&z,3840,2160,2560,1440,&pw,&ph);
            EXPECT("a larger crop waits 29 presents",0,n);
            EXPECT("and counts at the 30th",1,present_size_step(&z,3840,2160,1280,720,&pw,&ph));EXPECT("held at the largest, width",2560,pw);EXPECT("height",1440,ph);
            for(n=0,i=0;i<100;i++)n+=present_size_step(&z,3840,2160,1920,1080,&pw,&ph);
            EXPECT("held through smaller crops after it",0,n);
            for(n=0,i=0;i<100;i++)n+=present_size_step(&z,i&1?1280:3840,i&1?720:2160,i&1?1280:1920,i&1?720:1080,&pw,&ph);
            EXPECT("two texture sizes in turn resize nothing",0,n);
            for(n=0,i=0;i<29;i++)n+=present_size_step(&z,1280,720,960,540,&pw,&ph);
            EXPECT("a new texture size waits 29 presents",0,n);
            for(n=0,i=0;i<30;i++)n+=present_size_step(&z,1280,720,960,540,&pw,&ph);
            EXPECT("then its crop counts after its own 30 (a mode change shrinks the drawable)",1,n);EXPECT("width",960,pw);EXPECT("height",540,ph);
        }
        // The front end's layout and the mouse follow the same shape, not the crop's (front_picture_shape): a real present of the 5:4 crop
        tex_t st={.magic=MAGIC('T', 'E', 'X', 0), .serial =10002};st.d.width=TW;st.d.height=TH;st.d.depth=st.d.levels=1;st.d.format=NVN_FORMAT_RGBA8;st.d.target=NVN_TEXTURE_TARGET_2D;serial_put(st.serial,sw);
        win_t w3={.ntex=1};w3.tex[0]=(NVNtexture *)&st;set((NVNwindow *)&w3,crop54[0],crop54[1],crop54[2],crop54[3]);
        g_present_size=(present_size_hold){0};   // a first present: its size counts at once
        mtl_present_progress(&before,&done);
        present(&queue,(NVNwindow *)&w3,0);display_ticket(w3.ticket[0],before);
        h_nvnWindowFinalize((NVNwindow *)&w3);
        EXPECT("the shape reported to the front end is the layer's, width",1920,g_shape_w);EXPECT("the shape reported to the front end is the layer's, height",1080,g_shape_h);
        EXPECT("the render size reported to the front end is the 40x32 crop's in 16:9, width",57,g_size_w);EXPECT("height",32,g_size_h);
        res_remove(sw);
    }
    h_nvnQueueFinalize(&queue);
    printf("== %d checks, %d failed ==\n",cases,failed);return failed!=0;
} }
