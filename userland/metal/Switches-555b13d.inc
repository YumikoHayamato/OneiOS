// SPDX-License-Identifier: MIT
//
// OneiOS: the boot arguments of the Metal stack's OneiOS patches for the stack 555b13d (userland/metal/patches-555b13d,
// docs/gpu.md section 7.2). Appended to the Metal plug-in's NativeAdrenoMetalPlugin.mm by userland/metal/build.sh (stage), as
// DisplayWide.inc is: the plug-in is loaded by every process that has a Metal device, and this constructor runs as it loads,
// before the process opens its device. Each switch sets an environment variable that its patch reads once, at its first use;
// with the patch left out (ONEIOS_METAL_SKIP) the variable is set and nothing reads it. Switches.inc is the stack 624bab3's.
//
//   oneios-idle-trim=0         ONEIOS_IDLE_TRIM=0: no 2 s idle trim of the runtime's kept memory (the base's timer; NativeMetal 0002)
//   oneios-surface-use=MODE    ONEIOS_SURFACE_USE=MODE: which surface textures of the render server count in use only while
//                              a command buffer reads them (NativeMetal 0001): video (default), all, life (the base's rule)
//   oneios-sched-pace=0        ONEIOS_SCHED_PACE=0: command buffers scheduled at submission (the base's pacing off; NativeMetal 0002)
//   oneios-read-wait=0         ONEIOS_READ_WAIT=0: the render server does not wait for other processes' writers of the
//                              surfaces it reads (the base's awaitWriters off; NativeMetal 0002)
//   oneios-region-identity=0   ONEIOS_REGION_IDENTITY=0: no mach_vm_region identity of no-copy pages where the recursion is
//                              refused (NativeMetal 0004)
//   oneios-bo-cache-idle=0     no idle trim of Turnip's freed-BO cache (mesa 0001; called from the idle timer, NativeMetal 0002)
//   oneios-keep-room=MIB       METAL2VULKAN_KEEP_ROOM_MIB=MIB: the most free room metal2vulkan keeps in one piece in each of its
//                              pools (the board's metal2vulkan 0027, carried to 555b13d, where it also lowers the threshold of
//                              a block made ahead); 8 without it (take18's default, upstream OneiOS e84a46e's KeepRoom.inc),
//                              oneios-keep-room=0 the runtime's own. Not a patch: this default is the whole change. The A/B
//                              file /private/var/ngpu/debug/keep-room-mib, read when the device opens, and a process's own
//                              setting still win
//   (oneios-dl-full=0 is read by NativeMetal 0005's own constructor: every display link keeps the rate it asks)
//   oneios-device-answers=0    ONEIOS_DEVICE_ANSWERS=0: the five private device queries NativeMetal 0006 answers unanswered again
//   oneios-drawable-release=1  ONEIOS_DRAWABLE_RELEASE=1: backboardd counts an app's CAMetalLayer drawable in use only while a
//                              command buffer reads it (NativeMetal 0007, which needs 0001); OFF without it
//   oneios-client-cache=temp   ONEIOS_CLIENT_CACHE=temp: take20's own-folder cache is not tried (NativeMetal 0008); the base's
//                              same-user shared directory stays
//   oneios-prewarm=1           ONEIOS_PREWARM=1: take20's kept render pipeline states and its boot pass (NativeMetal 0009); OFF
//                              without it (the base's own warm pass, metal-flow bit 4, is on either way). oneios-prewarm-max=N
//   oneios-prewarm-archive=0   ONEIOS_PREWARM_ARCHIVE=0 (take23, NativeMetal 0011): with oneios-prewarm=1 the pipelines Core Animation
//                              asks its binary archive for are made in the background; this leaves those asks alone, as take22
//   oneios-res-log=1           ONEIOS_RES_LOG=1 (take23, NativeMetal 0011): a diagnostic; backboardd logs the buffers and textures it
//                              makes, by size, and the time they took (`native-metal: res:`), at most every 2 s
//   oneios-pipeline-wait-ms=N  backboardd alone, ONEIOS_PIPELINE_WAIT_MS=N (1..4500): a pipeline state's creation and a command
//                              buffer wait N ms at most for a driver pipeline being made, on the runtime's pool; what the
//                              new pipeline draws is left out until it is made (NativeMetal 0010); OFF without it: every
//                              creation waits for its compile, as Metal does. An A/B for the first-use compile stutters
//   oneios-queue-priority=WORD backboardd alone, METAL2VULKAN_QUEUE_PRIORITY=WORD (low, medium, high, realtime): its queues'
//                              global priority fixed as the device opens. "high" WITHOUT the argument, as take18's plug-in
//                              (NativeMetal b0d6a07) set it and 935c468 no longer does: the compositor's ring priority and
//                              its deadline queue on the host depend on it (see the constructor). oneios-queue-priority=base:
//                              none set, 935c468 as it is (its setGPUPriority: forwarding finds no tu_darwin_set_priority in
//                              the board's Turnip)
//   oneios-msaa=1              NATIVE_METAL_SINGLE_SAMPLE=0 (the base's variable): a process's textures, passes and pipelines keep
//                              the sample counts it asks; without it the base makes them all with one sample (no
//                              multisampling in any process: less GPU work, no antialiased edges), which take18's stack did not
//   oneios-client-block-mib=N  METAL2VULKAN_BLOCK_MIB=N in every process but the render server (4, 8, 16, 32 or 64): the
//                              runtime's pooled block. Without it 8, and 16 in WebKit's GPU process; 64 is the base's (take25)
//   oneios-gl-programs=0       ONEIOS_GL_PROGRAMS=0: OpenGL ES programs stay Apple's GL IR functions, which no pipeline here
//                              takes (every draw with a program dropped, as before NativeMetal 0015); ON without it: the
//                              system's converter makes each one AIR, which the bridge takes as a library
//   oneios-gl-dump=1           ONEIOS_GL_DUMP=1 (NativeMetal 0015, a diagnostic): each OpenGL ES program's IR, its module as LLVM
//                              text and its AIR bitcode written to the app's temporary directory (oneios-gl/<digest>.glir,
//                              .ll, .air); the first eight the bridge refuses are written without it
//   oneios-gl-yinvert=0        ONEIOS_GL_YINVERT=0 (NativeMetal 0015): the OpenGL ES renderer's passes that ask to be drawn
//                              inverted (the private yInvert of a colour attachment: a CAEAGLLayer's or GLKView's
//                              drawable) are drawn as set, upside down on screen as before; ON without it: mirrored
//   oneios-gl-answers=0        ONEIOS_GL_ANSWERS=0 (NativeMetal 0015, third round): three answers to the OpenGL ES renderer as
//                              they were before it: isComplete of textures and buffers zero, the blit copy with options
//                              dropped, the depth/stencil state's readsDepth/writesDepth/readsStencil/writesStencil zero
//   oneios-gl-swizzle=0        ONEIOS_GL_SWIZZLE=0 (NativeMetal 0015, fourth round): an OpenGL ES app's texture that is rendered into
//                              keeps the swizzle the renderer gives it (every depth renderbuffer's), which the runtime
//                              refuses: no depth buffer, nothing drawn, as before; ON without it: made without the swizzle
//   oneios-gl-flip=1           ONEIOS_GL_FLIP=1 (NativeMetal 0015, an experiment): an OpenGL ES pass into a texture over an
//                              IOSurface is mirrored top to bottom once more (with oneios-gl-yinvert=0: whatever the
//                              attachment says); OFF without it
//   oneios-gl-fan-cache=0      ONEIOS_GL_FAN_CACHE=0 (NativeMetal 0016): an OpenGL ES app's triangle fans and line loops get a new
//                              index buffer at every draw, as before; ON without it: one shared fan pattern and pages the command
//                              buffer holds
//   oneios-gl-resolve=0        ONEIOS_GL_RESOLVE=0 (NativeMetal 0017): a multisample resolve the OpenGL ES renderer names at a
//                              pass's end is not done, as before; ON without it: a copy, or a draw that mirrors it
//   oneios-gl-clip=0           ONEIOS_GL_CLIP=0 (NativeMetal 0018): OpenGL ES programs' z and their passes' viewports as before
//                              (the near half of a 3D GL app's depth range clipped); ON without it: GL's clip space
//   (oneios-120hz=0 and oneios-120hz=cap are read by NativeMetal 0019's own constructor: an app's 60 Hz cap kept, and
//    setFrameInterval: as Apple's)
// Read by the plug-in itself, in NativeMetal 0002 (said in the line below when set, nothing is set here):
//   oneios-ycbcr-planes=0      the base's gpu-ycbcr-planes=0: two-plane YCbCr surface textures keep their converted image, in
//                              every process
//   oneios-compile-here=0      driver pipelines made on a thread the runtime starts, not on the asking thread (ON by default
//                              in this stack: the base sets METAL2VULKAN_COMPILE_ON_ASKING_THREAD=1 in every process)
// Gone with their patches, which the base replaces with code that has no such knob: oneios-pool-cut=0 (the runtime's own
// spares.rs keeps only recent uses' command buffers) and oneios-idle-spares=0 (the bridge's room thread lets parked objects and
// kept empty blocks go by time); oneios-compile-here=1 is the default now.
// The base's own boot arguments work as upstream documents them (docs/gpu.md 7.2 has the table): metal-flow=N, gpu-purge=0,
// gpu-ycbcr-planes=0, diag=1, gpu-trace=1, log-gpu=1, tu-debug=..., tu-cb=1, metal-tile=1, wallpaper-freeze=1, ca-triple-buffer=1.
//
// What it logs (iOS's log, each process that loads the plug-in): "OneiOS metal switches: ..." with the switches the boot
// arguments set, once; nothing when none is set (backboardd says its queue priority either way, every other process its
// pooled block: "OneiOS metal switches: pooled blocks of N MiB in NAME").
#include <dlfcn.h>
#include <os/log.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

