#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

static const char *kShader =
#include "shader.inc"
;

struct ENBParams { float v[8]; };
static const ENBParams kPresets[7] = {
  {{0.90f,0.70f,0.15f,1.03f,0.95f,0.15f,0.30f,0.15f}},  // Tự nhiên
  {{0.88f,0.65f,0.10f,1.12f,0.90f,0.22f,0.25f,0.35f}},  // Điện ảnh
  {{0.95f,0.72f,0.15f,1.08f,1.18f,0.20f,0.35f,0.10f}},  // Rực rỡ
  {{0.90f,0.68f,0.12f,1.06f,0.85f,0.18f,0.30f,0.25f}},  // Mưa lạnh
  {{0.85f,0.62f,0.12f,1.08f,1.00f,0.14f,0.40f,0.20f}},  // Giống PC
  {{0.86f,0.60f,0.18f,1.10f,1.05f,0.20f,0.45f,0.22f}},  // Kiểu QuantV
  {{1.00f,0.95f,0.00f,1.00f,1.00f,0.00f,0.00f,0.00f}},  // Mặc định
};
static ENBParams gP = kPresets[0];
static void save(void) { [NSUserDefaults.standardUserDefaults setObject:[NSData dataWithBytes:&gP length:sizeof gP] forKey:@"enb.simple"]; }
static BOOL gOn = YES;

static id<MTLRenderPipelineState> gBright, gBlur, gFinal;
static id<MTLTexture> gCopy, gA, gB;

static id<MTLRenderPipelineState> makePSO(id<MTLLibrary> lib, NSString *fs, MTLPixelFormat f) {
  MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
  d.vertexFunction = [lib newFunctionWithName:@"enbVertex"];
  d.fragmentFunction = [lib newFunctionWithName:fs];
  d.colorAttachments[0].pixelFormat = f;
  NSError *e = nil;
  id<MTLRenderPipelineState> s = [lib.device newRenderPipelineStateWithDescriptor:d error:&e];
  if (!s) NSLog(@"[ENB] %@", e);
  return s;
}

static id<MTLTexture> makeTex(id<MTLDevice> dev, MTLPixelFormat f, NSUInteger w, NSUInteger h) {
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
  d.storageMode = MTLStorageModePrivate;
  d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
  return [dev newTextureWithDescriptor:d];
}

