#include <fcntl.h>
// GL Probe: why OpenGL ES gets no context in the OneiOS guest (Delta: EAGLContext(api:) = nil, 2026-12-01).
// Each step of the path iOS takes is tried on its own and its result shown on screen and logged ("GLPROBE: ..."):
//   1. the IOKit accelerator OpenGLES looks for (IOAcceleratorES) and its IOGLESBundleName (the kernel publishes
//      AppleMetalGLRenderer, Apple's GL-on-Metal renderer)
//   2. the GL engine and that renderer load (dlopen, from the shared cache)
//   3. Metal: the device, and the renderer's own shader library (default.metallib) through our Metal plug-in
//   4. EAGLContext for ES 1, 2 and 3; with one, glGetString and a draw into a renderbuffer
// What the frameworks print on stderr meanwhile is shown too.
// v15 (2026-12-04, after run-gl5: the games stopped at a triangle fan): fans and a line loop in section 8.
// v13 (2026-12-04, after run-gl2: two cocos2d games black with nothing reaching the plug-in): section 10, a cocos2d game's
// setup in six variants.
// v12 (2026-12-04, after run-gl1c: Delta's picture upside down): which way up each kind of target is (the layer's drawable,
// a texture, by a varying and by gl_FragCoord), and Core Image drawn into a GLKView as Delta draws (section 9).
// v11 (2026-12-04, with the plug-in's NativeMetal 0015): whether each GL IR came back as the plug-in's own function, the
// module the system's converter makes of it (glprobe-ir-N.ll), and three more programs drawn and read back (section 8).
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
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
  // v5: each line on disk as soon as it is made, so a crash still leaves how far the probe got
  static int fd = -2;
  if (fd == -2) fd = open("/private/var/mobile/Library/Logs/glprobe.txt", O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd >= 0) { const char *u = [line stringByAppendingString:@"\n"].UTF8String; write(fd, u, strlen(u)); fsync(fd); }
}

