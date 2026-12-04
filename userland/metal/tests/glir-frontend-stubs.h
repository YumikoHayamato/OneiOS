// Stand-in declarations for tests/glir-check.py --frontend: what NativeMetal 0015 (OpenGL ES programs) and 0016-0018 (its fans and
// loops, late multisample resolves, GL clip space) use of Foundation, the
// Objective-C runtime, Metal and the frontend itself, enough for clang to parse the hunk off a Mac. Not the real headers: a
// selector or a type that differs in the SDK is found only by the CI build.
#include <atomic>
#include <mutex>
#include <string>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <dlfcn.h>
#include <algorithm>
#include <vector>
#include <set>
#include <fcntl.h>
#include <unistd.h>
typedef unsigned long NSUInteger; typedef long NSInteger; typedef signed char BOOL;
#define YES ((BOOL)1)
#define NO ((BOOL)0)
#define nil nullptr
#define MIN(a,b) ((a)<(b)?(a):(b))
typedef struct objc_method *Method; typedef void (*IMP)(void);
extern "C" { SEL sel_registerName(const char *); void objc_msgSend(void); const char *object_getClassName(id); const char *sel_getName(SEL);
Class objc_getClass(const char *); Method class_getInstanceMethod(Class,SEL); IMP method_getImplementation(Method);
 typedef long dispatch_once_t; void dispatch_once(dispatch_once_t *,void (^)(void));
 typedef unsigned int CC_LONG; unsigned char *CC_SHA256(const void *,CC_LONG,unsigned char *); }
#define CC_SHA256_DIGEST_LENGTH 32
__attribute__((objc_root_class)) @interface NSObject
+ (instancetype)new; + (instancetype)alloc; - (instancetype)init; + (Class)class; - (BOOL)isKindOfClass:(Class)c;
- (BOOL)respondsToSelector:(SEL)s;
@end
@class NSError;
typedef NSUInteger NSStringEncoding; enum {NSUTF8StringEncoding=4,NSISOLatin1StringEncoding=5};
@interface NSString : NSObject
+ (instancetype)stringWithFormat:(NSString *)format,... __attribute__((format(__NSString__,1,2)));
+ (instancetype)stringWithUTF8String:(const char *)s;
- (instancetype)initWithBytes:(const void *)b length:(NSUInteger)l encoding:(NSStringEncoding)e;
- (NSString *)stringByAppendingPathComponent:(NSString *)s; - (NSString *)stringByAppendingString:(NSString *)s;
- (NSString *)substringToIndex:(NSUInteger)i; @property(readonly) NSUInteger length; @property(readonly) const char *UTF8String;
- (BOOL)writeToFile:(NSString *)p atomically:(BOOL)a encoding:(NSStringEncoding)e error:(NSError **)error;
@end
@class NSData;
@interface NSString (More)
- (NSData *)dataUsingEncoding:(NSStringEncoding)e; @property(readonly) const char *fileSystemRepresentation;
@end
@interface NSNumber : NSObject
+ (NSNumber *)numberWithInt:(int)v; + (NSNumber *)numberWithUnsignedInt:(unsigned)v; @property(readonly) unsigned unsignedIntValue; + (NSNumber *)numberWithUnsignedLongLong:(unsigned long long)v;
+ (NSNumber *)numberWithUnsignedLong:(unsigned long)v;   // uint64_t on the checking machine (Linux); unsigned long long on the target
+ (NSNumber *)numberWithUnsignedInteger:(NSUInteger)v;
@property(readonly) unsigned long long unsignedLongLongValue; @property(readonly) NSUInteger unsignedIntegerValue;
@end
@interface NSDictionary<K,V> : NSObject
+ (instancetype)dictionaryWithObjects:(const id [])o forKeys:(const id [])k count:(NSUInteger)c;
- (V)objectForKeyedSubscript:(K)key;
@end
@interface NSMutableDictionary<K,V> : NSDictionary<K,V>
+ (instancetype)dictionary;
+ (instancetype)dictionaryWithObject:(V)o forKey:(K)k; - (void)setObject:(V)o forKeyedSubscript:(K)key;
@end
enum {OBJC_ASSOCIATION_RETAIN=01401,OBJC_ASSOCIATION_RETAIN_NONATOMIC=1};
extern "C" { id objc_getAssociatedObject(id,const void *); void objc_setAssociatedObject(id,const void *,id,unsigned long); }
@interface NSData : NSObject
+ (instancetype)dataWithBytes:(const void *)b length:(NSUInteger)l; @property(readonly) const void *bytes; @property(readonly) NSUInteger length;
- (BOOL)writeToFile:(NSString *)p atomically:(BOOL)a;
@end
@interface NSArray<T> : NSObject
+ (instancetype)arrayWithObjects:(const T [])o count:(NSUInteger)c;
- (NSUInteger)countByEnumeratingWithState:(void *)s objects:(id __unsafe_unretained [])o count:(NSUInteger)c;
- (T)objectAtIndexedSubscript:(NSUInteger)i; @property(readonly) NSUInteger count; @property(readonly) T lastObject;
@end
@interface NSMutableArray<T> : NSArray<T>
+ (instancetype)array; + (instancetype)arrayWithCapacity:(NSUInteger)n; - (void)addObject:(T)o; - (void)removeLastObject;
@end
@interface NSNull : NSObject
+ (NSNull *)null;
@end
@interface NSError : NSObject
@property(readonly) NSString *localizedDescription;
@end
@interface NSFileManager : NSObject
+ (NSFileManager *)defaultManager;
- (BOOL)createDirectoryAtPath:(NSString *)p withIntermediateDirectories:(BOOL)i attributes:(id)a error:(NSError **)e;
@end
extern "C" NSString *NSTemporaryDirectory(void);
typedef enum : NSUInteger {MTLFunctionTypeVertex=1,MTLFunctionTypeFragment=2} MTLFunctionType;
@protocol MTLFunction @end
typedef enum : NSUInteger {MTLWindingClockwise=0,MTLWindingCounterClockwise=1} MTLWinding;
typedef struct {double originX,originY,width,height,znear,zfar;} MTLViewport;
typedef struct {NSUInteger x,y,width,height;} MTLScissorRect;
typedef NSUInteger MTLPixelFormat;
@protocol MTLTexture
@property(readonly) NSUInteger width,height,sampleCount,usage; @property(readonly) MTLPixelFormat pixelFormat;
@end
typedef struct {NSUInteger x,y,z;} MTLOrigin; typedef struct {NSUInteger width,height,depth;} MTLSize; typedef NSUInteger MTLBlitOption;
static inline MTLOrigin MTLOriginMake(NSUInteger x,NSUInteger y,NSUInteger z) {return {x,y,z};}
static inline MTLSize MTLSizeMake(NSUInteger w,NSUInteger h,NSUInteger d) {return {w,h,d};}
@protocol MTLBlitCommandEncoder
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)z
              toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dO;