namespace oneios_metal_switches {
// Whether the boot arguments hold `word` as a whole word.
static bool bootWord(const char *args, const char *word) {
    const size_t length = strlen(word);
    for (const char *at = strstr(args, word); at; at = strstr(at + 1, word)) {
        const char end = at[length];
        if ((at == args || at[-1] == ' ') && (end == 0 || end == ' ')) return true;
    }
    return false;
}
// The value of `key` (ending in '='), a whole word of the boot arguments, into `out`; false without it.
static bool bootValue(const char *args, const char *key, char *out, size_t size) {
    const size_t length = strlen(key);
    for (const char *at = strstr(args, key); at; at = strstr(at + 1, key)) {
        if (at != args && at[-1] != ' ') continue;
        size_t n = strcspn(at + length, " ");
        if (n >= size) n = size - 1;
        memcpy(out, at + length, n);
        out[n] = 0;
        return true;
    }
    return false;
}
static bool gBoCacheIdle = true;

__attribute__((constructor)) static void apply() {
    char args[1100] = {};
    size_t size = sizeof(args) - 1;
    if (sysctlbyname("kern.bootargs", args, &size, nullptr, 0)) args[0] = 0;
    char said[256] = {};
    auto note = [&](const char *what) {
        if (said[0]) strlcat(said, ", ", sizeof said);
        strlcat(said, what, sizeof said);
    };
    struct Flag {const char *word, *name, *value;};
    static const Flag flags[] = {
        {"oneios-idle-trim=0", "ONEIOS_IDLE_TRIM", "0"},
        {"oneios-sched-pace=0", "ONEIOS_SCHED_PACE", "0"},
        {"oneios-read-wait=0", "ONEIOS_READ_WAIT", "0"},
        {"oneios-region-identity=0", "ONEIOS_REGION_IDENTITY", "0"},
        {"oneios-device-answers=0", "ONEIOS_DEVICE_ANSWERS", "0"},
        {"oneios-msaa=1", "NATIVE_METAL_SINGLE_SAMPLE", "0"},
        {"oneios-drawable-release=1", "ONEIOS_DRAWABLE_RELEASE", "1"},
        {"oneios-client-cache=temp", "ONEIOS_CLIENT_CACHE", "temp"},
        {"oneios-prewarm=1", "ONEIOS_PREWARM", "1"},
        {"oneios-prewarm-archive=0", "ONEIOS_PREWARM_ARCHIVE", "0"},   // take23, NativeMetal 0011
        {"oneios-res-log=1", "ONEIOS_RES_LOG", "1"},                   // take23, NativeMetal 0011 (a diagnostic)
        {"oneios-gl-programs=0", "ONEIOS_GL_PROGRAMS", "0"},           // NativeMetal 0015 (OpenGL ES programs)
        {"oneios-gl-dump=1", "ONEIOS_GL_DUMP", "1"},                   // NativeMetal 0015 (a diagnostic)
        {"oneios-gl-yinvert=0", "ONEIOS_GL_YINVERT", "0"},             // NativeMetal 0015 (GL drawables upside down again)
        {"oneios-gl-answers=0", "ONEIOS_GL_ANSWERS", "0"},             // NativeMetal 0015 (third round's answers off)
        {"oneios-gl-swizzle=0", "ONEIOS_GL_SWIZZLE", "0"},             // NativeMetal 0015 (depth renderbuffers refused again)
        {"oneios-gl-flip=1", "ONEIOS_GL_FLIP", "1"},                   // NativeMetal 0015 (an experiment)
        {"oneios-gl-fan-cache=0", "ONEIOS_GL_FAN_CACHE", "0"},         // NativeMetal 0016 (a new index buffer at every fan, as before)
        {"oneios-gl-resolve=0", "ONEIOS_GL_RESOLVE", "0"},             // NativeMetal 0017 (late multisample resolves not done, as before)
        {"oneios-gl-clip=0", "ONEIOS_GL_CLIP", "0"},                   // NativeMetal 0018 (GL clip space for z off, as before)
    };
    for (const Flag &flag : flags)
        if (bootWord(args, flag.word)) {
            setenv(flag.name, flag.value, 1);
            note(flag.word);
        }
    if (bootWord(args, "oneios-bo-cache-idle=0")) {
        gBoCacheIdle = false;
        note("oneios-bo-cache-idle=0");
    }
    // The pools' room (upstream OneiOS e84a46e, KeepRoom.inc, from its 2026-11-24 session on the older runtime: backboardd's pooled
    // blocks 440 MiB for 264 MiB placed, the room kept in one piece making a 64 MiB block whenever the free bytes were only in
    // pieces): 8 MiB, kept as take18's default. Not measured on 555b13d, whose pools start at 4 MiB and grow: oneios-keep-room=0.
    // setenv without overwrite: a process's own setting wins, and the plug-in's A/B file, read when the device opens, after.
    {
        char text[16] = "8";
        if (bootValue(args, "oneios-keep-room=", text, sizeof text)) {
            char said_room[40];
            snprintf(said_room, sizeof said_room, "oneios-keep-room=%s", text);
            note(said_room);
        }
        char *end = nullptr;
        const unsigned long mib = strtoul(text, &end, 10);
        if (end != text && !*end && mib > 0 && mib <= 4096) {
            snprintf(text, sizeof text, "%lu", mib);
            setenv("METAL2VULKAN_KEEP_ROOM_MIB", text, 0);
        }
    }
    // A client's pooled blocks (the board's metal2vulkan 0019: METAL2VULKAN_BLOCK_MIB, a power of two from 4 to 64; 64 is the
    // runtime's own). A pool grows by a block, keeps room in one, has one made ahead and keeps an empty one, so a block is what
    // a process holds for little placed in it, and every block is wired guest memory. The render server keeps 64 (16 hung its
    // GPU context on 3 of 5 app open/close cycles, the base's boundPooledBlocks says); every other process takes 8 (hakios
    // dada's 0103 for this runtime's family: the kernel refuses a 64 MiB buffer to the small sandboxed clients; upstream
    // OneiOS's rt add-on, RtSwitches.inc: SpringBoard 8), WebKit's GPU process 16 (upstream: its tiles are 4 to 16 MiB, and
    // smaller blocks made each a dedicated allocation, 2-4 ms each). A request above half a block is a dedicated block of
    // its own size, as before: with 8, anything above 4 MiB. oneios-client-block-mib=N: N for every client (64: the base's,
    // as take25 ran); the plug-in's A/B file /private/var/ngpu/debug/block-mib, where it exists, is left to say it. Not
    // measured on a phone.
    if (strcmp(getprogname(), "backboardd") && access("/private/var/ngpu/debug/block-mib", R_OK) != 0) {
        char text[16] = {};
        unsigned long mib = strstr(getprogname(), "WebKit.GPU") ? 16 : 8;
        if (bootValue(args, "oneios-client-block-mib=", text, sizeof text)) {
            char *end = nullptr;
            const unsigned long asked = strtoul(text, &end, 10);
            if (end != text && !*end && asked >= 4 && asked <= 64 && !(asked & (asked - 1))) {
                mib = asked;
                char said_block[48];
                snprintf(said_block, sizeof said_block, "oneios-client-block-mib=%lu", asked);
                note(said_block);
            } else {
                note("oneios-client-block-mib=? (not 4, 8, 16, 32 or 64: the default)");
            }
        }
        snprintf(text, sizeof text, "%lu", mib);
        setenv("METAL2VULKAN_BLOCK_MIB", text, 0);
        os_log(OS_LOG_DEFAULT, "OneiOS metal switches: pooled blocks of %{public}s MiB in %{public}s",
               getenv("METAL2VULKAN_BLOCK_MIB"), getprogname());
    }
    {   // NativeMetal 0009's bound (take20): a number of kept render pipeline states
        char most[16] = {};
        if (bootValue(args, "oneios-prewarm-max=", most, sizeof most)) {
            char *end = nullptr;
            const unsigned long n = strtoul(most, &end, 10);
            if (end != most && !*end && n > 0 && n < 16384) {
                setenv("ONEIOS_PREWARM_MAX", most, 1);
                char said_most[40];
                snprintf(said_most, sizeof said_most, "oneios-prewarm-max=%lu", n);
                note(said_most);
            }
        }
    }
    char mode[16] = {};
    if (bootValue(args, "oneios-surface-use=", mode, sizeof mode)) {
        if (!strcmp(mode, "video") || !strcmp(mode, "all") || !strcmp(mode, "life")) {
            setenv("ONEIOS_SURFACE_USE", mode, 1);
            char text[48];
            snprintf(text, sizeof text, "oneios-surface-use=%s", mode);
            note(text);
        } else {
            note("oneios-surface-use=? (not video, all or life: the default, video)");
        }
    }
    // The render server alone: the opt-in bounded wait for pipelines being made (NativeMetal 0010), and its queues' global
    // priority, "high", fixed as the device opens.
    // The priority: NativeMetal b0d6a07's plug-in set METAL2VULKAN_QUEUE_PRIORITY=high in the render server (the board's
    // metal2vulkan 0012 then asks Vulkan for a high global priority; Turnip's turnip-darwin-queue-priority moves the process's
    // ring to it, and turnip-darwin-deadline-queue asks the host to treat a queue made at high or realtime priority as the
    // compositor's, with a deadline: the queue the host renderer's clock constraint follows, vm-boot --gpu-host-floors
    // deadline). NativeMetal 935c468 no longer sets it (upstream 2dc12fb forwards Core Animation's setGPUPriority: to
    // tu_darwin_set_priority instead), and the board's Turnip has no such function (it is in upstream's
    // turnip-gmem-mutable-swap.patch, which the board's Mesa list does not take: llvm-nm of the built library shows only
    // tu_darwin_bo_cache_stats and tu_darwin_bo_cache_trim_idle), so the render server's queue would be an app's. Set here
    // again, without overwrite, as b0d6a07 did. oneios-queue-priority=low|medium|high|realtime: another;
    // oneios-queue-priority=base: none (NativeMetal 935c468 as it is).
    if (!strcmp(getprogname(), "backboardd")) {
        char wait[16] = {};
        if (bootValue(args, "oneios-pipeline-wait-ms=", wait, sizeof wait)) {
            char *end = nullptr;
            const unsigned long ms = strtoul(wait, &end, 10);
            if (end != wait && !*end && ms >= 1 && ms <= 4500) {
                snprintf(wait, sizeof wait, "%lu", ms);
                setenv("ONEIOS_PIPELINE_WAIT_MS", wait, 0);
                char said_wait[48];
                snprintf(said_wait, sizeof said_wait, "oneios-pipeline-wait-ms=%lu", ms);
                note(said_wait);
            }
        }
        char priority[16] = "high";
        const bool asked = bootValue(args, "oneios-queue-priority=", priority, sizeof priority);
        if (!strcmp(priority, "low") || !strcmp(priority, "medium") || !strcmp(priority, "high") || !strcmp(priority, "realtime")) {
            setenv("METAL2VULKAN_QUEUE_PRIORITY", priority, 0);
            if (asked) {
                char said_priority[48];
                snprintf(said_priority, sizeof said_priority, "oneios-queue-priority=%s", priority);
                note(said_priority);
            }
        } else if (!strcmp(priority, "base")) {
            note("oneios-queue-priority=base");
        } else {
            setenv("METAL2VULKAN_QUEUE_PRIORITY", "high", 0);
            note("oneios-queue-priority=? (not low, medium, high, realtime or base: the default, high)");
        }
        os_log(OS_LOG_DEFAULT, "OneiOS metal switches: backboardd's queue priority %{public}s",
               getenv("METAL2VULKAN_QUEUE_PRIORITY") ? getenv("METAL2VULKAN_QUEUE_PRIORITY") : "left to the base (none set)");
    }
    // Read by the plug-in itself as the device opens (NativeMetal 0002), and by NativeMetal 0019's constructor; said here so the
    // log has every switch of the boot.
    for (const char *word : {"oneios-ycbcr-planes=0", "oneios-compile-here=0", "oneios-120hz=0", "oneios-120hz=cap"})
        if (bootWord(args, word)) note(word);
    // Gone in this stack: said, so that an image built for the stack 624bab3 does not look obeyed.
    for (const char *word : {"oneios-pool-cut=0", "oneios-idle-spares=0"})
        if (bootWord(args, word)) note(word[7] == 'p' ? "oneios-pool-cut=0 (no such switch in this stack)" : "oneios-idle-spares=0 (no such switch in this stack)");
    if (said[0]) os_log(OS_LOG_DEFAULT, "OneiOS metal switches: %{public}s", said);
}
}  // namespace oneios_metal_switches

