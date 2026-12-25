#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

static const char *kShader =
#include "shader.inc"
;

#include <atomic>

enum { kN = 16 };
// Thứ tự: nét, phơi sáng, nén sáng, vùng tối, tương phản, bão hoà, rực màu, nhiệt màu,
// bloom, tia nắng, vị trí nắng, loá, vệt sáng, tối viền, viền đen, khử mù, (hasFx)
static const float kPre[7][kN] = {
  {0.35f,0.90f,0.70f,0.15f,1.03f,0.98f,0.15f,0.00f,0.12f,0.00f,0.5f,0.00f,0.00f,0.15f,0.00f,0.08f},
  {0.30f,0.88f,0.65f,0.10f,1.12f,0.92f,0.10f,0.20f,0.20f,0.40f,0.5f,0.08f,0.25f,0.35f,0.00f,0.10f},
  {0.45f,0.95f,0.72f,0.15f,1.08f,1.10f,0.35f,0.05f,0.15f,0.20f,0.5f,0.00f,0.00f,0.10f,0.00f,0.10f},
  {0.30f,0.90f,0.68f,0.12f,1.06f,0.85f,0.05f,-0.45f,0.18f,0.00f,0.5f,0.00f,0.00f,0.25f,0.00f,0.00f},
  {0.40f,0.85f,0.62f,0.12f,1.08f,1.00f,0.20f,0.05f,0.14f,0.25f,0.5f,0.05f,0.00f,0.20f,0.00f,0.15f},
  {0.45f,0.86f,0.60f,0.18f,1.10f,1.02f,0.25f,0.12f,0.20f,0.35f,0.5f,0.08f,0.15f,0.22f,0.00f,0.18f},
  {0.00f,1.00f,0.95f,0.00f,1.00f,1.00f,0.00f,0.00f,0.00f,0.00f,0.5f,0.00f,0.00f,0.00f,0.00f,0.00f},
};
static float gP[kN + 1];
static BOOL gOn = YES, gCompare = NO;
static std::atomic<int> gFrames(0);
static NSString *gError = nil;
static id<MTLTexture> gLut = nil;

static BOOL setLut(NSData *data) {
  CGImageRef img = [UIImage imageWithData:data].CGImage;
  if (!img || CGImageGetWidth(img) != 256 || CGImageGetHeight(img) != 16) return NO;
  uint8_t px[256 * 16 * 4];
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(px, 256, 16, 8, 256 * 4, cs, kCGImageAlphaPremultipliedLast);
  CGContextDrawImage(ctx, CGRectMake(0, 0, 256, 16), img);
  CGContextRelease(ctx); CGColorSpaceRelease(cs);
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:16 mipmapped:NO];
  id<MTLTexture> tex = [MTLCreateSystemDefaultDevice() newTextureWithDescriptor:d];
  [tex replaceRegion:MTLRegionMake2D(0, 0, 256, 16) mipmapLevel:0 withBytes:px bytesPerRow:256 * 4];
  @synchronized (NSProcessInfo.processInfo) { gLut = tex; }
  return YES;
}