- (void)endEncoding;
@end
@interface NSInvocation : NSObject
@property(readonly) id target; @property(readonly) SEL selector;
@end
@interface NSMutableSet : NSObject
@property(readonly) id allObjects;
@end
typedef struct __IOSurface *IOSurfaceRef; extern "C" uint32_t IOSurfaceGetPixelFormat(IOSurfaceRef);
struct NmbTextureDescriptor {uint64_t format,usage,swizzle;};
enum {MTLTextureUsageShaderRead=1,MTLTextureUsageShaderWrite=2,MTLTextureUsageRenderTarget=4};
@interface MTLTextureDescriptor : NSObject
@property NSUInteger pixelFormat,width,height;
@end
enum {MTLStencilOperationKeep=0,MTLCompareFunctionAlways=7};
@interface MTLStencilDescriptor : NSObject
@property NSUInteger stencilCompareFunction,stencilFailureOperation,depthFailureOperation,depthStencilPassOperation; @property uint32_t writeMask;
@end
@interface MTLDepthStencilDescriptor : NSObject
@property NSUInteger depthCompareFunction; @property BOOL depthWriteEnabled; @property(readonly) MTLStencilDescriptor *frontFaceStencil,*backFaceStencil;
@end
typedef enum : NSUInteger {MTLPrimitiveTypeTriangle=3,MTLPrimitiveTypeLineStrip=2,MTLPrimitiveTypeTriangleStrip=4} MTLPrimitiveType;
typedef enum : NSUInteger {MTLIndexTypeUInt16=0,MTLIndexTypeUInt32=1} MTLIndexType;
typedef enum : NSUInteger {MTLTextureType2D=2,MTLTextureType2DArray=3,MTLTextureType2DMultisample=4,MTLTextureType2DMultisampleArray=8} MTLTextureType;
enum {MTLResourceStorageModeShared=0,MTLResourceStorageModePrivate=2<<4,MTLResourceStorageModeMemoryless=3<<4,MTLResourceStorageModeMask=0xf<<4};
@protocol MTLBuffer
@property(readonly) void *contents; @property(readonly) NSUInteger length;
@end
@protocol MTLLibrary;
@protocol MTLRenderPipelineState @end
@class MTLRenderPipelineDescriptor;
@protocol MTLDevice
- (id<MTLBuffer>)newBufferWithBytes:(const void *)b length:(NSUInteger)l options:(NSUInteger)o;
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)l options:(NSUInteger)o;
- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(id)options error:(NSError **)error;
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error;
@end
static id gDeviceObject;
static bool singleSample() {return true;}
@protocol MTLRenderCommandEncoder
- (void)setFrontFacingWinding:(MTLWinding)w;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o
                instanceCount:(NSUInteger)i baseVertex:(NSInteger)v baseInstance:(NSUInteger)bi;
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)p; - (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i;
- (void)setFragmentBytes:(const void *)b length:(NSUInteger)l atIndex:(NSUInteger)i;
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n; - (void)endEncoding;
@end
enum {MTLLoadActionDontCare=0,MTLStoreActionStore=1};
@interface MTLRenderPassColorAttachmentDescriptor : NSObject
@property NSUInteger level,loadAction,slice,depthPlane,storeAction; @property(strong) id<MTLTexture> texture;
@end
@interface MTLRenderPassColorAttachmentDescriptorArray : NSObject
- (MTLRenderPassColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i;
@end
@interface MTLRenderPassDescriptor : NSObject
+ (MTLRenderPassDescriptor *)renderPassDescriptor;
@property(readonly) MTLRenderPassColorAttachmentDescriptorArray *colorAttachments;
@property(readonly) MTLRenderPassColorAttachmentDescriptor *depthAttachment,*stencilAttachment;
@end
@interface MTLRenderPipelineColorAttachmentDescriptor : NSObject
@property MTLPixelFormat pixelFormat;
@end
@interface MTLRenderPipelineColorAttachmentDescriptorArray : NSObject
- (MTLRenderPipelineColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i;
@end
@interface MTLRenderPipelineDescriptor : NSObject
@property(strong) id<MTLFunction> vertexFunction,fragmentFunction;
@property(readonly) MTLRenderPipelineColorAttachmentDescriptorArray *colorAttachments;
@end
@protocol MTLLibrary
- (NSArray<NSString *> *)functionNames;
- (id<MTLFunction>)newFunctionWithName:(NSString *)name;
@end
struct NmbLibrary; struct NmbFunction; struct NmbDevice;
extern "C" { NmbLibrary *nmb_library_new(NmbDevice *,const void *,size_t,bool); const char *nmb_last_error(void); }
static NmbDevice *gDevice;
@interface NBObject : NSObject @end
struct NmbTexture; struct NmbBuffer; struct NmbCommandBuffer;
extern "C" { int nmb_command_buffer_uses_buffer(const NmbCommandBuffer *,const NmbBuffer *); int nmb_command_buffer_uses_texture(const NmbCommandBuffer *,const NmbTexture *); }
@interface NBTexture : NBObject
@property(nonatomic) void *surface; @property(nonatomic) NmbTexture *handle;
@end
@interface NBBuffer : NBObject
@property(nonatomic) NmbBuffer *handle;
@end
@protocol MTLCommandBuffer;
typedef void (^MTLCommandBufferHandler)(id<MTLCommandBuffer>);
@protocol MTLCommandBuffer
- (void)addCompletedHandler:(MTLCommandBufferHandler)block; - (id<MTLBlitCommandEncoder>)blitCommandEncoder;
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d;
@end
@interface NBCommandBuffer : NBObject
@property(nonatomic) NmbCommandBuffer *handle;
@end
@interface NBEncoder : NBObject
@property(nonatomic,strong) NBCommandBuffer *commandBuffer;
@end
static NSMutableSet *gInFlight;
static std::mutex gRuntimeHandleLock;
static void encodeDrain() {}
@interface NBLibrary : NBObject
@property(nonatomic) NmbLibrary *handle;
@end
@interface NBFunction : NBObject
@property(nonatomic,copy) NSString *name; @property(nonatomic) MTLFunctionType functionType; @property(nonatomic,strong) NSData *bitCodeHashData;
@end
static uint64_t nowUs() {return 0;}
static void noteProblem(NSString *what) {(void)what;}
static NSString *lastError() {return [NSString stringWithUTF8String:nmb_last_error()];}
static void onLargeStack(void (^body)(void)) {body();}
extern "C" void nb_log(const char *);
#define NBLOG(...) do{NSString *nbText=[NSString stringWithFormat:__VA_ARGS__];nb_log(nbText.UTF8String?:"?");}while(0)