static void pass(id<MTLCommandBuffer> cb, id<MTLTexture> dst, id<MTLRenderPipelineState> pso,
                 id<MTLTexture> t0, id<MTLTexture> t1, const void *buf, size_t len) {
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = dst;
  rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  rp.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
  [enc setRenderPipelineState:pso];
  [enc setFragmentTexture:t0 atIndex:0];
  if (t1) [enc setFragmentTexture:t1 atIndex:1];
  if (buf) [enc setFragmentBytes:buf length:len atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
}

static void apply(id<MTLCommandBuffer> cb, id<MTLDrawable> drawable) {
  if (!gOn || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return;
  id<MTLTexture> t = ((id<CAMetalDrawable>)drawable).texture;
  if (t.framebufferOnly || t.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB) return;

  if (!gFinal || gCopy.width != t.width || gCopy.height != t.height || gCopy.pixelFormat != t.pixelFormat) {
    NSError *e = nil;
    id<MTLLibrary> lib = [cb.device newLibraryWithSource:@(kShader) options:nil error:&e];
    if (!lib) { NSLog(@"[ENB] %@", e); gOn = NO; return; }
    gBright = makePSO(lib, @"enbBright", MTLPixelFormatRGBA16Float);
    gBlur = makePSO(lib, @"enbBlur", MTLPixelFormatRGBA16Float);
    gFinal = makePSO(lib, @"enbFinal", t.pixelFormat);
    if (!gBright || !gBlur || !gFinal) { gOn = NO; return; }
    gCopy = makeTex(cb.device, t.pixelFormat, t.width, t.height);
    gA = makeTex(cb.device, MTLPixelFormatRGBA16Float, MAX(t.width / 8, 1), MAX(t.height / 8, 1));
    gB = makeTex(cb.device, MTLPixelFormatRGBA16Float, gA.width, gA.height);
  }
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
             sourceSize:MTLSizeMake(t.width, t.height, 1)
              toTexture:gCopy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
  [blit endEncoding];
  float h[2] = {1,0}, v[2] = {0,1};
  pass(cb, gA, gBright, gCopy, nil, NULL, 0);
  pass(cb, gB, gBlur, gA, nil, h, sizeof h);
  pass(cb, gA, gBlur, gB, nil, v, sizeof v);
  pass(cb, t, gFinal, gCopy, gA, &gP, sizeof gP);
}

@interface ENBUI : NSObject
@end
@implementation ENBUI {
  UIView *panel;
  NSMutableArray<UISlider *> *sliders;
  UISegmentedControl *first, *other;
}
- (void)install {
  UIWindow *win = nil;
  for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
    if ([s isKindOfClass:UIWindowScene.class])
      for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) win = w;
  if (!win) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self install]; });
    return;
  }
  CGFloat W = win.bounds.size.width;
  UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
  b.frame = CGRectMake(W - 110, 8, 60, 32);
  b.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
  b.layer.cornerRadius = 8;
  [b setTitle:@"ENB" forState:UIControlStateNormal];
  [b addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];

  panel = [[UIView alloc] initWithFrame:CGRectMake(W - 370, 44, 320, 336)];
  panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.85];
  panel.layer.cornerRadius = 14;
  panel.hidden = YES;

  UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"Tự nhiên", @"Điện ảnh", @"Rực rỡ", @"Mưa"]];
  seg.frame = CGRectMake(10, 10, 240, 30);
  seg.backgroundColor = UIColor.lightGrayColor;
  seg.selectedSegmentIndex = 0;
  [seg addTarget:self action:@selector(preset:) forControlEvents:UIControlEventValueChanged];
  [panel addSubview:seg];
  UISegmentedControl *seg2 = [[UISegmentedControl alloc] initWithItems:@[@"Giống PC", @"QuantV", @"Mặc định"]];
  seg2.frame = CGRectMake(10, 46, 300, 30);
  seg2.backgroundColor = UIColor.lightGrayColor;
  seg2.tag = 4;
  [seg2 addTarget:self action:@selector(preset:) forControlEvents:UIControlEventValueChanged];
  [panel addSubview:seg2];
  other = seg2; first = seg;
  UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(260, 10, 50, 30)];
  sw.on = YES;
  [sw addTarget:self action:@selector(power:) forControlEvents:UIControlEventValueChanged];
  [panel addSubview:sw];

  NSArray *names = @[@"Phơi sáng", @"Nén sáng", @"Vùng tối", @"Tương phản", @"Bão hoà", @"Bloom", @"Độ nét", @"Tối góc"];
  float lo[8] = {0.5f,0.4f,0,0.8f,0,0,0,0}, hi[8] = {1.4f,0.95f,0.4f,1.4f,1.5f,0.6f,3,0.6f};
  sliders = [NSMutableArray array];
  for (int i = 0; i < 8; i++) {
    CGFloat y = 82 + i * 31;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, y, 90, 30)];
    l.text = names[i];
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:13];
    UISlider *s = [[UISlider alloc] initWithFrame:CGRectMake(106, y, 200, 30)];
    s.minimumValue = lo[i]; s.maximumValue = hi[i]; s.value = gP.v[i]; s.tag = i;
    [s addTarget:self action:@selector(slide:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:l]; [panel addSubview:s];
    [sliders addObject:s];
  }
  [win addSubview:panel];
  [win addSubview:b];
}
- (void)toggle { panel.hidden = !panel.hidden; }
- (void)power:(UISwitch *)s { gOn = s.on; }
- (void)slide:(UISlider *)s { gP.v[s.tag] = s.value; save(); }
- (void)preset:(UISegmentedControl *)c {
  gP = kPresets[c.tag + c.selectedSegmentIndex];
  (c == first ? other : first).selectedSegmentIndex = UISegmentedControlNoSegment;
  save();
  for (int i = 0; i < 8; i++) sliders[i].value = gP.v[i];
}
@end

static void hookCommandBuffer(void) {
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  Class cls = object_getClass([[dev newCommandQueue] commandBuffer]);

  SEL s1 = @selector(presentDrawable:);
  Method m1 = class_getInstanceMethod(cls, s1);
  auto o1 = (void (*)(id, SEL, id))method_getImplementation(m1);
  method_setImplementation(m1, imp_implementationWithBlock(^(id cb, id d) {
    apply(cb, d); o1(cb, s1, d);
  }));
  SEL s2 = @selector(presentDrawable:atTime:);
  Method m2 = class_getInstanceMethod(cls, s2);
  auto o2 = (void (*)(id, SEL, id, double))method_getImplementation(m2);
  method_setImplementation(m2, imp_implementationWithBlock(^(id cb, id d, double t) {
    apply(cb, d); o2(cb, s2, d, t);
  }));
  SEL s3 = @selector(presentDrawable:afterMinimumDuration:);
  Method m3 = class_getInstanceMethod(cls, s3);
  auto o3 = (void (*)(id, SEL, id, double))method_getImplementation(m3);
  method_setImplementation(m3, imp_implementationWithBlock(^(id cb, id d, double t) {
    apply(cb, d); o3(cb, s3, d, t);
  }));
}

__attribute__((constructor)) static void enbInit(void) {
  // Cho phép đọc khung hình của game
  Method m = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
  auto orig = (id (*)(id, SEL))method_getImplementation(m);
  method_setImplementation(m, imp_implementationWithBlock(^id(CAMetalLayer *l) {
    if (l.framebufferOnly) l.framebufferOnly = NO;
    return orig(l, @selector(nextDrawable));
  }));
  NSData *d = [NSUserDefaults.standardUserDefaults dataForKey:@"enb.simple"];
  if (d.length == sizeof gP) [d getBytes:&gP length:sizeof gP];
  hookCommandBuffer();
  static ENBUI *ui;
  ui = [ENBUI new];
  dispatch_async(dispatch_get_main_queue(), ^{ [ui install]; });
}