static id<MTLRenderPipelineState> gBright, gBlur, gFx, gFinal;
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
                 id<MTLTexture> t0, id<MTLTexture> t1, const void *buf, size_t len, id<MTLTexture> t2 = nil) {
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = dst;
  rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  rp.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
  [enc setRenderPipelineState:pso];
  [enc setFragmentTexture:t0 atIndex:0];
  if (t1) [enc setFragmentTexture:t1 atIndex:1];
  if (t2) [enc setFragmentTexture:t2 atIndex:2];
  if (buf) [enc setFragmentBytes:buf length:len atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
}

static void apply(id<MTLCommandBuffer> cb, id<MTLDrawable> drawable) {
  static const void *lastCb, *lastDr;
  if (lastCb == (__bridge void *)cb && lastDr == (__bridge void *)drawable) return;
  lastCb = (__bridge void *)cb; lastDr = (__bridge void *)drawable;
  gFrames++;
  if (!gOn || gCompare || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return;
  id<MTLTexture> t = ((id<CAMetalDrawable>)drawable).texture;
  if (t.framebufferOnly || t.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB) {
    gError = @"Định dạng khung hình chưa hỗ trợ"; return;
  }
  if (!gFinal || gCopy.width != t.width || gCopy.height != t.height || gCopy.pixelFormat != t.pixelFormat) {
    NSError *e = nil;
    id<MTLLibrary> lib = [cb.device newLibraryWithSource:@(kShader) options:nil error:&e];
    if (!lib) { gError = e.localizedDescription; gOn = NO; return; }
    gBright = makePSO(lib, @"enbBright", MTLPixelFormatRGBA16Float);
    gBlur = makePSO(lib, @"enbBlur", MTLPixelFormatRGBA16Float);
    gFx = makePSO(lib, @"enbFx", MTLPixelFormatRGBA16Float);
    gFinal = makePSO(lib, @"enbFinal", t.pixelFormat);
    if (!gBright || !gBlur || !gFx || !gFinal) { gError = @"Không tạo được pipeline"; gOn = NO; return; }
    gCopy = makeTex(cb.device, t.pixelFormat, t.width, t.height);
    gA = makeTex(cb.device, MTLPixelFormatRGBA16Float, MAX(t.width / 4, 1), MAX(t.height / 4, 1));
    gB = makeTex(cb.device, MTLPixelFormatRGBA16Float, gA.width, gA.height);
  }
  float q[kN + 2];
  memcpy(q, gP, sizeof gP);
  id<MTLTexture> lut;
  @synchronized (NSProcessInfo.processInfo) { lut = gLut; }
  q[17] = lut ? 1 : 0;
  // Máy nóng: bỏ các hiệu ứng nặng, giữ bloom
  if (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) q[9] = q[11] = q[12] = 0;
  q[16] = (q[8] > 0.001f || q[9] > 0.001f || q[11] > 0.001f || q[12] > 0.001f) ? 1 : 0;

  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
             sourceSize:MTLSizeMake(t.width, t.height, 1)
              toTexture:gCopy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
  [blit endEncoding];
  if (q[16] > 0) {
    float h[2] = {1,0}, v[2] = {0,1};
    pass(cb, gA, gBright, gCopy, nil, NULL, 0);
    pass(cb, gB, gBlur, gA, nil, h, sizeof h);
    pass(cb, gA, gBlur, gB, nil, v, sizeof v);
    pass(cb, gB, gFx, gA, nil, q, sizeof q);
  }
  pass(cb, t, gFinal, gCopy, gB, q, sizeof q, lut ?: gCopy);
}

struct Item { __unsafe_unretained NSString *name; int tab; float lo, hi; };
static const Item kItems[kN] = {
  {@"Độ nét",0,0,2}, {@"Phơi sáng",2,0.5f,1.4f}, {@"Nén sáng",2,0.4f,0.95f}, {@"Vùng tối",2,0,0.4f},
  {@"Tương phản",2,0.8f,1.4f}, {@"Bão hoà",1,0,1.5f}, {@"Rực màu",1,0,0.8f}, {@"Nhiệt màu",1,-1,1},
  {@"Bloom",3,0,0.6f}, {@"Tia nắng",3,0,1}, {@"Vị trí nắng",3,0,1}, {@"Loá ống kính",3,0,0.5f},
  {@"Vệt sáng",3,0,1}, {@"Tối viền",3,0,0.6f}, {@"Viền đen",3,0,0.15f}, {@"Khử mù",0,0,0.6f},
};

static void save(NSString *key) {
  [NSUserDefaults.standardUserDefaults setObject:[NSData dataWithBytes:gP length:kN * sizeof(float)] forKey:key];
}
static BOOL load(NSString *key) {
  NSData *d = [NSUserDefaults.standardUserDefaults dataForKey:key];
  if (d.length != kN * sizeof(float)) return NO;
  memcpy(gP, d.bytes, d.length);
  return YES;
}

@interface ENBUI : NSObject <UIDocumentPickerDelegate>
@end
@implementation ENBUI {
  UIView *panel;
  UIScrollView *list;
  UILabel *head, *status;
  CFTimeInterval last;
  int tab;
}
- (UIButton *)button:(NSString *)title frame:(CGRect)f action:(SEL)a {
  UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
  b.frame = f;
  b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
  b.layer.cornerRadius = 9;
  b.titleLabel.font = [UIFont boldSystemFontOfSize:13];
  [b setTitle:title forState:UIControlStateNormal];
  [b addTarget:self action:a forControlEvents:UIControlEventTouchUpInside];
  return b;
}
- (UILabel *)label:(NSString *)text frame:(CGRect)f {
  UILabel *l = [[UILabel alloc] initWithFrame:f];
  l.text = text;
  l.textColor = UIColor.whiteColor;
  l.font = [UIFont systemFontOfSize:12];
  return l;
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
  panel = [[UIView alloc] initWithFrame:CGRectMake(W - 420, 40, 360, 310)];
  panel.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.85];
  panel.layer.cornerRadius = 14;
  panel.hidden = YES;
  head = [self label:@"ENB" frame:CGRectMake(12, 8, 190, 20)];
  head.font = [UIFont boldSystemFontOfSize:16];
  status = [self label:@"" frame:CGRectMake(12, 28, 260, 28)];
  status.textColor = UIColor.systemTealColor;
  status.numberOfLines = 2;
  status.font = [UIFont systemFontOfSize:11];
  UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(210, 6, 50, 30)];
  sw.on = YES;
  [sw addTarget:self action:@selector(power:) forControlEvents:UIControlEventValueChanged];
  list = [[UIScrollView alloc] initWithFrame:CGRectMake(8, 60, 268, 242)];
  [panel addSubview:head]; [panel addSubview:status]; [panel addSubview:sw]; [panel addSubview:list];
  NSArray *tabs = @[@"Nét", @"Màu", @"Sáng", @"Hiệu ứng", @"Bộ sẵn"];
  for (int i = 0; i < 5; i++) {
    UIButton *b = [self button:tabs[i] frame:CGRectMake(282, 8 + i * 50, 70, 46) action:@selector(pickTab:)];
    b.tag = i;
    [panel addSubview:b];
  }
  UIButton *cmp = [self button:@"So sánh" frame:CGRectMake(282, 260, 70, 42) action:@selector(compareOff)];
  [cmp addTarget:self action:@selector(compareOn) forControlEvents:UIControlEventTouchDown];
  [cmp addTarget:self action:@selector(compareOff) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
  [panel addSubview:cmp];
  [win addSubview:panel];
  [win addSubview:[self button:@"ENB" frame:CGRectMake(W - 110, 6, 56, 30) action:@selector(toggle)]];
  [self rebuild];
  last = CACurrentMediaTime();
  [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}
- (void)rebuild {
  for (UIView *v in list.subviews.copy) [v removeFromSuperview];
  CGFloat y = 0;
  if (tab == 4) {
    NSArray *names = @[@"Đẹp tự nhiên", @"Điện ảnh", @"Rực rỡ", @"Mưa lạnh", @"Giống PC", @"Kiểu QuantV", @"Mặc định", @"Lưu cấu hình của tôi", @"Tải cấu hình của tôi", @"Nhập LUT (PNG)", @"Tắt LUT"];
    for (int i = 0; i < 11; i++, y += 42) {
      UIButton *b = [self button:names[i] frame:CGRectMake(0, y, 268, 38) action:@selector(preset:)];
      b.tag = i;
      [list addSubview:b];
    }
  } else {
    for (int i = 0; i < kN; i++) {
      if (kItems[i].tab != tab) continue;
      [list addSubview:[self label:kItems[i].name frame:CGRectMake(4, y, 90, 32)]];
      UISlider *s = [[UISlider alloc] initWithFrame:CGRectMake(96, y, 128, 32)];
      s.minimumValue = kItems[i].lo; s.maximumValue = kItems[i].hi; s.value = gP[i]; s.tag = i;
      UILabel *v = [self label:[NSString stringWithFormat:@"%.2f", gP[i]] frame:CGRectMake(232, y, 36, 32)];
      v.tag = 100 + i;
      [s addTarget:self action:@selector(slide:) forControlEvents:UIControlEventValueChanged];
      [s addTarget:self action:@selector(done) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
      [list addSubview:s]; [list addSubview:v];
      y += 36;
    }
  }
  list.contentSize = CGSizeMake(268, y);
}
- (void)tick {
  CFTimeInterval now = CACurrentMediaTime();
  head.text = [NSString stringWithFormat:@"ENB  %.0f FPS", gFrames.exchange(0) / (now - last)];
  last = now;
  BOOL hot = NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious;
  status.text = gError ?: (hot ? @"Máy nóng, đã tắt hiệu ứng nặng" : @"Tự lưu cài đặt");
}
- (void)toggle { panel.hidden = !panel.hidden; }
- (void)power:(UISwitch *)s { gOn = s.on; }
- (void)compareOn { gCompare = YES; }
- (void)compareOff { gCompare = NO; }
- (void)pickTab:(UIButton *)b { tab = (int)b.tag; list.contentOffset = CGPointZero; [self rebuild]; }
- (void)slide:(UISlider *)s {
  gP[s.tag] = s.value;
  ((UILabel *)[list viewWithTag:100 + s.tag]).text = [NSString stringWithFormat:@"%.2f", s.value];
}
- (void)done { save(@"enb.last"); }
- (void)documentPicker:(UIDocumentPickerViewController *)p didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  NSData *d = [NSData dataWithContentsOfURL:urls.firstObject];
  if (setLut(d)) { [NSUserDefaults.standardUserDefaults setObject:d forKey:@"enb.lut"]; gError = nil; }
  else gError = @"LUT phải là PNG 256x16";
}
- (void)preset:(UIButton *)b {
  if (b.tag == 9) {
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.png"] inMode:UIDocumentPickerModeImport];
    p.delegate = self;
    UIViewController *vc = panel.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    [vc presentViewController:p animated:YES completion:nil];
    return;
  }
  if (b.tag == 10) {
    @synchronized (NSProcessInfo.processInfo) { gLut = nil; }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"enb.lut"];
    return;
  }
  if (b.tag < 7) { memcpy(gP, kPre[b.tag], kN * sizeof(float)); save(@"enb.last"); }
  else if (b.tag == 7) { save(@"enb.mine"); [b setTitle:@"Đã lưu" forState:UIControlStateNormal]; }
  else if (load(@"enb.mine")) save(@"enb.last");
  else [b setTitle:@"Chưa có bản lưu" forState:UIControlStateNormal];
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
  memcpy(gP, kPre[0], kN * sizeof(float));
  load(@"enb.last");
  NSData *lutData = [NSUserDefaults.standardUserDefaults dataForKey:@"enb.lut"];
  if (lutData) setLut(lutData);
  hookCommandBuffer();
  static ENBUI *ui;
  ui = [ENBUI new];
  dispatch_async(dispatch_get_main_queue(), ^{ [ui install]; });
}
