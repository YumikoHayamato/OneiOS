// GL Probe: why OpenGL ES gets no context in the OneiOS guest (Delta: EAGLContext(api:) = nil, 2026-12-01).
// Each step of the path iOS takes is tried on its own and its result shown on screen and logged ("GLPROBE: ..."):
//   1. the IOKit accelerator OpenGLES looks for (IOAcceleratorES) and its IOGLESBundleName (the kernel publishes
//      AppleMetalGLRenderer, Apple's GL-on-Metal renderer)
//   2. the GL engine and that renderer load (dlopen, from the shared cache)
//   3. Metal: the device, and the renderer's own shader library (default.metallib) through our Metal plug-in
//   4. EAGLContext for ES 1, 2 and 3; with one, glGetString and a draw into a renderbuffer
// What the frameworks print on stderr meanwhile is shown too.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <dlfcn.h>
#import <mach/mach.h>

// IOKit has no headers in the iPhoneOS SDK: the few calls used here
typedef mach_port_t io_object_t;
typedef io_object_t io_service_t;
typedef io_object_t io_registry_entry_t;
extern const mach_port_t kIOMainPortDefault;
CFMutableDictionaryRef IOServiceMatching(const char *name);
io_service_t IOServiceGetMatchingService(mach_port_t main, CFDictionaryRef matching);
kern_return_t IOObjectGetClass(io_object_t object, char name[128]);
CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, uint32_t options);
kern_return_t IOObjectRelease(io_object_t object);

static NSMutableString *gReport;

static void say(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void say(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  [gReport appendFormat:@"%@\n", line];
  NSLog(@"GLPROBE: %@", line);
}

static void probe_iokit(void) {
  say(@"== 1. IOKit");
  for (NSString *name in @[ @"IOAcceleratorES", @"IOAcceleratorESLegacy", @"IOGPU", @"AGXAccelerator" ]) {
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name.UTF8String));
    if (!s) { say(@"%@: none", name); continue; }
    char cls[128] = {0};
    IOObjectGetClass(s, cls);
    NSMutableString *props = [NSMutableString string];
    for (NSString *key in @[ @"IOGLESBundleName", @"IOGLBundleName", @"MetalPluginName", @"MetalPluginClassName", @"IOGLESDriverName" ]) {
      CFTypeRef v = IORegistryEntryCreateCFProperty(s, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
      if (v) { [props appendFormat:@" %@=%@", key, (__bridge id)v]; CFRelease(v); }
    }
    say(@"%@: class %s%@", name, cls, props.length ? props : @" (none of the GL/Metal keys)");
    IOObjectRelease(s);
  }
}

static void probe_dlopen(void) {
  say(@"== 2. loading");
  NSArray *paths = @[ @"/System/Library/Frameworks/OpenGLES.framework/OpenGLES",
                      @"/System/Library/Frameworks/OpenGLES.framework/GLEngine.bundle/GLEngine",
                      @"/System/Library/Extensions/AppleMetalGLRenderer.bundle/AppleMetalGLRenderer" ];
  for (NSString *p in paths) {
    void *h = dlopen(p.UTF8String, RTLD_NOW);
    if (!h) { say(@"%@: dlopen failed: %s", p.lastPathComponent, dlerror()); continue; }
    NSMutableString *syms = [NSMutableString string];
    for (NSString *sym in @[ @"gldCreateDevice", @"gldPopulateRendererInfo", @"gliCreateContextWithShared", @"gliGetPixelFormat" ])
      [syms appendFormat:@" %@:%@", sym, dlsym(h, sym.UTF8String) ? @"yes" : @"no"];
    say(@"%@: loaded;%@", p.lastPathComponent, syms);
  }
}

static void probe_metal(void) {
  say(@"== 3. Metal");
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  if (!dev) { say(@"MTLCreateSystemDefaultDevice: nil"); return; }
  NSMutableString *fam = [NSMutableString string];
  for (int f = MTLGPUFamilyApple1; f <= MTLGPUFamilyApple9; f++) if ([dev supportsFamily:(MTLGPUFamily)f]) [fam appendFormat:@" Apple%d", (int)(f - MTLGPUFamilyApple1 + 1)];
  for (int f = MTLGPUFamilyCommon1; f <= MTLGPUFamilyCommon3; f++) if ([dev supportsFamily:(MTLGPUFamily)f]) [fam appendFormat:@" Common%d", (int)(f - MTLGPUFamilyCommon1 + 1)];
  if ([dev supportsFamily:MTLGPUFamilyMetal3]) [fam appendString:@" Metal3"];
  say(@"device: %@ (%@), families:%@", dev.name, NSStringFromClass([(id)dev class]), fam.length ? fam : @" none");
  NSString *lib = @"/System/Library/Extensions/AppleMetalGLRenderer.bundle/default.metallib";
  NSError *err = nil;
  id<MTLLibrary> l = [dev newLibraryWithURL:[NSURL fileURLWithPath:lib] error:&err];
  if (!l) { say(@"the renderer's default.metallib: refused: %@", err); return; }
  NSArray *names = l.functionNames;
  say(@"the renderer's default.metallib: %lu functions", (unsigned long)names.count);
  NSUInteger ok = 0, bad = 0;
  NSString *firstBad = nil;
  for (NSString *n in names) {
    id<MTLFunction> fn = [l newFunctionWithName:n];
    if (fn) ok++; else { bad++; if (!firstBad) firstBad = n; }
  }
  say(@"its functions: %lu made, %lu refused%@", (unsigned long)ok, (unsigned long)bad, firstBad ? [@", first refused: " stringByAppendingString:firstBad] : @"");
}