// Called every 2 s by the frontend's idle trim timer (NativeMetal 0002), in a process with a device: once a minute, the freed
// BOs Turnip's cache kept for 30 s or more go back to the host (mesa 0001, tu_darwin_bo_cache_trim_idle; upstream OneiOS
// cb32176's CommandPoolRow.inc called it from its row thread). The cache went back only past its budgets (96 + 16 MiB in the
// render server, 16 + 8 elsewhere) or at a memory pressure rise, so a process that went still kept it full (upstream's
// render server: 78 MiB at a still screen), every BO wired guest memory. A busy process takes its BOs back within seconds.
extern "C" void oneios_idle_tick(void) {
    static unsigned ticks;
    static uint64_t (*trim)(uint64_t);
    static bool looked;   // Turnip's library found (it is loaded by the device's opening, before the first tick)
    if (!oneios_metal_switches::gBoCacheIdle || ++ticks % 30) return;
    if (!looked) {
        char path[1024];
        if (turnip::libraryPath(path, sizeof path))
            if (void *library = dlopen(path, RTLD_NOW | RTLD_NOLOAD)) {
                trim = (uint64_t (*)(uint64_t))dlsym(library, "tu_darwin_bo_cache_trim_idle");   // null without mesa 0001
                looked = true;
            }
    }
    if (trim) (void)trim(30000);
}
