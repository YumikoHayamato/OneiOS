// Stand-in declarations for tests/glir-check.py --frontend: what NativeMetal 0015 (OpenGL ES programs) uses of Foundation, the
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
#include <fcntl.h>
#include <unistd.h>
typedef unsigned long NSUInteger; typedef long NSInteger; typedef signed char BOOL;
#define YES ((BOOL)1)
#define NO ((BOOL)0)
#define nil nullptr
#define MIN(a,b) ((a)<(b)?(a):(b))
typedef struct objc_method *Method; typedef void (*IMP)(void);
extern "C" { SEL sel_registerName(const char *); void objc_msgSend(void);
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
+ (NSNumber *)numberWithInt:(int)v; + (NSNumber *)numberWithUnsignedLongLong:(unsigned long long)v;
+ (NSNumber *)numberWithUnsignedLong:(unsigned long)v;   // uint64_t on the checking machine (Linux); unsigned long long on the target
@property(readonly) unsigned long long unsignedLongLongValue;
@end
@interface NSDictionary<K,V> : NSObject
+ (instancetype)dictionaryWithObjects:(const id [])o forKeys:(const id [])k count:(NSUInteger)c;
- (V)objectForKeyedSubscript:(K)key;
@end
@interface NSMutableDictionary<K,V> : NSDictionary<K,V>
+ (instancetype)dictionaryWithObject:(V)o forKey:(K)k; - (void)setObject:(V)o forKeyedSubscript:(K)key;
@end
enum {OBJC_ASSOCIATION_RETAIN=01401};
extern "C" { id objc_getAssociatedObject(id,const void *); void objc_setAssociatedObject(id,const void *,id,unsigned long); }
@interface NSData : NSObject
+ (instancetype)dataWithBytes:(const void *)b length:(NSUInteger)l; @property(readonly) const void *bytes; @property(readonly) NSUInteger length;
- (BOOL)writeToFile:(NSString *)p atomically:(BOOL)a;
@end
@interface NSArray<T> : NSObject
+ (instancetype)arrayWithObjects:(const T [])o count:(NSUInteger)c;
- (NSUInteger)countByEnumeratingWithState:(void *)s objects:(id __unsafe_unretained [])o count:(NSUInteger)c;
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
@protocol MTLTexture
@property(readonly) NSUInteger width,height;
@end
@protocol MTLRenderCommandEncoder
- (void)setFrontFacingWinding:(MTLWinding)w;
@end
@interface MTLRenderPassColorAttachmentDescriptor : NSObject
@property NSUInteger level;
@end
@interface MTLRenderPassColorAttachmentDescriptorArray : NSObject
- (MTLRenderPassColorAttachmentDescriptor *)objectAtIndexedSubscript:(NSUInteger)i;
@end
@interface MTLRenderPassDescriptor : NSObject
@property(readonly) MTLRenderPassColorAttachmentDescriptorArray *colorAttachments;
@end
@interface MTLRenderPipelineDescriptor : NSObject
@property(readonly) id<MTLFunction> vertexFunction,fragmentFunction;
@end
@protocol MTLLibrary
- (NSArray<NSString *> *)functionNames;
- (id<MTLFunction>)newFunctionWithName:(NSString *)name;
@end
struct NmbLibrary; struct NmbFunction; struct NmbDevice;
extern "C" { NmbLibrary *nmb_library_new(NmbDevice *,const void *,size_t,bool); const char *nmb_last_error(void); }
static NmbDevice *gDevice;
@interface NBObject : NSObject @end
@interface NBTexture : NBObject
@property(nonatomic) void *surface;
@end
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