// v6: the GL renderer's Metal calls that the plug-in lacks. NativeMetal answers a selector it does not implement with
// zero (NBObject / the device: methodSignatureForSelector: + forwardInvocation: answerMissing), so a nil queue made
// gldCreateContext fail: GLDContextRec::initWithShareGroup asks [device newCommandQueueWithDescriptor:] (isOpenGLQueue
// YES, maxCommandBufferCount 8) and returns false on nil (10016). Here: each forwarded selector is logged once, and
// the missing queue call is added to the device's class as newCommandQueue (what the plug-in must get).
static NSMutableSet *gMissing;
static void (*gOrigForward[4])(id, SEL, NSInvocation *);
static Class gForwardClass[4];
static int gForwardCount;
static void log_forward(id self, SEL cmd, NSInvocation *inv) {
  NSString *name = [NSString stringWithFormat:@"-[%@ %@]", NSStringFromClass(object_getClass(self)), NSStringFromSelector(inv.selector)];
  @synchronized(gMissing) {
    if (![gMissing containsObject:name]) { [gMissing addObject:name]; say(@"  missing in the plug-in: %@", name); }
  }
  for (Class c = object_getClass(self); c; c = class_getSuperclass(c))
    for (int i = 0; i < gForwardCount; i++)
      if (gForwardClass[i] == c) { gOrigForward[i](self, cmd, inv); return; }
}
static void hook_forward(NSString *className) {
  Class c = NSClassFromString(className);
  Method m = c ? class_getInstanceMethod(c, @selector(forwardInvocation:)) : NULL;
  if (!m || gForwardCount == 4) { say(@"%@: no forwardInvocation: to watch", className); return; }
  // only the class's own method (not one it inherits): class_replaceMethod on the class itself
  IMP old = class_replaceMethod(c, @selector(forwardInvocation:), (IMP)log_forward, method_getTypeEncoding(m));
  if (!old) old = method_getImplementation(m);
  gForwardClass[gForwardCount] = c; gOrigForward[gForwardCount++] = (void (*)(id, SEL, NSInvocation *))old;
  say(@"%@: missing selectors are logged", className);
}
static id queue_with_descriptor(id self, SEL cmd, id desc) {
  (void)cmd; (void)desc;
  return ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("newCommandQueue"));
}
// v9: GL shaders (anything drawn with a program: the v8 triangle, Delta's quad) reach Metal as
// -[MTLDevice newFunctionWithGLESIR:inputsDescription:functionType:], which the plug-in does not implement: the
// inherited _MTLDevice one (_newFunctionWithGLIR) sends the GL IR to the compiler. Each call is logged here (where the
// IMP lives, the IR's size and first bytes, the inputs description, what came back), and the first few IRs are saved
// next to the report (glprobe-ir-N.bin / .txt) to see their format. Pipeline creation is logged the same way.
#import <dlfcn.h>
static id (*gOrigGLESIR)(id, SEL, const void *, id, NSUInteger);
static id (*gOrigPipeline)(id, SEL, id, NSUInteger, id *, NSError **);
static int gIRCount;
static NSString *where(IMP imp) {
  Dl_info info; if (!imp || !dladdr((void *)imp, &info)) return @"?";
  return [NSString stringWithFormat:@"%s", info.dli_fname ? strrchr(info.dli_fname, '/') + 1 : "?"];
}
static NSString *head(NSData *d) {
  NSMutableString *s = [NSMutableString string]; const uint8_t *b = d.bytes;
  for (NSUInteger i = 0; i < MIN(d.length, (NSUInteger)24); i++) [s appendFormat:@"%02x", b[i]];
  return s;
}
// v10: the IR is NOT an object (v9 crashed messaging it): Apple's _newFunctionWithGLIR reads a uint32 length at the
// pointer and hashes length + 4 bytes; the inputs description is a dispatch_data. The function it returns is Apple's
// _MTLFunctionInternal over MTLLibraryDataWithGLIR, which the plug-in's pipeline creation refuses ("foreign function").
// v11: the module the system's own converter makes of an IR, as LLVM text: libGLVMPlugin's oglCodeGenServiceGenerateIR
// (llvm::LLVMContext &, bytes after the length, length), the call MTLCompiler makes for these bytes and the one the
// plug-in makes since NativeMetal 0015. The LLVM it links is found through its own handle. Only a recorded stream (tag
// 3, what a GLSL program is) is tried. The text is what the plug-in's translator has to take: saved beside the IR
// (glprobe-ir-N.ll), so a program the plug-in refuses can be compiled on the build machine.
static NSString *ir_module_text(const void *ir) {
  static void *(*generate)(void *, const void *, size_t);
  static void *(*context_create)(void);
  static void (*context_dispose)(void *);
  static void (*module_dispose)(void *);
  static char *(*print)(void *);
  static void (*dispose_message)(char *);
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    void *h = dlopen("/System/Library/Frameworks/OpenGLES.framework/libGLVMPlugin.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!h) { say(@"  converter: libGLVMPlugin.dylib does not load: %s", dlerror()); return; }
    generate = (void *(*)(void *, const void *, size_t))dlsym(h, "oglCodeGenServiceGenerateIR");
    context_create = (void *(*)(void))dlsym(h, "LLVMContextCreate");
    context_dispose = (void (*)(void *))dlsym(h, "LLVMContextDispose");
    module_dispose = (void (*)(void *))dlsym(h, "LLVMDisposeModule");
    print = (char *(*)(void *))dlsym(h, "LLVMPrintModuleToString");
    dispose_message = (void (*)(char *))dlsym(h, "LLVMDisposeMessage");
    say(@"  converter: oglCodeGenServiceGenerateIR %@, LLVMContextCreate %@, LLVMPrintModuleToString %@", generate ? @"found" : @"MISSING",
        context_create ? @"found" : @"MISSING", print ? @"found" : @"MISSING");
  });
  if (!generate || !context_create || !context_dispose || !module_dispose || !print || !dispose_message) return nil;
  uint32_t len = 0, tag = 0;
  memcpy(&len, ir, 4);
  if (len < 8) return nil;
  memcpy(&tag, (const uint8_t *)ir + 4, 4);
  // v14: ES 1's fixed-function states too (tags 1 and 2), not only a GLSL program's stream (tag 3)
  if (!(tag == 3 && len >= 28) && tag != 1 && tag != 2) return nil;
  void *context = context_create();
  if (!context) return nil;
  NSString *text = nil;
  void *module = generate(context, (const uint8_t *)ir + 4, len);
  if (module) {
    char *listing = print(module);
    if (listing) { text = [NSString stringWithUTF8String:listing] ?: [NSString stringWithCString:listing encoding:NSISOLatin1StringEncoding]; dispose_message(listing); }
    module_dispose(module);
  }
  context_dispose(context);
  return text;
}
static id log_glesir(id self, SEL cmd, const void *ir, id inputs, NSUInteger type) {
  int n = gIRCount++;
  uint32_t len = ir ? *(const uint32_t *)ir : 0;
  NSData *data = ir ? [NSData dataWithBytes:ir length:(NSUInteger)len + 4] : nil;
  size_t inLen = inputs ? dispatch_data_get_size((dispatch_data_t)inputs) : 0;
  NSString *base = [NSString stringWithFormat:@"/private/var/mobile/Library/Logs/glprobe-ir-%d", n];
  // v11: the IR and a line are on disk BEFORE the device is asked: the plug-in converts the IR inside this call since
  // NativeMetal 0015 (the system's converter, never run there before), and a crash in it must leave both
  if (n < 64) {
    [data writeToFile:[base stringByAppendingString:@".bin"] atomically:YES];
    if (inputs) {
      NSMutableData *in = [NSMutableData data];
      dispatch_data_apply((dispatch_data_t)inputs, ^bool(dispatch_data_t r, size_t o, const void *buf, size_t sz) { (void)r; (void)o; [in appendBytes:buf length:sz]; return true; });
      [in writeToFile:[base stringByAppendingString:@".inputs"] atomically:YES];
    }
  }
  if (n < 64)
    say(@"  GLESIR #%d: type %lu, IR %u bytes, head %@, inputs %zu bytes; asking the device", n, (unsigned long)type, len,
        head([data subdataWithRange:NSMakeRange(4, MIN((NSUInteger)len, (NSUInteger)24))]), inLen);
  id fn = gOrigGLESIR ? gOrigGLESIR(self, cmd, ir, inputs, type) : nil;
  // NBFunction is the plug-in's own (the program was converted and a pipeline can take it); _MTLFunctionInternal is
  // Apple's, which the plug-in's pipelines refuse
  if (n < 64)
    say(@"  GLESIR #%d: returned %@%@", n, fn ? NSStringFromClass([fn class]) : @"nil",
        [fn isKindOfClass:NSClassFromString(@"NBFunction")] ? @" (the plug-in's: converted)" : fn ? @" (NOT the plug-in's)" : @"");
  if (n < 64) {
    [[NSString stringWithFormat:@"type %lu\nIR %u bytes\ninputs %zu bytes\nreturned %@\n", (unsigned long)type, len, inLen, fn]
        writeToFile:[base stringByAppendingString:@".txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    // the probe's own call of the system's converter, after the device's answer: a crash here is the converter's with the
    // IR as GLEngine wrote it (the plug-in respells two of its strings first)
    say(@"  GLESIR #%d: asking the system's converter for the module", n);
    NSString *module = ir ? ir_module_text(ir) : nil;
    if (module) [module writeToFile:[base stringByAppendingString:@".ll"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    say(@"  GLESIR #%d: the system's converter %@", n, module ? [NSString stringWithFormat:@"made a module (%lu characters of LLVM text, glprobe-ir-%d.ll)", (unsigned long)module.length, n] : @"made no module text");
  }
  return fn;
}
static id log_pipeline(id self, SEL cmd, id desc, NSUInteger options, id *reflection, NSError **error) {
  __autoreleasing NSError *e = nil;
  id p = gOrigPipeline ? gOrigPipeline(self, cmd, desc, options, reflection, error ? error : &e) : nil;
  if (!p) say(@"  pipeline refused: %@ (vertex %@, fragment %@)", (error ? *error : e), [desc valueForKey:@"vertexFunction"], [desc valueForKey:@"fragmentFunction"]);
  return p;
}
static void hook_gl_shaders(Class dc) {
  if (!dc) return;
  SEL s = sel_registerName("newFunctionWithGLESIR:inputsDescription:functionType:");
  Method m = class_getInstanceMethod(dc, s);
  say(@"newFunctionWithGLESIR: %@ (in %@)", m ? @"answered" : @"NOT answered", m ? where(method_getImplementation(m)) : @"-");
  if (m) {
    gOrigGLESIR = (id (*)(id, SEL, const void *, id, NSUInteger))method_getImplementation(m);
    if (!class_addMethod(dc, s, (IMP)log_glesir, method_getTypeEncoding(m))) method_setImplementation(m, (IMP)log_glesir);
  }
  SEL p = sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:");
  Method pm = class_getInstanceMethod(dc, p);
  say(@"newRenderPipelineStateWithDescriptor:options:reflection:error: in %@", pm ? where(method_getImplementation(pm)) : @"-");
  if (pm) {
    gOrigPipeline = (id (*)(id, SEL, id, NSUInteger, id *, NSError **))method_getImplementation(pm);
    if (!class_addMethod(dc, p, (IMP)log_pipeline, method_getTypeEncoding(pm))) method_setImplementation(pm, (IMP)log_pipeline);
  }
}
static void patch_plugin(void) {
  say(@"== 0. the plug-in, patched here (v6)");
  gMissing = [NSMutableSet set];
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  NSString *devClass = dev ? NSStringFromClass([(id)dev class]) : @"NativeBridgeMetalDevice";
  hook_forward(devClass);
  hook_forward(@"NBObject");
  Class dc = NSClassFromString(devClass);
  SEL q = sel_registerName("newCommandQueueWithDescriptor:");
  // v7: the device class is made from _MTLDevice (objc_allocateClassPair + NBDeviceMethods), whose own
  // newCommandQueueWithDescriptor: answers nil here: the class's own method is what counts, not an inherited one
  BOOL inherited = dc && class_getInstanceMethod(dc, q) != NULL;
  BOOL added = dc && class_addMethod(dc, q, (IMP)queue_with_descriptor, "@@:@");
  say(@"%@ newCommandQueueWithDescriptor: %@%@", devClass, added ? @"added (newCommandQueue)" : @"its own already (the plug-in has the fix)",
      inherited ? @", over an inherited one" : @"");
  hook_gl_shaders(dc);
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


// v3: EAGLContext's own call, made here with the same arguments (OpenGLES 24.0.2, read from its code):
//   sharegroup = [EAGLSharegroup alloc] init: its _private holds { ?, int kind @+8 (1: the GL engine), pixel format @+0x10,
//   shared state @+0x18 }; then gli_plugin+0x30 = GLEngine's gliCreateContextWithShared(&ctx, pixel format, shared state,
//   &buf[0x28], &buf[0x2088], mode) with buf = calloc(0x40e8) and mode 0x10 / 0x20 / 0x40 for ES 1 / 2 / 3.
// v5: gliQueryRendererInfo(&info, display mask) (GLEngine 0x...3aa8: x0 the out pointer, w1 the mask tested against each
// renderer's +0x14): a list of 0x88-byte entries linked by +0; 0 with info NULL when no renderer has the mask.
static void query_renderers(void *h, uint32_t mask) {
  int (*query)(void **, uint32_t) = (int (*)(void **, uint32_t))dlsym(h, "gliQueryRendererInfo");
  if (!query) { say(@"gliQueryRendererInfo: not found"); return; }
  void *ri = NULL;
  int r = query(&ri, mask);
  int n = 0;
  for (uint32_t *e = ri; e && n < 8; e = *(uint32_t **)e, n++) {
    NSMutableString *w = [NSMutableString string];
    for (int k = 2; k < 34; k++) [w appendFormat:@" %x", e[k]];
    say(@"  renderer %d:%@", n, w);
  }
  say(@"gliQueryRendererInfo(0x%08x): returned %d, %d renderer(s)", mask, r, n);
}

static void probe_gli(void) {
  say(@"== 4b. the GL engine's context call");
  Class sgc = NSClassFromString(@"EAGLSharegroup");
  Ivar iv = sgc ? class_getInstanceVariable(sgc, "_private") : NULL;
  if (!iv) { say(@"EAGLSharegroup._private: not found"); return; }
  // -[EAGLSharegroup init] is an empty stub that returns nothing usable: EAGLContext makes it with initWithAPI:sharedWithCompute:
  id sg = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)([sgc alloc], sel_registerName("initWithAPI:sharedWithCompute:"), 2, nil);
  uint8_t *priv = sg ? *(uint8_t **)((uint8_t *)(__bridge void *)sg + ivar_getOffset(iv)) : NULL;
  if (!priv) { say(@"sharegroup: %@, private NULL", sg); return; }
  int kind = *(int *)(priv + 8);
  void *pf = *(void **)(priv + 0x10), *shared = *(void **)(priv + 0x18);
  say(@"sharegroup: kind %d (1 = GL engine), pixel format %p, shared state %p", kind, pf, shared);
  void *h = dlopen("/System/Library/Frameworks/OpenGLES.framework/GLEngine.bundle/GLEngine", RTLD_NOW);
  int (*cws)(void **, void *, void *, void *, void *, uint32_t) = h ? (int (*)(void **, void *, void *, void *, void *, uint32_t))dlsym(h, "gliCreateContextWithShared") : NULL;
  if (!cws) { say(@"gliCreateContextWithShared: not found"); return; }
  const uint32_t modes[3] = { 0x10, 0x20, 0x40 };
  for (int api = 1; api <= 3; api++) {
    uint8_t *buf = calloc(1, 0x40e8);
    void **ctx = (void **)(buf + 0x20);
    int r = cws(ctx, pf, shared, buf + 0x28, buf + 0x2088, modes[api - 1]);
    say(@"ES %d: gliCreateContextWithShared returned %d (0x%x), context %p%@", api, r, r, *ctx,
        r == 10015 ? @" (bad code module)" : r == 10002 ? @" (bad pixel format)" : r == 10003 ? @" (bad renderer info)" : r == 10016 ? @" (bad alloc)" : r == 10008 ? @" (bad value)" : @"");
    // the buffer is left: a made context points into it
  }
  query_renderers(h, 0xffffffffu);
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


// v4: eagl_init's pixel format, asked of GLEngine by hand (OpenGLES 24.0.2): gliChoosePixelFormat(&pf, attribs) with
// attribs { 4, 8,32, 12,24, 13,8, 7, 0... } (colour 32, depth 24, stencil 8); then one attribute at a time. Run after
// the EAGLContext tries, which made eagl_init initialise the library (gliInitializeLibrary, display mask 0x40000000).
static void probe_pixel_formats(void) {
  say(@"== 5. pixel formats (GLEngine)");
  void *h = dlopen("/System/Library/Frameworks/OpenGLES.framework/GLEngine.bundle/GLEngine", RTLD_NOW);
  int (*choose)(void **, const uint32_t *) = h ? (int (*)(void **, const uint32_t *))dlsym(h, "gliChoosePixelFormat") : NULL;
  if (h) { query_renderers(h, 0x40000000u); query_renderers(h, 0x80000000u); query_renderers(h, 0xffffffffu); }
  if (!choose) { say(@"gliChoosePixelFormat: not found"); return; }
  struct { const char *name; uint32_t a[12]; } tries[] = {
    { "eagl_init's own", { 4, 8, 32, 12, 24, 13, 8, 7, 0 } },
    { "none", { 0 } },
    { "flag 4 only", { 4, 0 } },
    { "colour 32", { 8, 32, 0 } },
    { "depth 24", { 12, 24, 0 } },
    { "stencil 8", { 13, 8, 0 } },
    { "flag 7 only", { 7, 0 } },
    { "colour + depth", { 8, 32, 12, 24, 0 } },
    { "depth + stencil", { 12, 24, 13, 8, 0 } },
    { "depth 32 + stencil 8", { 12, 32, 13, 8, 0 } },
  };
  for (unsigned i = 0; i < sizeof tries / sizeof tries[0]; i++) {
    void *pf = NULL;
    int r = choose(&pf, tries[i].a);
    say(@"choose(%s): returned %d, pixel format %p", tries[i].name, r, pf);
  }
}

// v8: the on-screen path (Delta: the game view stays black although an offscreen draw reads back right). A CAEAGLLayer
// view (what GLKView and Delta's game view sit on): renderbufferStorage:fromDrawable:, a clear plus a drawn triangle
// (a shader program: the renderer's pipeline path), read back, then presentRenderbuffer:; a few frames from a display
// link, each one's GL error logged. The square should show magenta with a green triangle, top right.
#import <QuartzCore/QuartzCore.h>
#import <GLKit/GLKit.h>
#import <CoreImage/CoreImage.h>
@interface EAGLView : UIView
@end
@implementation EAGLView
+ (Class)layerClass { return [CAEAGLLayer class]; }
@end
static GLuint compile(GLenum kind, const char *src) {
  GLuint s = glCreateShader(kind); glShaderSource(s, 1, &src, NULL); glCompileShader(s);
  GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
  if (!ok) { char log[512] = {0}; glGetShaderInfoLog(s, sizeof log, NULL, log); say(@"  shader %s: not compiled: %s", kind == GL_VERTEX_SHADER ? "vertex" : "fragment", log); }
  return s;
}
@interface OnScreen : NSObject
@property(nonatomic, strong) EAGLContext *context;
@property(nonatomic, strong) EAGLView *view;
@property(nonatomic, strong) CADisplayLink *link;
@property(nonatomic) GLuint fb, rb, program;
@property(nonatomic) int frames;
@end
@implementation OnScreen
- (void)startIn:(UIView *)parent {
  say(@"== 6. on screen (v8): CAEAGLLayer");
  self.view = [[EAGLView alloc] initWithFrame:CGRectMake(parent.bounds.size.width - 170, 70, 150, 150)];
  self.view.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
  [parent addSubview:self.view];
  CAEAGLLayer *layer = (CAEAGLLayer *)self.view.layer;
  layer.opaque = YES; layer.contentsScale = UIScreen.mainScreen.scale;
  layer.drawableProperties = @{kEAGLDrawablePropertyRetainedBacking: @NO, kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8};
  self.context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
  if (!self.context || ![EAGLContext setCurrentContext:self.context]) { say(@"on screen: no ES 2 context"); return; }
  GLuint fb, rb; glGenFramebuffers(1, &fb); glBindFramebuffer(GL_FRAMEBUFFER, fb);
  glGenRenderbuffers(1, &rb); glBindRenderbuffer(GL_RENDERBUFFER, rb);
  BOOL stored = [self.context renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
  GLint w = 0, h = 0, fmt = 0;
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &fmt);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
  say(@"renderbufferStorage:fromDrawable: %@, %dx%d format 0x%04x, framebuffer 0x%04x, error 0x%04x", stored ? @"yes" : @"NO", w, h, fmt,
      glCheckFramebufferStatus(GL_FRAMEBUFFER), glGetError());
  self.fb = fb; self.rb = rb;
  GLuint p = glCreateProgram();
  glAttachShader(p, compile(GL_VERTEX_SHADER, "attribute vec2 pos; void main() { gl_Position = vec4(pos, 0.0, 1.0); }"));
  glAttachShader(p, compile(GL_FRAGMENT_SHADER, "precision mediump float; void main() { gl_FragColor = vec4(0.0, 1.0, 0.0, 1.0); }"));
  glBindAttribLocation(p, 0, "pos"); glLinkProgram(p);
  GLint linked = 0; glGetProgramiv(p, GL_LINK_STATUS, &linked);
  say(@"program: %@, error 0x%04x", linked ? @"linked" : @"NOT linked", glGetError());
  self.program = p;
  [self frame:YES];
  self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
  [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)frame:(BOOL)report {
  [EAGLContext setCurrentContext:self.context];
  glBindFramebuffer(GL_FRAMEBUFFER, self.fb); glBindRenderbuffer(GL_RENDERBUFFER, self.rb);
  GLint w = 0, h = 0;
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
  glViewport(0, 0, w, h);
  glClearColor(1, 0, 1, 1); glClear(GL_COLOR_BUFFER_BIT);
  static const GLfloat tri[] = {-0.6f, -0.6f, 0.6f, -0.6f, 0.0f, 0.6f};
  glUseProgram(self.program);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, tri); glEnableVertexAttribArray(0);
  glDrawArrays(GL_TRIANGLES, 0, 3);
  GLenum drawn = glGetError();
  if (report) {
    GLubyte corner[4] = {0}, middle[4] = {0};
    glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, corner);
    glReadPixels(w / 2, h / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, middle);
    say(@"frame 0: draw error 0x%04x; read back corner %d %d %d %d (want 255 0 255 255), middle %d %d %d %d (want 0 255 0 255)",
        drawn, corner[0], corner[1], corner[2], corner[3], middle[0], middle[1], middle[2], middle[3]);
    // v12: which way up, in GL's own rows (row 0 at the bottom): the triangle's base is low, its apex high, so a point left
    // of the middle is green a quarter of the way up and magenta three quarters up. ON SCREEN THE APEX MUST POINT UP.
    GLubyte low[4] = {0}, high[4] = {0};
    glReadPixels(w * 3 / 10, h / 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, low);
    glReadPixels(w * 3 / 10, h * 3 / 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, high);
    say(@"frame 0: which way up (the layer's drawable, read back): low %d %d %d (want green 0 255 0), high %d %d %d (want magenta 255 0 255): %@; on screen the triangle's apex must point UP",
        low[0], low[1], low[2], high[0], high[1], high[2], low[1] > 200 && high[1] < 50 ? @"RIGHT" : @"WRONG (upside down in GL's rows)");
  }
  BOOL presented = [self.context presentRenderbuffer:GL_RENDERBUFFER];
  GLenum after = glGetError();
  if (report || !presented || after || drawn) say(@"frame %d: presentRenderbuffer %@, error after 0x%04x (draw 0x%04x)", self.frames, presented ? @"yes" : @"NO", after, drawn);
  self.frames++;
}
- (void)tick {
  [self frame:NO];
  if (self.frames == 120) { say(@"on screen: 120 frames presented; is the square magenta with a green triangle?"); [self.link invalidate]; }
}
@end

// v8: GLKView, the class GLKit games and many emulators draw in (its own framebuffer from the layer, display)
@interface GLKProbe : NSObject <GLKViewDelegate>
@property(nonatomic) int draws;
@end
@implementation GLKProbe
- (void)glkView:(GLKView *)view drawInRect:(CGRect)rect {
  glClearColor(0, 0.5f, 1, 1); glClear(GL_COLOR_BUFFER_BIT);
  if (self.draws++ == 0) {
    GLubyte px[4] = {0}; glReadPixels(4, 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    say(@"GLKView: drawInRect %dx%d, framebuffer 0x%04x, read back %d %d %d %d (want 0 127 255 255), error 0x%04x", (int)view.drawableWidth,
        (int)view.drawableHeight, glCheckFramebufferStatus(GL_FRAMEBUFFER), px[0], px[1], px[2], px[3], glGetError());
  }
}
@end
// v11: programs beyond the triangle, each drawn over a 64x64 texture and read back: uniforms (a colour and a matrix), a
// varying with a texture lookup, and discard. Each is two more GL IRs for the plug-in (saved as above, with the module the
// system's converter makes of them), and a pipeline it makes or refuses ("pipeline refused" above, with its reason).
static void probe_programs(void) {
  say(@"== 8. programs (v11): uniforms, a varying and a texture, discard");
  EAGLContext *c = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
  if (!c || ![EAGLContext setCurrentContext:c]) { say(@"programs: no ES 2 context"); return; }
  GLuint fb = 0, target = 0, source = 0;
  glGenFramebuffers(1, &fb); glBindFramebuffer(GL_FRAMEBUFFER, fb);
  glGenTextures(1, &target); glBindTexture(GL_TEXTURE_2D, target);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 64, 64, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, target, 0);
  static const GLubyte yellow[16] = {255, 255, 0, 255, 255, 255, 0, 255, 255, 255, 0, 255, 255, 255, 0, 255};
  glGenTextures(1, &source); glBindTexture(GL_TEXTURE_2D, source);
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, yellow);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  say(@"programs: framebuffer over a 64x64 texture 0x%04x, error 0x%04x", glCheckFramebufferStatus(GL_FRAMEBUFFER), glGetError());
  static const char *const vsMatrix = "attribute vec2 pos; uniform mat4 m; void main() { gl_Position = m * vec4(pos, 0.0, 1.0); }";
  static const char *const vsVarying = "attribute vec2 pos; varying vec2 uv; void main() { uv = pos * 0.5 + 0.5; gl_Position = vec4(pos, 0.0, 1.0); }";
  static const struct { const char *name; int varying; const char *fs; GLubyte left[4], right[4]; } variants[] = {
    {"uniform colour and matrix", 0, "precision mediump float; uniform vec4 c; void main() { gl_FragColor = c; }", {0, 0, 255, 255}, {0, 0, 255, 255}},
    {"varying and texture", 1, "precision mediump float; varying vec2 uv; uniform sampler2D t; void main() { gl_FragColor = texture2D(t, uv); }", {255, 255, 0, 255}, {255, 255, 0, 255}},
    // v12: which way up a texture target is: red grows with the row, by the varying and by gl_FragCoord
    {"rows by a varying", 1, "precision mediump float; varying vec2 uv; void main() { gl_FragColor = vec4(uv.y, 0.0, 1.0, 1.0); }", {32, 0, 255, 255}, {223, 0, 255, 255}},
    {"rows by gl_FragCoord", 1, "precision mediump float; void main() { gl_FragColor = vec4(gl_FragCoord.y / 64.0, 0.0, 1.0, 1.0); }", {32, 0, 255, 255}, {223, 0, 255, 255}},
    {"discard", 1, "precision mediump float; varying vec2 uv; void main() { if (uv.x < 0.5) discard; gl_FragColor = vec4(1.0); }", {255, 0, 255, 255}, {255, 255, 255, 255}},
  };
  static const GLfloat quad[] = {-1, -1, 1, -1, -1, 1, 1, 1};
  static const GLfloat identity[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
  for (size_t i = 0; i < sizeof variants / sizeof variants[0]; i++) {
    GLuint p = glCreateProgram();
    glAttachShader(p, compile(GL_VERTEX_SHADER, variants[i].varying ? vsVarying : vsMatrix));
    glAttachShader(p, compile(GL_FRAGMENT_SHADER, variants[i].fs));
    glBindAttribLocation(p, 0, "pos"); glLinkProgram(p);
    GLint linked = 0; glGetProgramiv(p, GL_LINK_STATUS, &linked);
    if (!linked) { say(@"program \"%s\": NOT linked, error 0x%04x", variants[i].name, glGetError()); continue; }
    glUseProgram(p);
    GLint m = glGetUniformLocation(p, "m"), colour = glGetUniformLocation(p, "c"), sampler = glGetUniformLocation(p, "t");
    if (m >= 0) glUniformMatrix4fv(m, 1, GL_FALSE, identity);
    if (colour >= 0) glUniform4f(colour, 0, 0, 1, 1);
    if (sampler >= 0) glUniform1i(sampler, 0);
    glActiveTexture(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, source);
    glViewport(0, 0, 64, 64);
    glClearColor(1, 0, 1, 1); glClear(GL_COLOR_BUFFER_BIT);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, quad); glEnableVertexAttribArray(0);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    GLenum drawn = glGetError();
    GLubyte left[4] = {0}, right[4] = {0};
    // the "rows" programs are read at a low and a high row of one column (their "left" is the low row, "right" the high)
    BOOL rows = !strncmp(variants[i].name, "rows", 4);
    glReadPixels(rows ? 32 : 8, rows ? 8 : 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, left);
    glReadPixels(rows ? 32 : 56, rows ? 56 : 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, right);
    BOOL ok = YES;
    for (int c = 0; c < 4; c++) ok = ok && abs(left[c] - variants[i].left[c]) <= 6 && abs(right[c] - variants[i].right[c]) <= 6;
    say(@"program \"%s\": draw error 0x%04x; read back left %d %d %d %d (want %d %d %d %d), right %d %d %d %d (want %d %d %d %d): %@",
        variants[i].name, drawn, left[0], left[1], left[2], left[3], variants[i].left[0], variants[i].left[1], variants[i].left[2], variants[i].left[3],
        right[0], right[1], right[2], right[3], variants[i].right[0], variants[i].right[1], variants[i].right[2], variants[i].right[3],
        ok ? @"RIGHT" : @"WRONG");
    glDeleteProgram(p);
  }
  // v15: GL_TRIANGLE_FAN and GL_LINE_LOOP, which the renderer hands Metal as private primitive types (6 and 5; run-gl5:
  // "primitive 6 is not a Metal value", the whole command buffer refused, Geometry Dash stopped at its loading bar).
  // A fan of four corners must cover both triangles (a corner of each is read); a loop's closing edge must be drawn.
  {
    GLuint p = glCreateProgram();
    glAttachShader(p, compile(GL_VERTEX_SHADER, "attribute vec2 pos; void main() { gl_Position = vec4(pos, 0.0, 1.0); }"));
    glAttachShader(p, compile(GL_FRAGMENT_SHADER, "precision mediump float; void main() { gl_FragColor = vec4(0.0, 1.0, 1.0, 1.0); }"));
    glBindAttribLocation(p, 0, "pos"); glLinkProgram(p);
    glUseProgram(p);
    static const GLfloat corners[] = {-1, -1, 1, -1, 1, 1, -1, 1};          // a fan: (0 1 2) lower right, (0 2 3) upper left
    static const GLfloat square[] = {-0.5f, -0.5f, 0.5f, -0.5f, 0.5f, 0.5f, -0.5f, 0.5f};   // a loop: its closing edge is the left one, x = 16
    static const GLushort order[] = {0, 1, 2, 3};
    glViewport(0, 0, 64, 64);
    glEnableVertexAttribArray(0);
    for (int kind = 0; kind < 3; kind++) {
      glClearColor(1, 0, 1, 1); glClear(GL_COLOR_BUFFER_BIT);
      glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, kind == 2 ? square : corners);
      if (kind == 0) glDrawArrays(GL_TRIANGLE_FAN, 0, 4);
      else if (kind == 1) glDrawElements(GL_TRIANGLE_FAN, 4, GL_UNSIGNED_SHORT, order);
      else glDrawArrays(GL_LINE_LOOP, 0, 4);
      GLenum drawn = glGetError();
      GLubyte a[4] = {0}, b[4] = {0};
      BOOL ok;
      if (kind < 2) {
        glReadPixels(60, 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, a); glReadPixels(4, 60, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, b);
        ok = a[0] < 12 && a[1] > 240 && b[0] < 12 && b[1] > 240;
      } else {
        // the left edge somewhere in columns 15 to 17 at mid height, and the middle untouched
        GLubyte edge[12] = {0};
        glReadPixels(15, 32, 3, 1, GL_RGBA, GL_UNSIGNED_BYTE, edge); glReadPixels(32, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, b);
        int found = edge[0] < 12 ? 0 : edge[4] < 12 ? 1 : 2;
        memcpy(a, edge + 4 * found, 4);
        ok = a[0] < 12 && a[1] > 240 && b[0] > 240 && b[1] < 12;
      }
      say(@"program \"%s\": draw error 0x%04x; read back %d %d %d (want 0 255 255) and %d %d %d (want %s): %@",
          kind == 0 ? "triangle fan, glDrawArrays" : kind == 1 ? "triangle fan, glDrawElements" : "line loop, glDrawArrays",
          drawn, a[0], a[1], a[2], b[0], b[1], b[2], kind < 2 ? "0 255 255" : "255 0 255", ok ? @"RIGHT" : @"WRONG");
    }
    glDeleteProgram(p);
  }
  glDeleteFramebuffers(1, &fb); glDeleteTextures(1, &target); glDeleteTextures(1, &source);
  [EAGLContext setCurrentContext:nil];
}
// v12: Core Image into a GLKView, the way Delta draws its game picture (CIContext over the EAGLContext, drawImage:inRect:
// fromRect: in the view's draw call), which came out upside down on the phone (run-gl1c). The image is red in its top half and
// blue in its bottom half. Read back in GL's rows (row 0 at the bottom) the top is red; ON SCREEN THE RED HALF MUST BE ON TOP.
// The plug-in now mirrors the renderer's passes that ask to be drawn inverted (yInvert, NativeMetal 0015: the drawable's).
// RIGHT here with blue on top on screen: the drawable's rows are still the wrong way (see "pass on ..." in programs.log
// below). WRONG here with red on top on screen: Core Image places its picture by gl_FragCoord, which the mirroring leaves.
@interface CIProbe : NSObject <GLKViewDelegate>
@property(nonatomic, strong) CIContext *ci;
@property(nonatomic, strong) CIImage *image;
@property(nonatomic) int draws;
@end
@implementation CIProbe
- (void)glkView:(GLKView *)view drawInRect:(CGRect)rect {
  glClearColor(0, 0, 0, 1); glClear(GL_COLOR_BUFFER_BIT);
  GLint w = (GLint)view.drawableWidth, h = (GLint)view.drawableHeight;
  [self.ci drawImage:self.image inRect:CGRectMake(0, 0, w, h) fromRect:self.image.extent];
  if (self.draws++ == 0) {
    glFinish();
    GLubyte low[4] = {0}, high[4] = {0};
    glReadPixels(w / 2, h / 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, low);
    glReadPixels(w / 2, h * 3 / 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, high);
    say(@"Core Image: drawn %dx%d, error 0x%04x; read back low %d %d %d (want blue 0 0 255), high %d %d %d (want red 255 0 0): %@; on screen the RED half must be on TOP",
        w, h, glGetError(), low[0], low[1], low[2], high[0], high[1], high[2],
        high[0] > 200 && low[2] > 200 ? @"RIGHT" : low[0] > 200 && high[2] > 200 ? @"WRONG (upside down in GL's rows)" : @"WRONG (not the image)");
  }
}
@end
// v13: the way a cocos2d game sets itself up (Geometry Dash, Hill Climb Racing: black, with no program ever reaching the
// plug-in, run-gl2), which nothing above does: a layer in RGB565 or with retained backing, a depth (and stencil)
// renderbuffer beside the layer's colour one, a multisampled framebuffer resolved into the layer's (APPLE_framebuffer_
// multisample), a second context of the same sharegroup on another thread, vertices in buffers under a vertex array
// object drawn with glDrawElements, a texture with mipmaps that is written again after it was drawn, blending; and an
// ES 1 context drawing with the fixed function. Each is a small square at the bottom of the screen: grey with a green
// square in its middle (the ES 1 one: black with a cyan triangle), and a RIGHT / WRONG line from its read-back.
static NSMutableArray *gCocosKept;
typedef struct { GLfloat x, y, z; GLubyte r, g, b, a; GLfloat u, v; } CocosVertex;
static void cocos_view(UIView *parent, int index, const char *name, BOOL rgb565, BOOL retained, GLenum depthFormat, int samples, BOOL shared) {
  if (!gCocosKept) gCocosKept = [NSMutableArray array];
  CGFloat top = parent.bounds.size.height - 250 + (index / 3) * 110;
  EAGLView *view = [[EAGLView alloc] initWithFrame:CGRectMake(10 + (index % 3) * 110, top, 100, 100)];
  view.autoresizingMask = UIViewAutoresizingFlexibleTopMargin;
  [parent addSubview:view];
  CAEAGLLayer *layer = (CAEAGLLayer *)view.layer;
  layer.opaque = YES; layer.contentsScale = 1;
  layer.drawableProperties = @{kEAGLDrawablePropertyRetainedBacking: @(retained),
                               kEAGLDrawablePropertyColorFormat: rgb565 ? kEAGLColorFormatRGB565 : kEAGLColorFormatRGBA8};
  EAGLContext *context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
  if (!context || ![EAGLContext setCurrentContext:context]) { say(@"cocos \"%s\": no ES 2 context", name); return; }
  [gCocosKept addObject:view]; [gCocosKept addObject:context];
  if (index == 0) say(@"extensions: %s", glGetString(GL_EXTENSIONS));
  // as CCES2Renderer: the framebuffer and its colour renderbuffer attached first, the storage from the layer after
  GLuint fb = 0, colour = 0, depth = 0, msaaFb = 0, msaaColour = 0, msaaDepth = 0;
  glGenFramebuffers(1, &fb); glGenRenderbuffers(1, &colour);
  glBindFramebuffer(GL_FRAMEBUFFER, fb); glBindRenderbuffer(GL_RENDERBUFFER, colour);
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, colour);
  BOOL stored = [context renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
  GLint w = 0, h = 0, format = 0;
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
  glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &format);
  GLenum storageError = glGetError();
  if (samples) {
    glGenFramebuffers(1, &msaaFb); glBindFramebuffer(GL_FRAMEBUFFER, msaaFb);
    glGenRenderbuffers(1, &msaaColour); glBindRenderbuffer(GL_RENDERBUFFER, msaaColour);
    glRenderbufferStorageMultisampleAPPLE(GL_RENDERBUFFER, samples, rgb565 ? GL_RGB565 : GL_RGBA8_OES, w, h);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, msaaColour);
  }
  if (depthFormat) {
    GLuint *name_ = samples ? &msaaDepth : &depth;
    glGenRenderbuffers(1, name_); glBindRenderbuffer(GL_RENDERBUFFER, *name_);
    if (samples) glRenderbufferStorageMultisampleAPPLE(GL_RENDERBUFFER, samples, depthFormat, w, h);
    else glRenderbufferStorage(GL_RENDERBUFFER, depthFormat, w, h);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, *name_);
    if (depthFormat == GL_DEPTH24_STENCIL8_OES) glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT, GL_RENDERBUFFER, *name_);
    glBindRenderbuffer(GL_RENDERBUFFER, colour);
  }
  GLenum drawStatus = glCheckFramebufferStatus(GL_FRAMEBUFFER);
  glBindFramebuffer(GL_FRAMEBUFFER, fb);
  GLenum layerStatus = glCheckFramebufferStatus(GL_FRAMEBUFFER);
  say(@"cocos \"%s\": renderbufferStorage:fromDrawable: %@, %dx%d format 0x%04x (error 0x%04x); the layer's framebuffer 0x%04x, the one drawn into 0x%04x (0x8cd5 is complete), error 0x%04x",
      name, stored ? @"yes" : @"NO", w, h, format, storageError, layerStatus, drawStatus, glGetError());
  // the texture: 2x2 white with its mipmaps, made on another thread by a second context of the sharegroup where asked
  __block GLuint texture = 0;
  void (^make)(void) = ^{
    static const GLubyte white[16] = {255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255};
    glGenTextures(1, &texture); glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, white);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glGenerateMipmap(GL_TEXTURE_2D);
  };
  if (shared) {
    EAGLContext *second = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2 sharegroup:context.sharegroup];
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      if (second && [EAGLContext setCurrentContext:second]) { make(); glFlush(); [EAGLContext setCurrentContext:nil]; }
    });
    say(@"cocos \"%s\": texture %u made by a second context of the sharegroup on another thread (%@)", name, texture, second ? @"context made" : @"NO second context");
    [EAGLContext setCurrentContext:context];
  } else make();
  // cocos2d's position-texture-colour program, its quad in buffers under a vertex array object
  GLuint p = glCreateProgram();
  glAttachShader(p, compile(GL_VERTEX_SHADER, "attribute vec4 a_position; attribute vec4 a_color; attribute vec2 a_texCoord; uniform mat4 u_MVPMatrix; "
                            "varying lowp vec4 v_fragmentColor; varying mediump vec2 v_texCoord; "
                            "void main() { gl_Position = u_MVPMatrix * a_position; v_fragmentColor = a_color; v_texCoord = a_texCoord; }"));
  glAttachShader(p, compile(GL_FRAGMENT_SHADER, "precision lowp float; varying vec4 v_fragmentColor; varying vec2 v_texCoord; uniform sampler2D u_texture; "
                            "void main() { gl_FragColor = v_fragmentColor * texture2D(u_texture, v_texCoord); }"));
  glBindAttribLocation(p, 0, "a_position"); glBindAttribLocation(p, 1, "a_color"); glBindAttribLocation(p, 2, "a_texCoord");
  glLinkProgram(p);
  GLint linked = 0; glGetProgramiv(p, GL_LINK_STATUS, &linked);
  static const CocosVertex quad[4] = {{-1, -1, 0, 255, 128, 0, 255, 0, 0}, {1, -1, 0, 255, 128, 0, 255, 1, 0},
                                      {-1, 1, 0, 255, 128, 0, 255, 0, 1}, {1, 1, 0, 255, 128, 0, 255, 1, 1}};
  static const GLushort indices[6] = {0, 1, 2, 3, 2, 1};
  static const GLfloat half[16] = {0.5f, 0, 0, 0, 0, 0.5f, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};   // the quad over the middle half
  GLuint vao = 0, vbo = 0, ibo = 0;
  glGenVertexArraysOES(1, &vao); glBindVertexArrayOES(vao);
  glGenBuffers(1, &vbo); glBindBuffer(GL_ARRAY_BUFFER, vbo); glBufferData(GL_ARRAY_BUFFER, sizeof quad, quad, GL_DYNAMIC_DRAW);
  glEnableVertexAttribArray(0); glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, sizeof(CocosVertex), (const GLvoid *)offsetof(CocosVertex, x));
  glEnableVertexAttribArray(1); glVertexAttribPointer(1, 4, GL_UNSIGNED_BYTE, GL_TRUE, sizeof(CocosVertex), (const GLvoid *)offsetof(CocosVertex, r));
  glEnableVertexAttribArray(2); glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, sizeof(CocosVertex), (const GLvoid *)offsetof(CocosVertex, u));
  glGenBuffers(1, &ibo); glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ibo); glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof indices, indices, GL_STATIC_DRAW);
  glBindVertexArrayOES(0);
  GLenum setupError = glGetError();
  // the frame: clear everything, the quad (orange times white), the texture written green in place, the quad again (green)
  glBindFramebuffer(GL_FRAMEBUFFER, samples ? msaaFb : fb);
  glViewport(0, 0, w, h);
  glClearColor(0.25f, 0.25f, 0.25f, 1); glClearDepthf(1); glClearStencil(0);
  glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
  if (depthFormat) { glEnable(GL_DEPTH_TEST); glDepthFunc(GL_LEQUAL); }
  glEnable(GL_BLEND); glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
  glUseProgram(p);
  glUniformMatrix4fv(glGetUniformLocation(p, "u_MVPMatrix"), 1, GL_FALSE, half);
  glUniform1i(glGetUniformLocation(p, "u_texture"), 0);
  glActiveTexture(GL_TEXTURE0); glBindTexture(GL_TEXTURE_2D, texture);
  glBindVertexArrayOES(vao);
  glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
  GLenum firstDraw = glGetError();
  static const GLubyte green[16] = {0, 255, 0, 255, 0, 255, 0, 255, 0, 255, 0, 255, 0, 255, 0, 255};
  glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 2, 2, GL_RGBA, GL_UNSIGNED_BYTE, green);
  glGenerateMipmap(GL_TEXTURE_2D);
  glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, 0);
  GLenum secondDraw = glGetError();
  glBindVertexArrayOES(0);
  if (samples) {
    glBindFramebuffer(GL_READ_FRAMEBUFFER_APPLE, msaaFb); glBindFramebuffer(GL_DRAW_FRAMEBUFFER_APPLE, fb);
    glResolveMultisampleFramebufferAPPLE();
    glBindFramebuffer(GL_FRAMEBUFFER, fb);
  }
  GLenum resolved = glGetError();
  GLubyte corner[4] = {0}, middle[4] = {0};
  glReadPixels(4, 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, corner);
  glReadPixels(w / 2, h / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, middle);
  // orange (255 128 0) times the texture: green in the middle (0 128 0) if the texture's second writing arrived, orange if not
  BOOL grey = abs(corner[0] - 64) <= 10 && abs(corner[1] - 64) <= 10 && abs(corner[2] - 64) <= 10;
  BOOL ok = grey && middle[0] <= 12 && abs(middle[1] - 128) <= 12 && middle[2] <= 12;
  glBindRenderbuffer(GL_RENDERBUFFER, colour);
  BOOL presented = [context presentRenderbuffer:GL_RENDERBUFFER];
  say(@"cocos \"%s\": program %@, errors: setup 0x%04x, first draw 0x%04x, second draw 0x%04x, resolve 0x%04x; read back corner %d %d %d (want 64 64 64), middle %d %d %d (want 0 128 0): %@; presentRenderbuffer %@, error 0x%04x",
      name, linked ? @"linked" : @"NOT linked", setupError, firstDraw, secondDraw, resolved, corner[0], corner[1], corner[2], middle[0], middle[1], middle[2],
      ok ? @"RIGHT" : !grey ? @"WRONG (not even the clear)" : middle[0] > 200 ? @"WRONG (orange: the texture's second writing did not arrive)" : @"WRONG",
      presented ? @"yes" : @"NO", glGetError());
  [EAGLContext setCurrentContext:nil];
}
// OpenGL ES 1.1's own calls (the ES 2 headers leave them out): the fixed function, and the framebuffer calls under their OES names
#define GLPROBE_VERTEX_ARRAY 0x8074
extern void glEnableClientState(GLenum array);
extern void glVertexPointer(GLint size, GLenum type, GLsizei stride, const GLvoid *pointer);
extern void glColor4f(GLfloat red, GLfloat green, GLfloat blue, GLfloat alpha);
extern void glGenFramebuffersOES(GLsizei n, GLuint *framebuffers);
extern void glBindFramebufferOES(GLenum target, GLuint framebuffer);
extern void glGenRenderbuffersOES(GLsizei n, GLuint *renderbuffers);
extern void glBindRenderbufferOES(GLenum target, GLuint renderbuffer);
extern void glFramebufferRenderbufferOES(GLenum target, GLenum attachment, GLenum renderbuffertarget, GLuint renderbuffer);
extern GLenum glCheckFramebufferStatusOES(GLenum target);
extern void glGetRenderbufferParameterivOES(GLenum target, GLenum pname, GLint *params);
static void cocos_es1(UIView *parent, int index) {
  if (!gCocosKept) gCocosKept = [NSMutableArray array];
  CGFloat top = parent.bounds.size.height - 250 + (index / 3) * 110;
  EAGLView *view = [[EAGLView alloc] initWithFrame:CGRectMake(10 + (index % 3) * 110, top, 100, 100)];
  view.autoresizingMask = UIViewAutoresizingFlexibleTopMargin;
  [parent addSubview:view];
  CAEAGLLayer *layer = (CAEAGLLayer *)view.layer;
  layer.opaque = YES; layer.contentsScale = 1;
  layer.drawableProperties = @{kEAGLDrawablePropertyRetainedBacking: @NO, kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGB565};
  EAGLContext *context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES1];
  if (!context || ![EAGLContext setCurrentContext:context]) { say(@"cocos \"ES 1\": no ES 1 context"); return; }
  [gCocosKept addObject:view]; [gCocosKept addObject:context];
  GLuint fb = 0, colour = 0;
  glGenFramebuffersOES(1, &fb); glGenRenderbuffersOES(1, &colour);
  glBindFramebufferOES(GL_FRAMEBUFFER, fb); glBindRenderbufferOES(GL_RENDERBUFFER, colour);
  BOOL stored = [context renderbufferStorage:GL_RENDERBUFFER fromDrawable:layer];
  glFramebufferRenderbufferOES(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, colour);
  GLint w = 0, h = 0;
  glGetRenderbufferParameterivOES(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
  glGetRenderbufferParameterivOES(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
  say(@"cocos \"ES 1, RGB565\": renderbufferStorage:fromDrawable: %@, %dx%d, framebuffer 0x%04x, error 0x%04x; now a fixed-function draw (if nothing follows, it died there)",
      stored ? @"yes" : @"NO", w, h, glCheckFramebufferStatusOES(GL_FRAMEBUFFER), glGetError());
  glViewport(0, 0, w, h);
  glClearColor(0, 0, 0, 1); glClear(GL_COLOR_BUFFER_BIT);
  static const GLfloat tri[] = {-0.8f, -0.8f, 0.8f, -0.8f, 0.0f, 0.8f};
  glEnableClientState(GLPROBE_VERTEX_ARRAY);
  glVertexPointer(2, GL_FLOAT, 0, tri);
  glColor4f(0, 1, 1, 1);
  glDrawArrays(GL_TRIANGLES, 0, 3);
  GLenum drawn = glGetError();
  GLubyte corner[4] = {0}, middle[4] = {0};
  glReadPixels(2, 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, corner);
  glReadPixels(w / 2, h / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, middle);
  BOOL presented = [context presentRenderbuffer:GL_RENDERBUFFER];
  say(@"cocos \"ES 1, RGB565\": draw error 0x%04x; read back corner %d %d %d (want 0 0 0), middle %d %d %d (want 0 255 255): %@; presentRenderbuffer %@, error 0x%04x",
      drawn, corner[0], corner[1], corner[2], middle[0], middle[1], middle[2],
      corner[0] < 12 && corner[1] < 12 && corner[2] < 12 && middle[0] < 12 && middle[1] > 240 && middle[2] > 240 ? @"RIGHT" : @"WRONG",
      presented ? @"yes" : @"NO", glGetError());
  [EAGLContext setCurrentContext:nil];
}
static void probe_cocos(UIView *parent) {
  say(@"== 10. a cocos2d game's setup (v13): six squares at the bottom, grey with green in the middle (the last: black with a cyan triangle)");
  cocos_view(parent, 0, "RGBA8, no depth, texture from a second context", NO, NO, 0, 0, YES);
  cocos_view(parent, 1, "RGBA8, DEPTH24_STENCIL8", NO, NO, GL_DEPTH24_STENCIL8_OES, 0, NO);
  cocos_view(parent, 2, "RGB565, DEPTH_COMPONENT16", YES, NO, GL_DEPTH_COMPONENT16, 0, NO);
  cocos_view(parent, 3, "RGBA8, retained backing, DEPTH24_STENCIL8", NO, YES, GL_DEPTH24_STENCIL8_OES, 0, NO);
  cocos_view(parent, 4, "RGBA8, 4 samples, DEPTH24_STENCIL8", NO, NO, GL_DEPTH24_STENCIL8_OES, 4, NO);
}
static OnScreen *gOnScreen;
static GLKProbe *gGLK;
static CIProbe *gCI;

@interface ProbeVC : UIViewController
@end
@implementation ProbeVC
- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  if (gOnScreen) return;
  // v9: the frameworks' stderr during the on-screen draws too (the compiler's and the plug-in's refusals), shown 3 s later
  NSString *errPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"glprobe-stderr2.txt"];
  int saved = dup(STDERR_FILENO);
  FILE *f = freopen(errPath.fileSystemRepresentation, "w", stderr);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    fflush(stderr);
    if (f && saved >= 0) { dup2(saved, STDERR_FILENO); close(saved); }
    NSString *errs = [NSString stringWithContentsOfFile:errPath encoding:NSUTF8StringEncoding error:nil];
    say(@"== stderr during 6 and 7\n%@", errs.length ? errs : @"(nothing)");
  });
  gOnScreen = [OnScreen new];
  [gOnScreen startIn:self.view];
  say(@"== 7. GLKView (v8)");
  EAGLContext *c = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
  GLKView *v = [[GLKView alloc] initWithFrame:CGRectMake(self.view.bounds.size.width - 170, 230, 150, 150) context:c];
  v.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
  gGLK = [GLKProbe new]; v.delegate = gGLK;
  [self.view addSubview:v];
  [v display];
  say(@"GLKView: display done (%d draw(s)); the square below the first should be sky blue", gGLK.draws);
  probe_programs();
  say(@"== 9. Core Image into a GLKView (v12), as Delta draws");
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(64, 64)];
  UIImage *halves = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
    [UIColor.redColor setFill]; UIRectFill(CGRectMake(0, 0, 64, 32));      // UIKit's rows: the top half
    [UIColor.blueColor setFill]; UIRectFill(CGRectMake(0, 32, 64, 32));
  }];
  EAGLContext *cc = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES2];
  if (cc && halves.CGImage) {
    gCI = [CIProbe new];
    gCI.ci = [CIContext contextWithEAGLContext:cc options:@{kCIContextWorkingColorSpace: [NSNull null]}];
    gCI.image = [CIImage imageWithCGImage:halves.CGImage];
    GLKView *cv = [[GLKView alloc] initWithFrame:CGRectMake(self.view.bounds.size.width - 170, 390, 150, 150) context:cc];
    cv.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    cv.delegate = gCI;
    [self.view addSubview:cv];
    [cv display];
    say(@"Core Image: display done (%d draw(s)); the third square: red on top, blue below", gCI.draws);
  } else say(@"Core Image: no ES 2 context or no image");
  probe_cocos(self.view);
  // what the plug-in wrote about this app's GL contexts, programs and viewports (NativeMetal 0015)
  NSString *notes = [NSString stringWithContentsOfFile:[NSTemporaryDirectory() stringByAppendingPathComponent:@"oneios-gl/programs.log"] encoding:NSUTF8StringEncoding error:nil];
  if (notes.length > 12000) notes = [notes substringFromIndex:notes.length - 12000];   // the file grows with each launch
  say(@"== the plug-in's oneios-gl/programs.log (its end)\n%@", notes.length ? notes : @"(none)");
  // last, after the log above is in the report: ES 1's fixed function, which the plug-in's converter has never been given
  cocos_es1(self.view, 5);
  // v14: the log's end once more, for what the plug-in said of ES 1's two functions (run-gl4c: the vertex one was not taken)
  notes = [NSString stringWithContentsOfFile:[NSTemporaryDirectory() stringByAppendingPathComponent:@"oneios-gl/programs.log"] encoding:NSUTF8StringEncoding error:nil];
  if (notes.length > 3000) notes = [notes substringFromIndex:notes.length - 3000];
  say(@"== the plug-in's oneios-gl/programs.log after ES 1 (its end)\n%@", notes.length ? notes : @"(none)");
  say(@"== done (v15)");
  UITextView *t = self.view.subviews.firstObject;
  if ([t isKindOfClass:[UITextView class]]) t.text = gReport;
}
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
  patch_plugin();
  probe_iokit();
  probe_dlopen();
  probe_metal();
  probe_renderer_path();
  probe_gli();
  probe_eagl();
  probe_pixel_formats();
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