static void probe_renderer_path(void) {
  say(@"== 3b. the renderer's own way");
  NSString *bpath = @"/System/Library/Extensions/AppleMetalGLRenderer.bundle";
  NSBundle *byId = [NSBundle bundleWithIdentifier:@"com.apple.opengl.gldrenderermetal"];
  CFBundleRef cfById = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.opengl.gldrenderermetal"));
  NSBundle *byPath = [NSBundle bundleWithPath:bpath];
  say(@"bundle by identifier: %@; CFBundle by identifier: %@", byId ? byId.bundlePath : @"nil", cfById ? @"yes" : @"nil");
  say(@"bundle by path: %@, identifier %@, Info.plist keys %lu, executable %@", byPath ? @"yes" : @"nil", byPath.bundleIdentifier,
      (unsigned long)byPath.infoDictionary.count, byPath.executablePath);
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  for (NSBundle *b in @[ byId ?: (id)NSNull.null, byPath ?: (id)NSNull.null ]) {
    if ((id)b == NSNull.null) continue;
    NSError *err = nil;
    id<MTLLibrary> l = [dev newDefaultLibraryWithBundle:b error:&err];
    say(@"newDefaultLibraryWithBundle(%@): %@", b == byId ? @"by identifier" : @"by path", l ? [NSString stringWithFormat:@"%lu functions", (unsigned long)l.functionNames.count] : err);
  }
  void *h = dlopen("/System/Library/Extensions/AppleMetalGLRenderer.bundle/AppleMetalGLRenderer", RTLD_NOW);
  int (*create)(void **, void *, void *) = h ? (int (*)(void **, void *, void *))dlsym(h, "gldCreateDevice") : NULL;
  if (!create) { say(@"gldCreateDevice: not found"); return; }
  uint8_t st[64] = {0};
  void *gd = NULL;
  int r = create(&gd, NULL, st);
  say(@"gldCreateDevice: returned 0x%x, device %p, status %02x %02x %02x %02x %02x", r, gd, st[0], st[1], st[2], st[3], st[4]);
}

static void probe_eagl(void) {
  say(@"== 4. EAGLContext");
  for (int api = 1; api <= 3; api++) {
    EAGLContext *c = [[EAGLContext alloc] initWithAPI:(EAGLRenderingAPI)api];
    if (!c) { say(@"ES %d: nil", api); continue; }
    [EAGLContext setCurrentContext:c];
    say(@"ES %d: made; renderer %s, version %s, vendor %s", api, glGetString(GL_RENDERER), glGetString(GL_VERSION), glGetString(GL_VENDOR));
    if (api >= 2) {
      GLuint fb = 0, rb = 0;
      glGenFramebuffers(1, &fb); glBindFramebuffer(GL_FRAMEBUFFER, fb);
      glGenRenderbuffers(1, &rb); glBindRenderbuffer(GL_RENDERBUFFER, rb);
      glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8_OES, 64, 64);
      glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
      GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
      glClearColor(1, 0, 0.5f, 1); glClear(GL_COLOR_BUFFER_BIT);
      GLubyte px[4] = {0};
      glReadPixels(32, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
      say(@"ES %d: framebuffer 0x%04x, clear read back %d %d %d %d (want 255 0 127 255), error 0x%04x", api, st, px[0], px[1], px[2], px[3], glGetError());
    }
    [EAGLContext setCurrentContext:nil];
  }
}

@interface ProbeVC : UIViewController
@end
@implementation ProbeVC
- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;
  UITextView *t = [[UITextView alloc] initWithFrame:self.view.bounds];
  t.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  t.editable = NO;
  t.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
  t.textContainerInset = UIEdgeInsetsMake(60, 8, 30, 8);
  [self.view addSubview:t];
  gReport = [NSMutableString stringWithString:@"GL Probe\n\n"];
  // the frameworks' own complaints go to stderr: catch them in a file and show them after
  NSString *errPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"glprobe-stderr.txt"];
  int saved = dup(STDERR_FILENO);
  FILE *f = freopen(errPath.fileSystemRepresentation, "w", stderr);
  probe_iokit();
  probe_dlopen();
  probe_metal();
  probe_renderer_path();
  probe_eagl();
  fflush(stderr);
  if (f && saved >= 0) { dup2(saved, STDERR_FILENO); close(saved); }
  NSString *errs = [NSString stringWithContentsOfFile:errPath encoding:NSUTF8StringEncoding error:nil];
  say(@"== stderr meanwhile\n%@", errs.length ? errs : @"(nothing)");
  t.text = gReport;
}
@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
  self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
  self.window.rootViewController = [ProbeVC new];
  [self.window makeKeyAndVisible];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts { return YES; }
@end

int main(int argc, char *argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
  }
}
