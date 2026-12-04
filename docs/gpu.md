# GPU: virtio-gpu 3D on the phone's Adreno

Owner: fable-gpu. Date: 2026-11-10. The Metal path of OneiOS, as Droid-VM runs it on the same SoC: the guest's
Metal plug-in runs Turnip, Turnip speaks the drm/msm protocol over virtio-gpu's DRM native context, and the host
serves that protocol on `/dev/kgsl-3d0` with Droid-VM's `drm2kgsl`.

**State, plainly.** The host side is written, builds for Android and passes its tests on the PC. On the phone only
`gpuctl` has run (2026-11-11, runtime 0.1.3, as root from the fork's Hardware checks): KGSL opened, the context and
`GET_PARAM` worked, and the first buffer import failed with ENOMEM. The cause was found in Samsung's KGSL source and is
fixed here (section 4.1); the fix has **not** run on the phone yet, `gpuctl` of the next runtime release shows whether
it holds. The guest's kernel
driver builds into the hosted kernel. Metal's kernel side is linked (2026-11-11, native-adreno; section 5):
NativeAdreno's `AGXAccelerator` under the collection's `IOAcceleratorES` and its `AGXDeviceUserClient` over
`droidvm_virtgpu_call`. On the PC it registers, IOKit matches it and the Metal plug-in's connection opens from
inside the kernel; qemu has no KGSL, so no 3D context, blob or submit has run anywhere. The Metal plug-in is built on
the PC for the iPhone18,2 24A446 shared cache and placed by the image hook (section 7); no boot has loaded it.

## 1. The path

```
iOS process: Metal -> NativeAdrenoMetal.bundle (NativeMetal, metal2vulkan, Turnip)          userland/metal, built, not run
   | IOKit: AGXAccelerator -> AGXDeviceUserClient, open type 0x4149, DROIDVM_VIRTGPU_*       gpu/ archive, opens on the PC
hosted XNU: DroidVMVirtioGpu3D.cpp (droidvm_virtgpu_call) -> DroidVMVirtioGpu.cpp            0005, builds
   | virtio-mmio: /arm-io/virtio-gpu, control queue
xnuhost: src/virtio_gpu.c (the device) -> src/gpu3d.h -> src/gpu3d_kgsl.c                    written, tested on the PC
   | function calls, same process
drm2kgsl (external/virglrenderer src/drm/drm2kgsl, linked in) -> ioctl on /dev/kgsl-3d0      not run on the phone
```

## 2. Host side (`runtime/xnuhost`)

| File | What |
|---|---|
| `src/virtio_gpu.c` | The device. 2D as before (the first frame still comes through it). With a renderer: features VIRGL, RESOURCE_BLOB, CONTEXT_INIT, CREATE_GUEST_HANDLE; one capset (6, DRM); `CTX_CREATE/DESTROY`, `CTX_ATTACH/DETACH_RESOURCE`, `RESOURCE_CREATE_BLOB`, `RESOURCE_MAP_BLOB` (answered `MAP_INFO_POOL` + the offset in the pool), `RESOURCE_UNMAP_BLOB`, `SUBMIT_3D`, `SET_SCANOUT_BLOB` |
| `src/gpu3d.h` | What the device asks of a renderer (`xh_gpu3d`), so the tests can put a recording one there |
| `src/gpu3d.c` | `xh_gpu3d_udmabufs`: guest physical segments of the RAM memfd as dma-bufs (`UDMABUF_CREATE_LIST`), one where the blob fits udmabuf's limits, several in a row ("chunks") where it does not |
| `src/gpu3d_kgsl.c` | The renderer: drm2kgsl, with what virglrenderer.c and crosvm's rutabaga are around it in a DroidVM; the chunk lists of resources made of several udmabufs |
| `drm2kgsl/config.h` | The `config.h` of the virglrenderer sources the Makefile compiles |
| `drm2kgsl/patches/*.patch` | This project's changes to `drm2kgsl_renderer.c` (section 2.1). The Makefile applies them, in name order, to a copy in `build/android/drm2kgsl/patched/` and compiles that; `external/virglrenderer` stays at its pin |
| `drm2kgsl/oneios_drm2kgsl.h` | The functions the patches add for `gpu3d_kgsl.c` |
| `drm2kgsl/oneios_gpu_policy.h` | The GPU's per-process policy as pure functions: each context's class, its KGSL priority, the level by frame deadline (section 2.2b; `tests/test_gpu_policy.c`) |
| `drm2kgsl/host_c11.h` | Only for the host test's build of those sources |
| `tools/gpuctl.c` | The renderer alone, for the phone (section 4) |

**drm2kgsl is linked in, statically. There is no helper process.** The Makefile compiles sixteen sources of
`external/virglrenderer` (Droid-VM's fork at the pin of `scripts/setup/get-references.sh`): the renderer, the DRM
context and fence code, the context and resource tables and the mesa utilities under them. `virglrenderer.c` itself
is left out: it needs the GL renderer (epoxy, EGL) and libdrm, which a static Android binary has not. The three
symbols it wants from Android's liblog and mesa's `os_misc.c` are in `gpu3d_kgsl.c` and go to xnuhost's log.
Without `external/virglrenderer` xnuhost still builds, with the 2D device, and says so at start.

**Memory.**
- The RAM memfd is now created sealable and sealed against shrinking (`mem.c`): udmabuf takes no other memfd.
- Guest pages: every buffer object is the guest's own memory (`MSM_BO_GUEST_ALLOC`, a `HOST3D_GUEST` blob with
  `CREATE_GUEST_HANDLE`). The device checks the segments (guest RAM, whole 4 KiB pages, at least the blob's size),
  the renderer makes udmabufs of them, hands them to the context and KGSL imports each and binds them at the GPU
  address the guest chose. Nothing is copied.
- **udmabuf's limits.** The kernel caps one udmabuf at `size_limit_mb` MiB and `list_limit` runs of adjacent pages:
  64 and 1024 on the S24 Ultra (the kernel's defaults). A guest blob can be 256 MiB of single pages
  (`MaxBlobEntries` in `DroidVMVirtioGpu3D.cpp`), and an 18 MiB framebuffer of scattered 16 KiB pages is already 1152
  runs. So `xh_gpu3d_udmabufs` cuts a blob into chunks, in the blob's order: adjacent segments are joined, and a chunk
  ends where the next page would pass either limit (a run is cut in the middle when the chunk is full). Each chunk is
  one udmabuf and one KGSL object; drm2kgsl binds them one after another at the blob's GPU address with a single
  `BIND_RANGES`. A blob that fits is one udmabuf, as before. The limits used are the kernel's
  (`/sys/module/udmabuf/parameters`), but never more than 64 MiB and 1024, so the PC splits as the phone does; not
  readable means the defaults. xnuhost logs them at start (`guest pages in udmabufs of up to 64 MiB and 1024 runs`).
  Nothing in the kernel is changed for this (section 4.2 has why not).
- **A kernel that refuses a large udmabuf (ENOMEM; S25 Ultra, 2026-11-19).** Before Linux 6.10 udmabuf keeps a
  udmabuf's page array in one `kmalloc_array`: 8 bytes a page, 128 KiB (order 5) for 64 MiB, physically contiguous.
  On the S25 Ultra's 6.6 kernel with One UI up for hours that allocation failed (dmesg `gpuctl: page allocation
  failure: order:5`, the ioctl ENOMEM; `gpuctl large` FAILED with 3 GB free). `xh_gpu3d_udmabufs` now halves the
  limit and splits again on ENOMEM, down to 4 MiB, and keeps the lower limit for the process; one line says so
  (`xnuhost: gpu: udmabuf: the kernel refused a 64 MiB udmabuf (ENOMEM: ...); udmabufs of at most 32 MiB from now
  on`). On the phone: `gpuctl large` then PASS (the 96 MiB blob as 3 udmabufs of 32 MiB, both submits retired, 0
  faults); the build without it failed every time in the same minutes.
- **The fence table (S25 Ultra, 2026-11-19).** drm2kgsl exports a KGSL fence fd per submit on GPUs that do not use
  the wait-timestamp path (the Adreno 830 by default); `drm_timeline_submit_fence` hands it to `virgl_fence_set_fd`,
  whose table virglrenderer's own init makes and xnuhost (which does not call `virgl_renderer_init`) never made: a
  NULL dereference at the first `GEM_SUBMIT` (`gpuctl submit` SIGSEGV in `virgl_fence_set_fd_locked`, in runtime
  0.1.8 and in this branch's build alike). `gpu3d_kgsl.c` now calls `virgl_fence_table_init` beside the context and
  resource tables. On the phone: `gpuctl submit` PASS (fence retired after 0.68 ms, 0 faults). The S24 (Adreno 750)
  and S26 (840) take the timestamp path and never reached the table.
- A resource made of several udmabufs: virglrenderer's resource holds one fd (the first chunk's); the whole list is
  kept by `gpu3d_kgsl.c` under the resource id until the resource is gone, and a second context that attaches the
  resource (`CTX_ATTACH_RESOURCE`: an IOSurface shared between processes, the display's surface) imports every chunk
  again. Cost: one fd per chunk in xnuhost plus one per chunk in each context that uses the resource.
- The pool: 8 MiB of the memfd between the kernel's window and the boot framebuffer (`main.c` `GPU_POOL_BYTES`),
  named to the guest as `/arm-io/virtio-gpu` `drm-host-pool` (base, size) and to drm2kgsl as its arena. It holds each
  context's 16 KiB response buffer; drm2kgsl keeps its first 2 MiB unused. The kernel's window is 8 MiB smaller
  for it unless `--gpu 2d`.

- **No separate GPU pool (fix-fixed-memory, 2026-11-13: asked for, not built, and why).** The owner asked for a
  preallocated host pool (1.0-1.3 GiB, `gpu-pool=`) serving the guest's blobs as udmabufs over pool ranges. Read end to
  end, there is no per-blob host allocation to pool: every Turnip BO is `HOST3D_GUEST` / `MSM_BO_GUEST_ALLOC`
  (`DroidVMVirtioGpu3D.cpp` `createBlob`: `taskPages`/`guestPages` from XNU's own VM; drm2kgsl's `gem_new` refuses any
  other: "this host allocates no BO backing"), and the udmabufs are over **the guest's RAM memfd**. backboardd's
  936 MiB of "own task" blobs in the c2d281a session were part of the guest's 6,254 MiB in the host's RAM, not beside
  it. A host pool would be memory iOS cannot use unless the guest kernel driver carved its BOs from a host range
  (Droid-VM's `--pre-alloc drm-guest-mb` with a guest-side buddy allocator): a change in `DroidVMVirtioGpu3D.cpp`, the
  widgets agent's IOSurface path, a larger `0024` pool range (64 MiB today, and pool pages fail `copyin`), and nothing
  of it runs on the PC (no KGSL). So the GPU's memory is held fixed by holding the RAM fixed (`ram-giveback=0`, the
  default since fix-ram-locked, 2026-11-15;
  [booter.md](booter.md) 2.2): the blobs' pages are prefaulted and locked with the rest and never given back. What stays
  per blob on the host is KGSL's and udmabuf's own kernel memory (page arrays, sg tables, IOMMU tables: about 1 % of the
  blob bytes [estimate]); the fixed-RAM `memory:` line prints KGSL's per-process files for xnuhost so the next phone boot
  shows whether that grows. The cost per blob (udmabuf, import, bind: `blobs made N, mean X us`) is unchanged.

### 2.1 The drm2kgsl patch (`drm2kgsl/patches/0001-vbo-headroom-and-chunked-guest-blobs.patch`)

Two changes to Droid-VM's `drm2kgsl_renderer.c` at the pin, marked `ONEIOS` in the code:

1. **The VBO leaves room.** drm2kgsl reserves the guest's GPU address range as one virtual buffer object, the
   largest of 1 TiB, 256, 192, 128, 64, 16, 4 GiB the kernel grants. It now takes a size only if a second
   reservation of `DRM2KGSL_VBO_HEADROOM_GB` (default 32; 0 turns the check off) fits beside one of that size, and
   steps down otherwise. Both are tried first as reservations without the zero page mapped
   (`KGSL_MEMFLAGS_VBO_NO_MAP_ZERO`) and released, then the VBO is made. Section 4.1 has why: on this phone the
   256 GiB size is exactly KGSL's whole range.
2. **Chunked guest blobs.** `drm2kgsl_renderer_set_guest_blob_chunks` (several dma-bufs parked for the `get_blob`
   that follows, which imports each and binds them in a row) and `drm2kgsl_renderer_attach_chunks` (a second context
   importing such a resource). A chunked object is mapped for `GEM_UPLOAD` as its chunks in one view, rebound by
   `GEM_SET_IOVA` as a whole, and freed chunk by chunk (unbind, free, close). With one dma-buf everything goes the
   way it went.

### 2.2 `drm2kgsl/patches/0002-power-constraint-at-the-start-of-a-burst.patch`

drm2kgsl runs a compositor queue's submissions at the GPU's highest level (a KGSL power constraint) while it submits at
`DRM2KGSL_PWR_CONSTRAINT_MIN_RATE` a second (60; upstream). iOS's render server draws sparse frames for a touch or a clock tick,
and with that rule alone each ran at the governor's idle clock: 22-31 ms from submission to done. Constraining every submission
(`MIN_RATE=0`, phone, 2026-11-11) gave 8-10 ms, but also held the top clock through a steady 40-50 frames a second that a still
lock screen kept drawing (section 5.1), with the SoC at 68 C. The patch adds: the first `DRM2KGSL_PWR_CONSTRAINT_BURST` (2)
submissions after a pause of 100 ms or more are constrained too. So a touch's first frames and a sparse update run at the top
clock, a sustained animation at 60 a second or more as upstream, and anything slower and steady is the governor's. The rate
rule's hysteresis (it stays on down to half its rate) follows the rate rule's own answer, not a burst's, or a burst would have
kept a 45 fps redraw constrained. `MIN_RATE=0` still constrains every submission; `BURST=0` is upstream's rule alone. Only
queues that ask are constrained (the render server's: `context N: constrained ...` in the log). drm2kgsl's matching vCPU
clamp looked for threads named `crosvm_vcpu*` (xnuhost's are `xnu-cpuN`: `vCPU uclamp.min 1024: 0 of 0 threads`); since 2026-11-15 its
patch 0008 hands the value to xnuhost (`drm2kgsl_vcpu_uclamp`), which sets it on the vCPU threads and, at each release, on
the iOS threads they run (`docs/booter.md` 2.6a).

### 2.2a `drm2kgsl/patches/0005-clock-held-between-frames.patch` (2026-11-12)

**Since 2026-11-15 the rule below is `gpu-level=hold` only; by default xnuhost decides the level per frame (section 2.2b)
and drives this hold itself. 2.2's burst and rate rules and 0006's follow rule apply only before xnuhost sets a level
(gpuctl).**

On the phone with every app drawing (diagnostic session of 2026-11-12, clocks uncapped) the render server's frames took
5-18 ms from submission to done at 231 MHz with the owner swiping, KGSL 15 % busy: the burst rule constrained a
frame's own submission, KGSL dropped the constraint about 80 ms (its idle timer) after it, and the governor, seeing
10-20 % busy, kept the lowest level, so every frame started at the bottom and the clock ramped inside it. A sustained
animation (whose submissions keep the constraint alive) ran the same frames in about 2 ms (2026-11-11). Now:

- every submission of the render server's queue carries the constraint (`DRM2KGSL_PWR_CONSTRAINT_MIN_RATE` default 0;
  the burst rule stays for a non-zero rate);
- while that queue submits and for `DRM2KGSL_PWR_HOLD_MS` (150; 0 turns it off) after its last submission, a thread
  of the renderer submits 4 `CP_NOP`s every 40 ms on a KGSL context of its own (its own `/dev/kgsl-3d0` file, kernel
  timestamps) that carries the same constraint, so KGSL renews it and the next frame starts at the top level; then
  KGSL drops it and the governor decides as before;
- KGSL's thermal limit (`thermal_pwrlevel`) still caps the level the constraint asks for.
- `0006-hold-follows-every-client.patch`: within `DRM2KGSL_PWR_FOLLOW_MS` (1000; 0 turns it off) of the render
  server's last submission, any other context's submission extends the hold too. On the phone (14:12 boot,
  2026-11-12) the hold made the render server's frames 2.9-4.0 ms, but opening Settings its frames took 25 ms with the
  hold started 3 times in 10 s: the app's own GPU work, which the render server waits for, ran at 231 MHz. A client
  that keeps submitting with the screen still does not hold the clock past that second.

Log: once `drm2kgsl: clock hold: the top level from the render server's submissions to 150 ms after them` (or
`clock hold: off (reason)`), and in the 10 s host line `clock held +N times, keep-alives +M` (a hold is a run from
the first frame after a pause to 150 ms after the last; M about 25 per second of holding). What to expect: KGSL
`gpuclk` at the top level while the screen moves and for 150 ms after, the governor's level otherwise; the host
line's `submit->retired` near 2 ms. Heat: the GPU at the top level whenever iOS draws (a still screen draws nothing);
the thermal agent's caps apply. Host tests pass with it (they do not drive a deadline queue, so the hold itself is
not exercised off the phone); not yet run on the phone.

### 2.2b The level by deadline, and each context's priority by its owner (fix-gpu-perf, 2026-11-15)

**What the path did until now (from the code).** The render server's (backboardd's) Turnip queue asks drm2kgsl for a
deadline queue (`DRM2KGSL_SUBMITQUEUE_DEADLINE`); drm2kgsl made its KGSL context with `KGSL_CONTEXT_PWR_CONSTRAINT` and,
with 0005's `MIN_RATE=0`, set KGSL's highest level (`KGSL_CONSTRAINT_PWR_MAX`) on it at **every** submission; 0005's hold
kept a keep-alive context renewing that constraint to 150 ms after each render-server submission, and 0006 let any other
context's submission within a second of one extend the hold (WidgetRenderer, iconservicesagent and the poster extensions
included). The phone's log says it: `context 4: power constraint at the highest level`, `context 5: constrained while it
submits at an animation's rate`, `clock hold: the top level from the render server's submissions to 150 ms after them`.
So the GPU sat at its top clock for every frame the render server drew, needed or not (a still lock screen redrawing at
40-50 a second: the whole time), and background work kept it there. Every queue had the same KGSL priority (drm2kgsl
offers one timeline, so `KGSL_CONTEXT_PRIORITY_UNDEF`, the kernel's default), so a background context's work queued
level with the front app's and the render server's. On a real iPhone the AGX firmware picks the GPU's clock per frame from
Core Animation's work-interval deadlines; nothing of that reached KGSL here.

**Now** (`drm2kgsl/oneios_gpu_policy.h`, `src/gpu3d_kgsl.c`, `drm2kgsl/patches/0008-deadline-level-and-class-priority.patch`):

- **The level follows the frame's deadline.** xnuhost decides it for every GPU submission (a SUBMIT_3D with a
  `GEM_SUBMIT`) of the render server, and of any other non-background context within a second of a render-server frame.
  The budget is the work interval's deadline when the guest sends one (the CPU agent's signal, below), otherwise the frame
  cadence: 8.3 ms (120 Hz) for a frame after a pause, the render server's average frame interval during a burst, at most
  16.7 ms. A frame's GPU time is measured on the host from its submission (or the ring's previous retirement, if later) to
  its KGSL timestamp's retirement, and averaged per level (top, governor's, the first frame after a pause). A frame gets
  the top level (`PWR_MAX` on the deadline queue, and the keep-alive hold to 150 ms after it) only if it would take more
  than 80 % of its budget at the governor's clock: after a pause, its time there if known, else its time at the top times
  KGSL's clock ratio (`/sys/class/kgsl/kgsl-3d0/gpu_available_frequencies`, read once: top over lowest, 4.0 if unreadable);
  during a burst at the governor's, as soon as one frame (nearly) misses. At the top it comes back to the governor after 8
  frames in a row that would fit at the lowest clock (32, then up to 64, after a frame missed at the governor's). Easy frames
  (clock ticks, a still screen's redraws, typing, light animations) leave the clock to KGSL's governor; heavy ones (a
  120 Hz scroll of 3 ms frames) keep the top for as long as they come. Nothing new is written anywhere: KGSL's own
  `KGSL_PROP_PWR_CONSTRAINT` as before, on our own KGSL contexts, inside KGSL's thermal limit.
- **Background contexts at the lowest level at a still screen, and only when nobody waits for it** (`og_lowest_for`,
  fix-gpu-widgets). Their queues are made with `KGSL_CONTEXT_PWR_CONSTRAINT` and carry `KGSL_CONSTRAINT_PWR_MIN` from
  their next submission once no counted frame came for 500 ms, `NONE` again otherwise (an ioctl only at a change). KGSL's
  lowest level is the whole GPU's, so it is not asked while any non-background context has a fence not yet retired (that
  work would run at the lowest clock too: a widget renderer drawing at a still screen counts no frame), while another
  process reads the context's surfaces, or once the context's own oldest fence has waited 50 ms (`bg_bound_us`; aging:
  that work runs at the governor's clock and is done well inside Metal's 100 ms wait slice). A submission of any
  non-background context within 200 ms of a background lowest level gets the top level once (the render server's first
  frame did already): KGSL keeps a constraint until it expires and lets only a faster one end it sooner. KGSL takes a
  constraint only if it is faster than the one in force, so this never slows the render server's top level. Background
  contexts never start or extend the hold. `gpu-priority=0` turns the lowest level off.
- **Each context's KGSL priority is its owner's class**, given when its queue is made (DRAWCTXT_CREATE's priority bits;
  KGSL cannot change it later): the render server and the front app 4 (the second ringbuffer, which preempts the third),
  everything else 8, background included. From #42 to fix-gpu-widgets background was 12 (the fourth ringbuffer): KGSL runs
  a lower ringbuffer only while every higher one is empty, so those fences had no bound, and a queue keeps the class its
  context had when the queue was made (by name, or by the role at the context's creation) for good. Within one
  ringbuffer KGSL takes its contexts in turn: that is a background context's minimum share now. None takes the first
  ringbuffer (0-3, Android's compositor's). A priority this KGSL refuses: the queue is made without one, and said once.
- **The class** (`og_class_of`), in order: the name `xnu:backboardd` (the render server); the name `SpringBoard` (front);
  **whether the render server reads the context's surfaces**: xnuhost notes the first guest page of every blob a context
  makes over guest pages (`og_pages`, a cache of 8192 entries); when the render server's context makes a blob over the
  same first page as another process's (an IOSurface it imports, as the guest's `oneios-gpu-pixels` "pages of another
  process's surfaces" matches them), that context is `shown` and never background again, whatever its name or role says
  (`gpu: context N xnu:NAME: the render server reads its surfaces: default now, not background`); then **process names**
  that never draw what the user sees: `photoanalysisd`, `mediaanalysisd`, `assetsd`, `searchd`, `analyticsd`, `suggestd`
  (background; each one's reason is in `oneios_gpu_policy.h`), replaceable with `ONEIOS_GPU_BACKGROUND=` /
  `ONEIOS_GPU_FRONT=` in xnuhost's environment; then **the guest's hint**: the submitting task's effective role
  (`TASK_POLICY_ROLE`, which RunningBoard sets: foreground, control, graphics server, user-init -> front; background,
  throttle, non-UI, DarwinBG -> background), the thread's DarwinBG and its QoS (maintenance, background, utility ->
  background). The hint comes with every fenced submission, so an app sent to the background stops counting for the level
  at once. An older guest sends none: the name decides. Until fix-gpu-widgets the name list also held `WidgetRenderer*`,
  `*Widget*`, `*Poster*`, `iconservices*` and `*Thumbnail*`: home-screen, lock-screen, Today and StandBy widgets, the lock
  screen's poster and the icons, all of which the user sees, ran at priority 12 and at the lowest level.
- **The hint's channel** (guest: `gpu/OneiOSAdreno.cpp` `oneios_gpu_hint`, called from the staged
  `DroidVMVirtioGpu3D.cpp` on the client's own thread, `tools/oneios-tool/crates/oneios-kernel/src/staged/gpu.rs`): CTX_CREATE's
  `context_init` bits 8-23 (beside the capset id) and the SUBMIT_3D header's three padding bytes: [0] `0x80` | `0x40`
  DarwinBG | role, [1] QoS, [2] time to the frame's deadline in 250 us units. The host reads them in `virtio_gpu.c` and
  hands them to the renderer (`xh_gpu3d.hint`). **The CPU agent's signal** (fix-host-overhead's hosted CLPC: thread groups,
  work intervals, RunningBoard roles) is read through two weak functions in `OneiOSAdreno.cpp`, whose defaults say "not
  known": `int oneios_clpc_thread_role(thread_t)` (the thread group's role as a `task_role_t`, or -1) and `uint64_t
  oneios_clpc_frame_deadline(thread_t)` (the work interval's deadline in mach absolute time, or 0). A strong definition in
  that work replaces them; nothing else changes (docs/agents.md).
- **Switches** (xnuhost.conf or `--set`): `gpu-level=deadline` (default), `=hold` (0005/0006's rule: every render-server
  frame at the top, to 150 ms after it), `=governor` (never asked); `gpu-priority=0` (the queues' priority as the guest asks,
  upstream's rule, and no queue made able to carry the lowest level, so neither applies). drm2kgsl's own `DRM2KGSL_PWR_HOLD_MS` (150) still sets the hold's length. Before xnuhost sets a level
  (gpuctl) drm2kgsl keeps 0002-0006's rules.

Log lines (xnuhost's log):

```
gpu: level: by deadline (the top only for a frame that would miss 8.3 ms at 120 Hz, or its work interval's deadline, at the governor's clock); KGSL's clocks 231-903 MHz (top/lowest x3.87); priority by the owner's class on (render server and front 4, default and background 8; background at the lowest level at a still screen); background by name (never on screen): photoanalysisd,mediaanalysisd,assetsd,searchd,analyticsd,suggestd
drm2kgsl: clock hold: the top level only for frames that need it (xnuhost's deadline policy), to 150 ms after them
drm2kgsl: context 5: a deadline queue: at the top level only for frames that would miss their deadline (xnuhost's policy)
drm2kgsl: queue 7 of xnu:photoanalysisd: background, KGSL priority 8
gpu: context 12 xnu:photoanalysisd: background (by name; role 0, QoS 4), KGSL priority 8
gpu: context 24 xnu:WidgetRenderer_Default: background (by the guest's role; role 6, QoS 5), KGSL priority 8
gpu: context 24 xnu:WidgetRenderer_Default: the render server reads its surfaces: default now, not background
gpu: 10 s level: frames 610, at the top 40; up +2 down +2; missed at the governor's +0, over budget +1; GPU time at the top 900 us, the governor's 2100 us, after a pause 2600 us; frame interval 8400 us; background submissions at the lowest +35 (kept off it: others' work queued, surfaces read, or waited 50 ms +12; ended by others' work +3)
gpu: 10 s fences over 100 ms (each one of the guest's fence timeouts): xnu:photoanalysisd 2 (max 130 ms; background), xnu:Foo 0 (max 0 ms, one waiting now 240 ms; default)
drm2kgsl: context 9: power constraint at the lowest level
```

(examples, not from a run.) `gpu: context` comes once per context (two per process) and when its class changes: a
process whose contexts keep coming back is making Metal devices again and again. The 10 s line says how much of the
render server's work needed the top; `over budget` is frames that took longer than their budget at any level (jank).
**`gpu: 10 s fences over 100 ms`** (fix-gpu-widgets, a lasting line, only when there are any) names the processes whose
fences took 100 ms or more from submission to retirement on the host in those 10 s (count, longest, class), and any
whose oldest fence has been waiting that long now. Metal's runtime waits for a fence in slices of 100 ms and waits again
after each (`metal2vulkan` `command_buffer/completion.rs` `WAIT_SLICE`; a wait never fails on time, it only counts); the
tunnel counts each slice that runs out as one of `oneios-gpu-report`'s `fence timeouts`. So that guest figure is "fences
over 100 ms", and this line says whose.

**The widgets' GPU starvation (fix-gpu-widgets, 2026-11-15).** On the phone (main 8644ae9 with the v0.1.9 runtime,
`ram=10G pen=auto`): `gpu: context 24 xnu:WidgetRenderer_Default: background (by name (STOPGAP list); role 1, QoS 6),
KGSL priority 12` and `drm2kgsl: queue 9 of xnu:WidgetRenderer_Default: background, KGSL priority 12`; `gpu: 10 s host:
backboardd fences 84, submit->retired mean 6654 us max 49783 us; ... other fences 85, mean 181112 us`; the guest's
`oneios-gpu-report: ... fence timeouts +5`; no KGSL fault, reset or crash. The guest's role was foreground (1) at QoS
user-interactive (6), so the name list alone made it background. From the code: priority 12 is the fourth ringbuffer,
run only while the other three are empty; and the screen was still, so every submission of WidgetRenderer_Default (and of
the other listed processes) put the whole GPU at KGSL's lowest level for KGSL's expiry after it, while its own six
surfaces' work queued behind itself. Proven from the counts: the fences of every process but the render server took
181 ms on average and five of Metal's 100 ms wait slices ran out. Not proven: how much of the 181 ms each rule caused
(the host's line gave no per-process figure then; the new `fences over 100 ms` line does). The white widgets themselves
have another cause (chronod cannot save widget snapshots without an HEVC encoder: `fix-widget-snapshots`); this fix is
the starvation and the fence timeouts. The fix: the name list keeps only daemons that never draw what the user sees, a
context whose surfaces the render server reads is never background, no class is put under the default's ringbuffer, and
the lowest level is not asked while anyone else's work is queued, while someone reads the context's surfaces, or after its
own fence has waited 50 ms (above). The phone lines that will prove it: `gpu: context N xnu:WidgetRenderer_Default:
default` or `... the render server reads its surfaces: default now, not background`, `drm2kgsl: queue N of
xnu:WidgetRenderer_Default: default, KGSL priority 8`; `gpu: 10 s host: ... other fences N, mean` in single-digit ms
(below 10000 us); the guest's `oneios-gpu-report: ... fence timeouts +0`; no `gpu: 10 s fences over 100 ms` line naming
WidgetRenderer_Default.

**Tested on the PC** (no KGSL): `tests/test_gpu_policy.c` (`make -C runtime/xnuhost test`; 166 checks: classes from
names, hints and `shown`, priorities, the surface table, the level for each kind of stream, deadlines, background, the
lowest level's rules, the follow window, the three modes, and the starvation model below) runs here. Its last part runs the same frame streams under `gpu-level=hold` and `=deadline` (frames at the governor's
lowest clock taken as 4 times their top-level time, the hold 150 ms), the share of time the clock is held at the top:

| Stream (10 s) | hold (before) | deadline (now) | frames over budget, both |
|---|---|---|---|
| still lock screen redrawing, 45 frames/s of 0.4 ms | 100 % | 3.1 % | 0 |
| clock tick, 1 frame/s of 0.3 ms | 15 % | 1.5 % | 0 |
| typing, a key every 150 ms: 3 frames of 1 ms at 120 Hz | 100 % | 1.7 % | 0 |
| scrolling, 120 frames/s of 3 ms | 100 % | 100 % | 0 |
| a light animation, 60 frames/s of 0.8 ms | 100 % | 2.7 % | 0 |

These are the model's numbers, not the phone's. **The starvation model** (fix-gpu-widgets, `starvation()` in the same
test): a GPU in 50 us ticks with KGSL's rules as the model takes them (ringbuffers by strict priority, a higher one
preempting; in a ringbuffer a job runs to its end and the contexts take turns, up to 5 jobs each; the top clock while a
`PWR_MAX` holds, 4 times slower while a `PWR_MIN` holds (80 ms after the submission that set it), 2 times slower at the
governor's: assumptions, not measurements). A still home screen, 10 s: once a second WidgetRenderer_Default (a non-UI
process at utility QoS to the guest, the worst its hint can say) redraws 6 surfaces, one fence each, and 2 ms after the
last the render server composites 3 frames of it; photoanalysisd computes all the time (8 ms jobs). Under #42's rules
(widget background by name, priority 12, the lowest level whenever the screen is still) and now:

| Case | WidgetRenderer fences: mean / max, #42 -> now | over 50 ms | over 100 ms | photoanalysisd max | time at the lowest |
|---|---|---|---|---|---|
| small widgets (1 ms a surface) | 34.6 / 83.5 ms -> 8.7 / 19.4 ms | 10 -> 0 | 0 -> 0 | 51.0 -> 32.0 ms | 45.9 % -> 44.2 % |
| heavy widgets (5 ms a surface) | 88.1 / 154.2 ms -> 19.5 / 38.9 ms | 50 -> 0 | 22 -> 0 | 105.5 -> 32.0 ms | 43.2 % -> 42.1 % |
| heavy, SpringBoard draws a frame too | 26.5 / 44.9 ms -> 22.2 / 41.9 ms | 0 -> 0 | 0 -> 0 | 36.1 -> 34.0 ms | 41.9 % -> 41.8 % |

(In the third case SpringBoard's frame, a counted one, ended the lowest level under #42's rules too.) The heavy case
under #42's rules is the phone's pattern (a mean near 90 ms, fences over Metal's 100 ms slice); the time the GPU spends
at its lowest level hardly changes, so the power it saves stays. `test_xnuhost`: CTX_CREATE's hint bits and SUBMIT_3D's
padding reach the renderer. `test_drm2kgsl`'s policy scenarios run on this PC with a stand-in for `/dev/udmabuf` (a
memfd per UDMABUF_CREATE_LIST: `/dev/udmabuf` is root:kvm here) and on the Mac's container with the real one: queue
priorities by class (the render server 4 with its constraint flag, iconservicesagent 8 without it, an app 4 in front,
8 with the flag sent to the background, photoanalysisd 8 with the flag; 13 checks), and a context whose surfaces the
render server reads (WidgetRenderer_Default non-UI: background, a queue with the flag; after the render server's blob
over its surface's first page: `default now, not background`, its next queues without the flag, also after a new hint;
two contexts of one process over the same pages change nothing; 17 checks). The memory scenarios still need the real
`/dev/udmabuf`. fix-gpu-widgets on this PC: `test_gpu_policy` 166 checks, `test_drm2kgsl` 13 + 17, `test_xnuhost` 14032 (on main 03591b6),
`test_imageset` 37, `test_display_mode`, `check-arm64` (the Android xnuhost booting the test kernel under qemu-aarch64)
all pass; `test_gpu_leaks` is skipped (no `/dev/udmabuf`). No PC boot for it: qemu has no KGSL, so no GPU context, class,
fence or level of this code runs there. **Not run on the phone.** The guest side (from fix-gpu-perf; fix-gpu-widgets
changes no guest code, so `kernel.kc` stays as it is): `HOSTED_OUT=fixgpu` built
(`xnu.macho` 55ea1a18..., `_oneios_gpu_hint` and the two weak CLPC functions in it), prelinked (audit 0 failures, 2711
paired; `stubs-check` 666 good; `kernel.kc` 49f718cb...), and booted on the PC (qemu-aarch64, `--ram 4G`,
`oneios-gpu-metal=1 oneios-adreno-selftest=1`, `--set gpu-level=deadline --set gpu-priority=1`): the accelerator at stage 5,
both self-test lines as before, launchd at +282 s, SpringBoard and backboardd at +364 s, 10 minutes with no panic, stopped
by hand. qemu has no 3D, so no context, hint or level ran there. **Not run on the phone.** The phone test is in
`docs/newtodo.md` (update of 2026-11-15).

### 2.3 `drm2kgsl/patches/0004-gpu-address-room-by-process.patch`

Every GPU context gets its own part of the VBO's GPU addresses (a KGSL page table is per process, and every guest
process shares xnuhost's). Upstream cut the VBO into 32 equal slices: 6 GiB each here, so 32 contexts. Every iOS
process that draws with Metal holds two (phone, 2026-11-12: backboardd, WidgetRenderer_Default and
iconservicesagent, `contexts +2` each), so that was 16 processes, too few once every process may have a device. The
patch cuts slices of two sizes from the VBO in 1 GiB units as contexts come, first fit: a context whose name (the
guest's `xnu:<process>`) is in `DRM2KGSL_VA_RENDER_NAMES` (default `xnu:backboardd`) gets `DRM2KGSL_VA_RENDER_GB`
(12; the render server maps every client's surfaces into its own addresses, and an iPadOS one used 1.8 GB of a 2 GB
slice at an idle home screen), any other `DRM2KGSL_VA_CLIENT_GB` (2, upstream's minimum: Turnip takes the size as
the context's whole budget). On this phone's 192 GiB: the render server's two and 84 others, 42 processes. A
context with no room is not made: one log line (`context xnu:NAME: no room for 2 GiB of GPU addresses (N contexts
hold M of 192 GiB): not made`), the device answers `CTX_CREATE` with `ERR_OUT_OF_MEMORY`, the guest's context init
fails, the plug-in reports no device and the process draws without the GPU (the path an unlisted process takes).
Each context's own line: `context xnu:NAME: GPU addresses [base, +N GB); N contexts hold M of 192 GiB`
(drm2kgsl's debug log). Host tests: `test_drm2kgsl` and `test_gpu_leaks` pass with it; not yet run on the phone.

### 2.4 `drm2kgsl/patches/0007-import-coherence-read-back.patch` (widgets, 2026-11-13)

Nothing in the guest cleans or invalidates a cache for GPU memory: the guest's pages are imported into KGSL
`KGSL_MEMFLAGS_IOCOHERENT` (upstream drm2kgsl's `kgsl_guest_memflags`, with `DRM2KGSL_NONCOHERENT` unset), so the GPU snoops the
CPUs' caches, and an IOSurface one process's GPU writes is the same memory another process's GPU or CPU reads (the
plug-in's own `sys_dcache_flush` of a surface is off on iOS 27: `NativeBridgeMetalFrontend.mm` `kSurfaceFlush`). KGSL
drops that flag without saying so where its MMU has no IO coherence (`kgsl_memdesc_init`); then a CPU write can stay in
a cache the GPU never reads, and a GPU write can be overwritten later by an older line a CPU writes back (a surface the
guest's kernel zeroed with the CPU and an app then drew with the GPU would go blank again). Whether this KGSL keeps it
has never been looked at. The patch reads each import's flags back (`GPUOBJ_INFO`: the first 256 imports, then every
64th) and counts the outcomes: kept IO coherence, dropped by KGSL, imported without it as asked (drm2kgsl's attach of
another context's dma-buf asks flags 0), not readable. Log: one drm2kgsl line for the first import of each outcome
(`guest import: KGSL kept IO coherence: asked flags 0x8c000000, now 0x... (cache mode 3)`, or `... DROPPED IO coherence
...`), and in the 10 s host report, the first time and again whenever a non-coherent count moves:

```
gpu: KGSL imports N, read back C: IO-coherent K, coherence dropped by KGSL D, not coherent as asked P, not readable U
```

`D` above 0 on the phone means guest memory is not coherent with the GPU: the fix would then be cache maintenance where
the guest hands memory to the GPU (or `DRM2KGSL_NONCOHERENT` turned the other way), not more counters. Host test:
`test_drm2kgsl`'s third scenario (the stand-in KGSL keeps or, as an MMU without IO coherence would, drops the flag; an
attach asks none): built on the Linux PC (2026-11-13), not run there (no access to `/dev/udmabuf`, section 3); the Mac's
container runs it. Not yet run on the phone.

To change it: edit a copy of the pinned file, `diff -u` against the original into `drm2kgsl/patches/`, `make`.
A new pin of virglrenderer that the patch no longer applies to stops the build (`patch -F0`).

**Threads and fences.** With a renderer the control queue is served by one thread of the device, never by a vCPU's
trap handler. A command fenced on a context's ring (`FLAG_FENCE | FLAG_RING_IDX`) is answered at once but its chain
goes back to the guest only when the ring passes the fence (drm2kgsl's timeline threads call back); a fence on the
device's own ring is returned at once. A context that is destroyed returns its held commands. A device reset
destroys the contexts and blobs on the device's thread and drops what was held.

**Two lanes** (2026-11-12). The queue's thread serves the render server's contexts (named `xnu:backboardd` at
`CTX_CREATE`), context creation and every command of no context (the display's flush, the 2D commands) at once; every
other context's commands go, in their order, to a second thread, the slow lane. A mutex (`cmd`) makes the two take
turns at the device's tables and the renderer, meant so that the render server's frame waits for at most one of an
app's blobs (1-30 ms each on the phone, 64-102 per 10 s while Settings opened), not for all of them; until 2026-11-19
it did not hold (next paragraph). A fast-lane command that names a resource the
slow lane has not made yet (an app's surface the render server attaches, the unref of an app's blob) waits for the slow
lane's commands that came before it and runs again. A device reset drops the slow lane's chains of the old queue. Test:
`test_virtio_gpu3d` (all its contexts are the slow lane's now, and one case holds an app's blob while the render
server's submission is answered). Ran in the S25 Ultra's sessions of 2026-11-19 (runtime 0.1.8 to 0.1.12).

**The render server's lane first** (2026-11-19, `virtio_gpu.c` `fast_lock`, `slow_lock`). Two faults let an app's
blobs hold the render server's frames back for more than one blob:
1. The queue's thread took `cmd` only to choose a command's lane (it reads the context table), so while the slow lane
   made a blob the queue's thread could not even hand the next command on, and every command behind it waited.
2. `cmd` is a plain mutex: the slow lane, with a queue of an app's commands, unlocked it and locked it again before the
   queue's thread it had just woken could run, blob after blob (session 6 made 311-2458 blobs per 10 s in its first
   minutes, at a mean of 352-1217 us and up to 13-27 ms each, `gpu: 10 s host` lines).

Now the lane is chosen under its own lock (`lanes`, which the writers of the context table hold too, inside `cmd`),
and the slow lane gives way before each of its commands while the queue's thread waits for `cmd` (`fast_waiting`;
`slow_yield` and `turn_cv` under `pl`): a frame waits for at most the blob in progress. A lasting line, every 10 s
while the render server's lane runs commands: `gpu: 10 s: the render server's lane: N commands, K waited over 1 ms for
an app's command (longest X us); the app lane gave way Y times`. Test: `test_virtio_gpu3d`'s second lanes case (an
app's blob held, two more queued behind it, then the render server's submission): the submission runs after 1 of the 3
blobs; with the giving way taken out, after all 3 (3 runs of 3 on the PC). ThreadSanitizer: no report on the new state
(what it reports in that test is the older case's polling of guest memory, as a guest would after the used ring).
Not changed: the cost of a blob itself (the udmabufs are about a quarter of it on the phone, then drm2kgsl's import and
bind, under `cmd`), and the time an app takes to open. Not yet run on the phone.

**Display.** `SET_SCANOUT_BLOB` makes a guest blob the scanout; `RESOURCE_FLUSH` copies its rows from the guest's
pages to the display (a CPU copy per frame: crosvm's zero-copy import to the compositor is not done here).
Since 2026-11-12 the copy goes straight from the guest's pages into the display's buffer, walking the blob's segments
once per flush; before, each of the 3120 rows went through a row buffer and searched the segment list from its start
(about 1100 segments of 16 KiB pages for a 1440x3120 frame). On an M4, for that frame: 4.2-10.6 ms before, 2.0-3.3 ms
after (a stand-alone copy of both loops; not measured on the phone). xnuhost logs the copy every 10 s while frames
come: `display: 10 s: flushes N, copy mean X us max Y us (Z MiB)`. The fast lane's thread does the copy, so the render server's
next commands wait behind it. On the S25 Ultra (2026-11-19, 1080x2340, the CPU floors pinned at their tops by the
hand-made switch script then staged): mean 0.7-1.8 ms, max 1.3-20.6 ms per 10 s, up to 1202 flushes in 10 s.
**The fast lane's thread at uclamp.min 1024** (2026-11-19, `virtio_gpu.c` `frame_path_clamp`): sched_setattr on
itself when it starts, KEEP_POLICY and KEEP_PARAMS (SCHED_OTHER, its nice; no realtime policy), so the render server's
submissions and the scanout copy run at the top clock of whichever core they land on, as the vCPU threads already do
with their own clamps. Why now: the fork's switch leaves One UI's CPU floors to the governor (`cpuinfo_min_freq`),
and a copy that starts on a core at a low clock would wait for the governor's ramp; the clamp counts only while the
thread runs. Line: `gpu: the queue's thread (the render server's commands, the scanout copy) at uclamp.min 1024 while
it runs` (or `... keeps the governor's clock: uclamp.min not set (ERROR)`). The display helper's copy loop has the same
(`runtime/display/README.md`). Not yet run on the phone. The guest's `oneios-display-report` `done=` of a swap (128-211 ms on the phone,
2026-11-12) runs from the swap's validation to its transfer: the frame's GPU work, then this flush, each behind
whatever the device thread is doing (blob creations: 0.8 ms each, up to 45 ms in a storm).
The guest side is `kernel/patches/oneios-hosted/display/` (its README): iOS's framebuffer hands each of
`backboardd`'s surfaces to this device, as a guest blob with a renderer and as a 2D resource over the surface's
pages without one (the PC). What the 3D path still needs from the display is listed there.

**Options.** `--gpu auto` (default: 3D when `/dev/kgsl-3d0`, `/dev/udmabuf` and `/dev/dma_heap/system` open and
KGSL takes the probe), `--gpu 3d` (or do not start), `--gpu 2d`. The reason for 2D is in the log (`gpu: 2D only: ...`).
drm2kgsl's own switches are environment variables it reads (`DRM2KGSL_PRIORITIES`, `CROSVM_DRM2KGSL_DIAG=1`).

**Open files.** Every guest BO is an fd per udmabuf chunk in xnuhost and one more in each context that imports it,
and every Metal client is a KGSL fd and a dma-heap fd. The renderer's start raises the soft `RLIMIT_NOFILE` to the
hard limit (no privilege needed; `gpu: open files: soft limit N -> M` in the log when it changed). Droid-VM's crosvm
ran out of fds under GFXBench before it did the same.

**The host's share of a frame.** The guest's GPU report times a render-server frame from submission to the fence it
sees (9-11 ms on the phone on 2026-11-12, with KGSL 7 % busy). `gpu3d_kgsl.c` times the host's part, one line per 10 s
while fences retire: `gpu: 10 s host: backboardd fences N, submit->retired mean X us max Y us; submit calls mean X us max
Y us; other fences N, mean X us; blobs made N, mean X us max Y us (udmabufs X us of it); clock held +N times, keep-alives +M`. "blobs made" is the host's part of each guest BO
(udmabufs of its pages, drm2kgsl's import and bind): every Turnip BO is one (a process drawing icons held 1335 under 1 MiB). "submit->retired" runs from the fence reaching the renderer to drm2kgsl's retire
callback (the GPU's work and KGSL's wake-up); "submit calls" is the time spent in drm2kgsl's submit. What the guest
sees beyond that is the virtio round trip and the guest's own wake-ups. The render server's contexts are those named
`xnu:backboardd`. Not yet run on the phone.

**Session rules** (`docs/booter.md` 2.9): nothing new outside the process. KGSL contexts, the VBO and the dma-bufs
are descriptors of xnuhost and go with it at SIGKILL; drm2kgsl's fence threads are ordinary threads.

## 3. Tests on the PC

`make -C runtime/xnuhost test` (also `runtime/build.sh --test`):

- `test_virtio_gpu3d` in `tests/test_xnuhost.c`, the device against a recording renderer: capsets, contexts, the
  three kinds of blob with good and bad segments, `MAP_BLOB`'s pool answer, `SUBMIT_3D` bytes reaching the renderer
  whole, fences held and retired in order per ring, a context destroyed with a command held, a blob as the scanout,
  the 2D commands beside them, a device reset. Then a generated stream: 4000 commands of every type and of none,
  with random lengths, ids, flags and segments; each gets exactly one answer or error, under ASan and UBSan.
  `XNUHOST_TEST_SEED=N` changes the stream (144 seeds were run).
- `xh_gpu3d_udmabuf` against the real `/dev/udmabuf` of the PC: three segments of a sealed memfd read back in order
  through the dma-buf, a write seen in the memfd, an unsealed memfd refused.
- The split, same file, real udmabufs read back page by page: with the limits set to 8 pages and 3 runs
  (`xh_gpu3d_udmabuf_set_limits`), 20 pages in one run become 8 + 8 + 4, seven separate pages 3 + 3 + 1, two joined
  segments and a third are cut where the first udmabuf is full, exactly the limit is one udmabuf and one page more
  is not; with the limits as on the phone, 72 MiB in one run become 64 + 8 MiB (the second begins where the first
  ends) and 1100 separate pages 1024 + 76. The PC's own limit is 2147483647 MiB, and setting it to 64 needs root,
  so the kernel *refusing* a 65 MiB udmabuf was not seen here; the phone's `gpuctl nodes` printed 64.
- `tests/test_drm2kgsl.c` (`build/host/test_drm2kgsl`, built when `external/virglrenderer` is there): the renderer
  with the patched drm2kgsl on the PC against a stand-in for KGSL's memory ioctls, `ioctl` and `open` wrapped at link
  time, the udmabufs real. The stand-in gives GPU addresses as Samsung's driver does (section 4.1): one range of
  256 GiB, a VBO as large as the range allowed, every object an address of its own. Two processes: (a) with the room
  check off the VBO is 256 GiB and the first import fails with drm2kgsl's `GPUOBJ_IMPORT failed` ENOMEM, the phone's
  result; (b) with it the VBO is 192 GiB, a 16 KiB buffer is one import and one range, 72 MiB two imports bound in a
  row by one call (64 + 8 MiB at the right offsets), 1100 pages two (1024 + 76), a blob shorter than its segments
  is bound only to its size, one longer is refused with nothing left imported, a second context imports both chunks
  and binds them at its own address on `GEM_SET_IOVA`, and at the end every chunk is unbound and freed (only the
  VBO is left). 26 checks. It models KGSL from its source; it is not KGSL.
- `tests/test_gpu_leaks.c` (`build/host/test_gpu_leaks`, LeakSanitizer on): the same renderer and stand-in through 30 cycles
  each of 72 MiB, 16 KiB and 1100-page context blobs (create, upload, attach to a second context, its own GPU address there,
  detach, unref), display blobs in two contexts, contexts destroyed with their own, others' and display resources attached,
  blobs whose `get_blob` fails, and a reset; open fds and live KGSL objects must come back each time. It found two leaks
  (fixed by `drm2kgsl/patches/0003-free-objects-of-a-failed-get-blob.patch`): a `get_blob` that failed after taking its
  object out of the blob table left the object, its KGSL objects and its udmabufs reachable from nowhere (+2 fds and 2 KGSL
  objects for a chunked blob, +1 and 1 single; a guest reaches it with a GEM_NEW at a GPU address outside its range or a
  size unlike the blob's), and a context destroyed with a dma-buf still parked for a `get_blob` kept that fd. 956 checks.
  `CYCLES=N` for more. Not covered off the phone: KGSL itself, submits and fences, the guest's driver and Metal.
- `tests/test_gpu_policy.c` (`build/host/test_gpu_policy`): the policy of section 2.2b alone, no KGSL and no udmabuf, so it
  runs on every host; it prints the before/after table of section 2.2b.
- The loader's `drm-host-pool` property (`runtime/loader` tests).
- `check-arm64`: the Android binary with the 3D code linked still boots the test kernel under `qemu-aarch64` (2D:
  no KGSL there).

Not tested on the PC: anything the GPU does (submits, fences), and KGSL itself. That is `gpuctl`.

## 4. `gpuctl`: the check on the phone

Built by `runtime/build.sh STAGE` as `STAGE/bin/gpuctl` (static). As root on the S24 Ultra:

```sh
adb push STAGE/bin/gpuctl /data/local/tmp/gpuctl
adb shell su -c 'chmod 755 /data/local/tmp/gpuctl; /data/local/tmp/gpuctl'        # nodes, routes, probe, submit, large
adb shell su -c '/data/local/tmp/gpuctl routes'                                   # one step alone: nodes|routes|probe|submit|large
adb shell su -c '/data/local/tmp/gpuctl submit -v'                                # with drm2kgsl's own log lines
```

The fork's Hardware checks screen runs it with no argument. The steps:

- `gpuctl nodes` opens the three device nodes, prints udmabuf's limits and the limits xnuhost splits by.
- `gpuctl routes` asks KGSL directly, by raw ioctls and without drm2kgsl, in processes of its own. First each way
  memory could reach the GPU, 1 MiB each, one line each with `PASS` or `FAIL <step>: <error> (<errno>)` per step:
  a **udmabuf** of memfd pages imported (`GPUOBJ_IMPORT`; what xnuhost does), a **`/dev/dma_heap/system`** buffer
  imported, a **`/dev/dma_heap/qcom,system`** buffer imported, KGSL's own **`GPUOBJ_ALLOC`** mapped; for each also
  the bind into a 4 GiB VBO and a CPU mapping written and read. Then the **address room**: a 64 KiB udmabuf imported
  beside a VBO of each size drm2kgsl tries, largest first, until one passes
  (`VBO of 256 GiB at 0x4000000000: granted; a udmabuf import beside it FAIL: Out of memory (12)`, then
  `VBO of 192 GiB ...: PASS`). Its summary line names the size that fills the range and the one that leaves room.
  Alone, its last line is `ok` or `FAILED at: routes: ...` (the udmabuf route or the room failed); in a whole run it
  only reports (`routes: FAIL: ...`) and the run goes on.
- `gpuctl probe` opens KGSL through drm2kgsl and prints the capset a guest would get (expect chip `0x43051400`, the
  Adreno 750, and on this phone `GPU addresses 0x4000000000 + 192 GiB`, not 256).
- `gpuctl submit` does what one guest context does: the context, its response buffer from the pool, `GET_PARAM`
  answered there, a submit queue, 16 KiB of its own "guest" memory imported through udmabuf and bound at a GPU
  address, one command buffer of 32 `CP_NOP`s run by the GPU, and its fence retired without a new GPU fault.
- `gpuctl large` does the same with buffers one udmabuf cannot hold, split as xnuhost splits them: **96 MiB** in one
  run of pages (two udmabufs of 64 and 32 MiB) with commands run from its first 256 bytes and from its last 64 KiB,
  and **1100 separate pages** (4.4 MiB, two udmabufs of 1024 and 76 runs) with commands run from its last page. A
  chunk bound at the wrong place leaves the GPU reading KGSL's zero page there: a fault, and the step fails. Each
  line prints the size, the count of udmabufs and the GPU address. It pins about 100 MiB while it runs.

The last line is `ok` or `FAILED at: <step>: <reason>`. It leaves nothing behind: the KGSL objects and the memory go
with the process.

What a failure means:

| Step | Likely cause |
|---|---|
| a node does not open | SELinux domain or permissions of the shell; run it from the session's domain |
| `udmabuf over the RAM memfd` | the kernel's udmabuf refuses the memfd (seal) or `list_limit`/`size_limit_mb` |
| `KGSL refused the probe` | no `KGSL_MEMFLAGS_VBO` on this kernel: drm2kgsl cannot place buffers at guest addresses |
| `the buffer's pages`, "Out of memory" | KGSL has no GPU address left for the object: the VBO fills its range (section 4.1). `routes`' address-room lines say which size does |
| `the buffer's pages`, another error | the udmabuf itself (`gpu: udmabuf over ...` in the lines above: seal, limits), or the bind into the VBO; `routes` shows the same steps without drm2kgsl |
| `routes`: udmabuf `FAIL GPUOBJ_IMPORT` with a small VBO, a heap `PASS` | this KGSL does not take udmabufs: the guest-pages design does not work here, see section 4.2 for the other route |
| `large` fails where `submit` passes | the split: a later udmabuf not imported, or bound at the wrong offset (`-v` shows drm2kgsl's lines) |
| `the fence retiring` | the command did not run, or this KGSL lacks the timestamp wait drm2kgsl uses |

### 4.1 The first run on the phone, and its cause

2026-11-11, SM-S928B, kernel `6.1.162-android14-11`, runtime 0.1.3, as root (KernelSU) from the fork's app:

```
/dev/kgsl-3d0 opens, /dev/udmabuf opens, /dev/dma_heap/system opens
/sys/module/udmabuf/parameters/list_limit    1024
/sys/module/udmabuf/parameters/size_limit_mb 64
gpu: drm2kgsl on /dev/kgsl-3d0: chip 0x43051400 (gpu id 6770), GPU addresses 0x4000000000 + 256 GiB, 1 priorities; pool 8 MiB
context 1: response buffer at pool offset 0x200000 (cache mode 1), responses from byte 16
GET_PARAM: gpu id 6770, chip 0x43051400, this context's GPU addresses 0x4000000000 + 8 GiB
  ERROR drm2kgsl: kgsl_import_dmabuf:818: GPUOBJ_IMPORT failed: Out of memory
FAILED at: the buffer's pages (udmabuf -> KGSL import -> bind): Out of memory
```

`dmesg` for the whole import: one line, `kgsl kgsl-3d0: Skipped access check`.

**The cause** [I, from the source below and these lines; `gpuctl routes` confirms or refutes it on the phone]: the
VBO drm2kgsl reserved took every GPU address KGSL has for the process, and the import had none left. In Samsung's
`graphics-kernel` ([android_kernel_samsung_sm8650-modules@3e11ddc](https://github.com/samsung-sm8650/android_kernel_samsung_sm8650-modules/tree/3e11ddcb2b63ce5af65e229e4f340ba6221bddee/qcom/opensource/graphics-kernel),
the same in `487d9a6`; Qualcomm's `gfx-kernel.lnx.15.0`/`16.0` agree):

- `kgsl_iommu.h`: a 64-bit process's objects get addresses from `KGSL_IOMMU_VA_BASE64 0x4000000000` to
  `KGSL_IOMMU_VA_END64 0x8000000000`: 256 GiB. A VBO may be as large as that range (`gpumem_max_va_size`), which is
  why 1 TiB was refused and 256 GiB granted, at `0x4000000000`: the whole range.
- `kgsl_ioctl_gpuobj_import` -> `kgsl_setup_dma_buf`: attach, map (udmabuf's `dma_map_sgtable`), then
  `verify_secure_access`, which prints `Skipped access check` for a buffer that is not from Qualcomm's mem-buf
  exporter **and returns 0**. So the udmabuf was attached and mapped; that line is not a refusal.
- then `kgsl_mem_entry_attach_and_map` -> `kgsl_mem_entry_attach_to_process` -> `kgsl_mmu_get_gpuaddr`: every object
  gets a GPU address of its own in that same range, whether it will be bound into a VBO or not.
  `_get_unmapped_area` finds no gap and returns `-ENOMEM`; nothing is logged.

A dma-heap buffer or a `GPUOBJ_ALLOC` takes the same path to the same ENOMEM, so the exporter was not the problem
and another exporter would not have helped. Why Droid-VM's phones do not hit this is not known (a guard page on
their kernels would make the 256 GiB rung fail and leave 192; a guess). The other places that can return ENOMEM
silently on this path are the SMMU mapping of the object at its own address (`_kgsl_iommu_map`: nothing mapped, or
no guard page); `routes` tells them apart: an import with only a 4 GiB VBO passes if the cause is the address range.

**The fix**: drm2kgsl takes a VBO size only if 32 GiB of addresses remain beside it (section 2.1), which on this
phone gives a 192 GiB VBO (32 contexts of 6 GiB) and 64 GiB for the objects' own addresses. Each imported object
uses its size there (aligned to 1 MiB from 1 MiB up), so 64 GiB is far more than a guest's RAM.

### 4.2 The routes considered

| Route | Verdict |
|---|---|
| **Guest pages through udmabuf, chunked** (chosen) | What the guest driver, Turnip and drm2kgsl already do (`MSM_BO_GUEST_ALLOC`); no copy; no kernel setting changed. Needs the VBO fix above and the split for udmabuf's limits. Unproven until `gpuctl` passes on the phone |
| **Host-allocated memory** (KGSL `GPUOBJ_ALLOC`, or a `/dev/dma_heap/system` / `qcom,system` buffer imported), mapped into the guest as a host blob (`BLOB_MEM_HOST3D`, `MAP_BLOB`) | Not built. It would not have avoided the failure (same address allocation). drm2kgsl at this pin has no host allocator for buffer objects (`GEM_NEW` without `MSM_BO_GUEST_ALLOC` is refused with ENOTSUP; `kgsl_alloc_thp_bo` and `kgsl_alloc_arena_bo` are left in the file uncalled), the guest's Turnip and `DroidVMVirtioGpu3D.cpp` allocate from guest RAM, and under xnuhost a host buffer would have to be placed in the guest's physical window, which is the RAM memfd (today only the 8 MiB pool is). It is the route to build **if `gpuctl routes` shows the udmabuf import failing with a small VBO while a heap or `GPUOBJ_ALLOC` passes**: `routes` tests all three so that run decides |
| **Raising `size_limit_mb` and `list_limit` as root** | Possible, not used. Both are `module_param(..., 0644)` in `drivers/dma-buf/udmabuf.c` ([Samsung's kernel@809f7ed](https://github.com/samsung-sm8650/android_kernel_samsung_sm8650/blob/809f7edaad95be2f60ce09f577fe5104d8940214/drivers/dma-buf/udmabuf.c)), so root can write `/sys/module/udmabuf/parameters/*` on a built-in udmabuf (not tried on the phone; SELinux may still refuse the write). It is a system-wide setting that lets every process with `/dev/udmabuf` (crw-rw-rw- here) pin more unevictable shmem per buffer; xnuhost can be killed, so the restore would have to be the fork's stop path on every exit; and `list_limit` would have to be 65536 for a 256 MiB blob of single pages. The split needs none of that |
| One udmabuf of all guest RAM, bound by offset | Refused by the kernel (several GiB against 64 MiB); it would also pin all of guest RAM |

## 5. Guest kernel (`kernel/patches/oneios-hosted`)

Delivered in the hosted kernel, not as a kext:

- `0005-gpu-3d.patch`: under `#if XNU_HOSTED`, `oneios_board_late_start` calls `oneios_gpu3d_start` (weak default).
- `oneios-tool kernel gen gpu`: a board archive of the hosted build only (`kernel/build-hosted.sh` adds it to the board's
  archives of the build's device repository and `liboneiosgpu.a` to the force-loaded archives; was `gpu/build-oneios-gpu.py`). It compiles `gpu/OneiOSGpu.cpp`
  and, from `external/UniXNU-droidvm/package/`, `DroidVMVirtioGpu.cpp` (the transport; staged since 2026-11-20 so that
  its control queue is as long as the device takes: QEMU's 2D device of the native bench offers 64 descriptors,
  `staged/gpu.rs` `TRANSPORT`) and `DroidVMVirtioGpu3D.cpp` (contexts, blobs over guest pages, fenced submissions,
  `droidvm_virtgpu_call`). The native kernel (`docs/native.md`) links the same archive: on QEMU "display only".
- The transport is compiled with `DROIDVM_VIRTIO_GPU_DYNAMIC=1`: its queues and command buffers (about 9 MB) are one
  wired allocation at start, not kernel bss. With them in bss the kernel's `__DATA` was 10.4 MB and did not fit the
  collection's stock layout (fable-prelink); it is 1.6 MB now.
- Boot arguments: `vgpu-3d=0` leaves the 3D half off; `vgpu-selftest=1` runs one context through the host at boot
  and logs the stage it reached (`oneios-gpu: selftest stage 8 ...` is the whole way: capset, context, response
  buffer mapped from the pool, `GET_PARAM(GPU_ID)` answered).

Checked: `HOSTED_OUT=gpu kernel/build-hosted.sh` from scratch builds and seals the kernel with the archive
(`_oneios_gpu3d_start`, `_droidvm_virtgpu_call`, `DroidVMVirtioGpu::start` defined in `xnu.macho`).

### 5.1 Metal's kernel side: NativeAdreno (native-adreno, 2026-11-11)

In the same archive (`liboneiosgpu.a`; `ONEIOS_GPU_ADRENO=0` in the build's environment leaves it out and only
compiles it; `build/oneios-gpu/adreno/status.json` says which). No kernel patch links it: `oneios_gpu3d_start` calls
`oneios_adreno_start`. `0024-gpu-pool.patch` is the one kernel change (below).

| Object | From | What |
|---|---|---|
| `NativeAdrenoPublish`, `NativeAdrenoUserClient`, `NativeAdrenoSubmit`, `NativeAdrenoMemory`, `NativeAdrenoCpu`, `AdrenoPM4.kit` | `external/NativeAdreno`, `external/AdrenoPM4`, built by Droid-VM's `build-droidvm-gpu.py` run up to its accelerator step (its edits to Publish and Memory included) | `AGXDeviceUserClient` (the user client), the published `NativeAdrenoGpu` service, execbuf and memory |
| `DroidVMGpu` | `external/UniXNU-droidvm/package/DroidVMGpu.cpp`, from a staged copy with four changes (`staged/gpu.rs` of `oneios-tool kernel gen gpu`) | NativeAdreno's hardware classes never attached; the publish; the accelerator's registration |
| `NativeAdrenoAccelerator.late` | `external/NativeAdreno/NativeAdrenoAccelerator.cpp` with `external/NativeMetal/OriginalAcceleratorABI.h` | `AGXAccelerator`, a subclass of the collection's `IOAcceleratorES`; its static initializer is out of `__mod_init_func` and runs after IOGPUFamily has loaded |
| `IOAcceleratorES-bindings`, `IOAcceleratorES-originals` | generated from `gpu/IOAcceleratorES-24A446-v54.json` | the parent's constructor and base destructor as stubs `bti c; b <name>.original`, its metaclass as an absolute symbol |
| `OneiOSAdreno` | `gpu/OneiOSAdreno.cpp` | the start, the bound-parent check, the superclass slide, the self-test, weak stand-ins for sheng's display hand-off and log export |

**The binding.** Apple's `AGXG18P` is not in the collection, so the names `AGXAccelerator` and `AGXDeviceUserClient`
are free. The parent is `IOAcceleratorES` of `com.apple.iokit.IOGPUFamily` (a root of `kernel.kc`), read from the
iPhone18,2 kernelcache by `oneios-tool prelink classes`: metaclass `0xfffffe000b976c78`, 136 bytes, 168 slots of which
only 0, 1 and 7 are its own (so a plain `IOService`, as `OriginalAcceleratorABI.h` declares and as on the iPad);
the protected constructor at `0xfffffe000a04bc50` and the base destructor at `0xfffffe000a04bcc0` (0x78 and 8
before the complete destructor; read from the code: the constructor calls IOService's with the caller's metaclass
and stores the vtable, the destructor is `bti c; b IOService::~IOService`). The build refuses a class of another
shape. XnuPrelink retargets the two stubs (`kernel.kc.prelink.json`, `native_original_branches`, owner
`com.apple.iokit.IOGPUFamily`). The metaclass symbol's value is the link address, so under xnuhost's slide
`OneiOSAdreno.cpp` checks that the live `IOAcceleratorES` is the bound one and gives `AGXAccelerator`'s metaclass the
slid superclass before `OSMetaClass::postModLoad` (as `aes/` and `display/` do). The three XNU hooks Droid-VM's
board needs are already in this kernel's board series: `OSMetaClassAdoptSuperclass` (the accelerator's chain becomes
`AGXAccelerator -> IOGPU -> IOAcceleratorES`, the user client's `AGXDeviceUserClient -> IOGPUDeviceUserClient`, so the
sandbox profiles match them as Apple's), the sandbox grant (`NativeSandboxGrantProcess`), `native_pmap_user_mappings`.

**RunningBoard's GPU role (take19, 0088).** Because of that chain, RunningBoard's `IOServiceMatching("IOGPU")` finds
`AGXAccelerator`, and its `IOGPUDeviceCreate` opens it with IOGPU's type 1, which NativeAdreno refuses (only the plug-in's
0x4149/0x4148 and the markers are served), so each app transition logs "setGPURole:pid: failed due to nil IOGPU device
ref". The role still reaches the kernel through RunningBoard's `setpriority(PRIO_DARWIN_GPU)` (`task_set_gpu_role`), and
the task's RunningBoard role through `TASK_POLICY_ROLE` (the hint below, 2.2b). `oneios-gpu-role=1` gives runningboardd
a role-only client (kernel/patches/oneios-hosted/README.md, "0088") that makes the call succeed; it schedules nothing:
a KGSL context's priority is fixed when the context is made.

**The start.** `oneios_board_late_start` (bsd_init) -> `oneios_gpu3d_start` -> `oneios_adreno_start` ->
`sheng_gpu_power_probe` (DroidVMGpu.cpp), which publishes NativeAdreno, loads IOGPUFamily and registers
`AGXAccelerator` on the platform expert with `MetalPluginName = NativeAdrenoMetal`,
`MetalPluginClassName = NativeAdrenoMetalDevice`, `IOGLESBundleName = AppleMetalGLRenderer` and
`NativeSandboxGrantProcess`. It runs on bsd_init's thread, not on a thread of its own as in Droid-VM: registering a
class holds OSMetaClass's lock until `postModLoad`, which takes the kext lock, and a kext load on another thread
holds the kext lock and waits for the class lock. With the display archive loading IOMobileGraphicsFamily right
after this start, the first boot of the two together hung at accelerator stage 2. (Every archive that registers a
class this way, `aes/`, `keystore/`, `display/` and this one, has that window against a kext load on some other
thread; none was seen.) Boot arguments:

| Argument | |
|---|---|
| `oneios-gpu-metal=0` / `=1` | never / always publish. Not given: published when the host's virtio GPU offers 3D (`oneios_gpu3d_state` 3), so not on the PC. Droid-VM's `droidvm-gpu-metal` is read when this one is absent |
| `droidvm-gpu-clients=a,b,...` or `*` | the processes besides `backboardd` that get a Metal device: the grant of the user client (DroidVMGpu.cpp `grantedProcesses`) and, since `0039`, the plug-in's `NativeAdrenoMetal.clients`, which the kernel writes beside the bundle at every boot from the same list (`oneios_gpu_client_list` in `gpu/OneiOSAdreno.cpp`). Forms: a name, `X*`, `*X*`, `@apps`, `*`. Not given: `*`, every process (since 2026-11-12, the owner's decision; before: `WidgetRenderer_Default,*Poster*,iconservicesagent,SBRendererService`, and SpringBoard, the apps, the keyboard and WebKit drew on the CPU). The default is in the kernel, not in xnuhost's boot arguments: the image's `overlay/userland/xnuhost.conf` carries its own `boot-args`, which replace xnuhost's default, so only a kernel default reaches every image without a new image or seed; empty: `backboardd` alone |
| `oneios-gpu-plugin-clients=...` | a test: the plug-in's list alone (the processes it names ask for a device; the grant decides for the names it holds, the sandbox for the rest). Not given: the list above |
| `vgpu-3d=1` | what `GETPARAM(DEFAULT_3D)` answers the plug-in (DroidVMVirtioGpu3D.cpp reads it with default 0; `vgpu-3d=0` also turns the driver off) |
| `oneios-gpu-read-wait=1` | a test switch (widgets, 2026-11-13; off by default): the render server's command buffers wait, as they name the IOSurfaces they sample, for other processes' GPU work begun before them that writes those surfaces (the driver's own `awaitWriters`, at most 100 ms: what a newer plug-in asks for and this pin does not). One line at the render server's first surface ticket: `oneios-gpu-read-wait: on ...` or `off`; its waits are `oneios-gpu-sync`'s "reads that waited for writers" |
| `oneios-adreno-selftest=1` | after the publish: IOKit's match of `IOAcceleratorES`, an in-kernel open with type `0x4149`, `GETPARAM(ABI_VERSION)` through the tunnel; two `oneios-adreno: selftest:` lines |

**How iOS finds the plug-in (`0031-gpu-addon-mount.patch`).** Metal loads
`/System/Library/Extensions/<MetalPluginName>.bundle`. That folder is on the sealed system volume, so UniXNU's
`native_gpu_addon_prepare` shows a Data folder over it as a read-only bindfs union, after the Data seed is unpacked and
before launchd. Before 0031 that never happened here: the mount wanted `sheng-gpu-addon=1`, which no session passes, and
looked in `/private/var/ngpu/addons`, while the image hook places the bundle in `/private/var/oneios/addons/Extensions`.
Nothing logged it, so `backboardd` simply had no Metal device and CoreAnimation composited on the CPU (phone, 2026-11-11:
no `AGX*` user-client call from backboardd). Now:

- The mount is on by default in the hosted kernel; `sheng-gpu-addon=0` turns it off.
- The source is the Data seed's folder, or `/private/var/ngpu/addons` if a GPU addon was handed to this boot:
  `kernel.kc.gpuaddon` beside the kernel (`userland/metal/build.sh addon` makes it as
  `out/userland/NativeAdrenoMetal.gpuaddon`, xnuhost passes it on, `native_ram_block_gpu_addon` in `gpu/OneiOSAdreno.cpp`
  finds it). The kernel writes its files into Data first, so a rebuilt plug-in needs no new seed. Its CDHashes must still be in
  the image's `overlay/userland/owner-trust.json`.
- The grant was not the gate for `backboardd`: `grantedProcesses` always names it. The other Metal clients are granted by default too (table below). Naming them was not enough: with both class chains adopted the sandbox decides the open, and the iPhone's profiles refused `iconservicesagent` every open (`0xe00002e2`, the home screen without icons). `0033-gpu-grant-decides.patch`: the grant decides for the processes it names; the rest are the sandbox's, as before.

Log lines (always on):

```
oneios-gpu-addon: boot addon: -1 files (-1 none), 0 written, 0 unchanged, 0 failed, last error 0
oneios-gpu-addon: /private/var/oneios/addons/Extensions over /System/Library/Extensions: stage 5, status 0 (...)
oneios-gpu-plugin: backboardd[53] code signature of NativeAdrenoMetal: error 0
oneios-gpu-plugin: backboardd[53] library validation of NativeAdrenoMetal: error 0
oneios-gpu-open: backboardd[53] AGXAccelerator type 0x4149 -> 0x0, AGXDeviceUserClient
```

Since `0039` (gpu, 2026-11-12; built, not yet run), three more:

```
oneios-gpu-list: /private/var/oneios/addons/Extensions/NativeAdrenoMetal.clients "WidgetRenderer_Default,...": written (0)
oneios-gpu-text: iconservicesagent[95] no-device device: Vulkan(VkResultCode(-3))
oneios-gpu-askers: backboardd 3, SpringBoard 2, iconservicesagent 1, ...
```

`oneios-gpu-list` is the plug-in's list as the kernel wrote it for this boot (`unchanged (-1)` when the file already
held it). `oneios-gpu-text` is one text row a process's plug-in streamed (its reason for having no device, the render
server's phase lines), whole; before 0039 each character was an `oneios-gpu-open` line of type `0x414770cc`.
`oneios-gpu-askers` (with the GPU report, when it changes) names the processes that read the accelerator's
`MetalPluginName`, the first twelve, with counts: who asked for a Metal device. A process that asked and has no line in
`oneios-gpu-clients` got no device (the list did not name it, the open was refused, or the device failed: its
`oneios-gpu-text` line says which).

Reading them, in order: `oneios-gpu-addon` stage 5 means iOS can see the plug-in; `oneios-gpu-plugin` is dyld loading it (no
line: nobody tried, or the vnode had no name; an error on the first line is the trust cache, on the second AMFI's library
validation); `oneios-gpu-open` with `0x41476800` is the plug-in's code running in that process.

Stages of the mount: 1 source found, 2 mounting, 3 mounted, 4 the sealed `AGXMetalG18P.bundle` visible through it, 5 the
plug-in's `Info.plist` visible too. `oneios-gpu-open` is one line per open of an `AGX*` service, at most 400 per boot. The
plug-in's progress markers arrive the same way, as open types `0x4147xxxx` answered unsupported by design: `0x6800` entered,
`0x6801` Turnip found, `0x6802` device made, `0x6803` handed to Metal's discovery, `0x68f1` no Turnip, `0x68f2` no device.

**The stages of a submission (native-perf, 2026-11-26).** `oneios-gpu-report`'s "frames" is one time for the host's part
of a fenced submission, the time until a guest thread looked at the used ring, and the time until the client's waiter
took it. `oneios-gpu-stages`, `-look`, `-ahead`, `-waits`, `-doorbell` and `-legs` (same thread, same rounds;
off by default: `oneios-gpu-stages=1` in the Image turns them on, and then the 3D half reads each backboardd submission's stamps under the transport's lock) split it and print the transport's own counters, which nothing printed: the
lines, what each is for and how they were tested are in [native.md](native.md), "Frame pacing"; the arithmetic is
`gpu/frame_stages.h`, the hooks `staged/gpu.rs` `TRANSPORT_STAGES` and `GPU3D_STAGES`. Compiled, not in a kernel image yet.

**A context's GPU addresses in the native VM, and lines written as things happen (take17, 2026-11-26).** The native
VM's renderer is Droid-VM's prebuilt, not section 2.3's: it cuts its one range into equal slices, 64 of 2 GiB on the
phone (`VA slices: 64 x 2GB over VBO 0x2000000000`), the render server's like any other, and tells each context's
Turnip its slice by GET_PARAM in the context's ring. With 1080p video backboardd's blobs reached 2028 of those 2048
MiB in take16 (1906 and 1987 in take14 and take15) and were let go and made again five times while the picture went
black ([native.md](native.md), "What take16's lines say"). The kernel cannot read the slice (it sees the DRM capset,
which names the whole range: `staged/gpu.rs` `GPU3D_ROOM` hands it to `OneiOSAdreno.cpp`), so `watch::room` takes
2048 MiB (`oneios-gpu-room-mib=N`) and the report says each client's blobs against it: `oneios-gpu-room:` when a
client passes 90 % and when it lets go of an eighth or more, and each 10 s for every client at a tenth or more.
The same sampler thread writes `oneios-hitch:` (a gap of 150 ms to 5 s between two swaps, with the processes that
had the CPUs in it and the GPU clients' submissions: the hook is `staged/display.rs` SCANOUT's
`oneios_gpu_swap_gap`), `oneios-pressure:` (the memory pressure level as it changes, kernel patch 0087) and
`oneios-video:` (each second a video decoder locks surfaces). Their forms: `kernel/patches/oneios-hosted/README.md`,
"0087"; the arithmetic is `gpu/watch.h`, host-tested (`test_watch`). Built into the native kernel and booted on the
PC's bench, where no client has a GPU context, so the room and video lines have not been seen with a client yet.

**Is CoreAnimation drawing on the GPU?** (`gpu/OneiOSAdreno.cpp`, `report`). `oneios-iouc` cannot say: it prints the first
call of each class and selector only, stops at 600 lines, and every Turnip op goes through one selector with the op in the
payload. The tunnel's own counters (`DroidVMVirtioGpu3D.cpp`) are printed instead, every `oneios-gpu-report` seconds
(default 10, `0` off) while one changed:

```
oneios-gpu-report: 10 s: submits +612 (fenced +600); frames +598 mean 3100 us max ever 41000 us; <1/<2/<4/<8/<16/<32 ms +0/+12/+400/+150/+30/+6 longer +0; fence timeouts +0; refusals +0 (op 0 0x0)
oneios-gpu-memory: blobs +14 closed +9 (deferred +2, waiting 3); live 210: own 150 (64 MiB), wired 60 (32 MiB); contexts +0 clients 3
oneios-gpu-clients: backboardd 40+20 MiB, iconservicesagent 16+0 MiB
oneios-gpu-sizes: backboardd <1 120, <2 30, <4 12, <8 4, <16 2, <32 6, <64 0, 64+ 3 MiB blobs
```

Three lines because IOLog cuts a line at 256 bytes: the first phone runs lost the memory figures that way. "own" blobs are
pages the driver allocated (Turnip's buffers and textures): memory that exists for that client. "wired" blobs are the caller's
own pages wired for the GPU (`CREATE_BLOB_USER`: an IOSurface or a no-copy buffer imported, often another process's window
surface); those pages belong to the surface and are counted again wherever it is imported. The clients line gives own+wired
MiB per process; the memory line comes whenever the live counts change, the clients line too.

**Who keeps a still screen drawing.** `oneios-cpu: 10 s: backboardd[53] 62%, SpringBoard[30] 35%, ... (all 140%)`, every
report: the eight busiest processes in the interval, as a percentage of one CPU, from each task's recorded user and system time,
over the time measured since the last report (its seconds start the line; before 2026-11-13 the nominal 10 s, which a
late report in a stall inflated: 1,440 % on eight vCPUs). `kernel_task` likely includes its idle threads [inference: `oneios-perf`'s
`kernel_task: ... most:` counts them as kernel_task's, 198 of 206 s on the PC; this line was not seen on the PC, which
has no GPU report]: a high share there is not work until `most:` names a thread that is not `idle`.
Since 2026-11-14 a second line follows it, `oneios-cpu-sys: 10 s: backboardd[52] 180%, ... (kernel time of the same
processes)`: each one's system time (TASK_POWER_INFO `total_system`) over the same span, so a process's share splits into
kernel work (system calls, faults, IOKit calls: the framebuffer swap's CPU copy or half-float conversion is
backboardd's) and its own code (`docs/hardware.md` 7d, "It runs damn hot"). Compiled alone with the kernel's flags,
not yet in a booted kernel.
The phone's run of 2026-11-11 drew 40-58 frames a second for ten minutes with nobody touching the lock screen, from the lock
screen's first frame until the first SpringBoard (pid 30) aborted; after its restart the same screen drew 0 a second and
frames came only with touches. Before iconservicesagent had a GPU device (an earlier boot) the screen idled. Which process
drives those frames is what this line shows: a client that commits (SpringBoard busy beside backboardd) or the render server
alone running an animation of its own.

Reading a leak: "own" or the live count rising across screens that come back to the same state, while "closed" lags "blobs".
The sizes line (one per client, with the clients line) counts live blobs by size: metal2vulkan's pooled blocks are 64 MiB
buffers, so growth in "64+" is the runtime's pools (empty blocks it keeps, trimmed after 2 s idle, `NativeBridgeMetalFrontend.mm`
`watchIdleMemory`) and growth below it is resources (windows, textures). The plug-in's own pool report (`/private/var/ngpu/debug/client-mem`)
writes `m2v-mem.txt` in the process's temporary folder on the guest's Data volume, which nothing reads out of a phone session yet.
(The runtime's pooled blocks start at 4 MiB and double with the pool up to 64 MiB, NativeMetal `bridge/patches/0013`, so a
pool's first blocks are in the 4-32 MiB columns too.)

**Who keeps a blob, and who frees it** (read 2026-11-13, hang). A blob's life, from the top:

| Holder | What it keeps | When it lets go |
|---|---|---|
| Core Animation (backboardd's render server) and the app | its `MTLTexture`s, `MTLBuffer`s, render targets, its own texture caches; the `IOSurface`s of every window it composites | its own policy: on memory pressure (iOS's, inside the guest), when the layer goes |
| NativeMetal (`NativeBridgeMetalFrontend.mm`) | every imported IOSurface while anything in the process still retains it (`gHeldImports`) | the next import, a command buffer's completion, or a memory-pressure rise (`watchImportPressure`) |
| metal2vulkan (`memory.rs` pools) | the blocks resources are placed in (dedicated allocations for large ones) and up to two empty blocks a pool | an empty block after 2 s (`watchIdleMemory`), every kept block on a pressure rise; never while placements live in it |
| Turnip (`tu_knl_darwin.cc`) | a freed BO until its fence is done (the retire queue), then in its BO cache: at most 16 MiB of BOs up to 1 MiB and 96 MiB of larger ones (`TU_DARWIN_BO_CACHE_SMALL_MB`, `TU_DARWIN_BO_CACHE_MB`) | past the budgets, oldest first: the close below |
| the kernel (`DroidVMVirtioGpu3D.cpp`) | a closed blob while the client still has fenced work made before the close ("deferred", "waiting") | at the client's next method or fence wait once that work is done (`reapPending`); every blob at the connection's close |
| xnuhost (`virtio_gpu.c`, `gpu3d_kgsl.c`, drm2kgsl) | the resource, its udmabufs and KGSL's import of them | at `RESOURCE_UNREF`: detached from every context (drm2kgsl unbinds and frees the GPU object), the chunks closed |

So "blobs +N closed +M" with N far above M (the phone, 2026-11-12 23:45: backboardd +182, closed +17 in 10 s) means the
client has not closed them: the holder is in the process (Core Animation, NativeMetal, metal2vulkan or Turnip's cache, the
last bounded at 112 MiB), not the kernel or the host. Two lines per client name which of its memory it is (2026-11-13; the
gpu archive's staged `DroidVMVirtioGpu3D.cpp`, `tools/oneios-tool/crates/oneios-kernel/src/staged/gpu.rs` `GPU3D`, and
`OneiOSAdreno.cpp` `blobs::`), printed with the sizes lines for each client that made or let go of a blob in the interval
or still has closed ones held:

```
oneios-gpu-kinds: backboardd own task 900 (700 MiB), kernel 2 (1), mappable 650; wired IOSurface 80 (140 MiB), malloc 3 (2), other 1 (1); made +182 gone +17
oneios-gpu-ages: backboardd <16K 600, <64K 300, <256K 200, <1M 92; age <10 s 120, <1 min 300, <10 min 500, older 72; held closed 3 (1 MiB, oldest 2 s)
```

- "own task" / "kernel": this driver's pages for the blob (Turnip's BOs), in the client's task or (where that failed) the
  kernel's map; "mappable": those made with the blob flag `USE_MAPPABLE`, what the CPU writes (command streams, shared and
  staging buffers, descriptor sets) against GPU-only images.
- "wired": the caller's own pages (`CREATE_BLOB_USER`) by the VM tag of its mapping at that address: `IOSurface`
  (`VM_MEMORY_IOSURFACE`, an imported surface), `malloc` (a no-copy buffer over malloc'd memory) and the rest.
- The small sizes (under 1 MiB, where the phone's growth was), the ages of every live blob (from its creation), and "held
  closed": blobs closed while the client's work was in flight, with the oldest such wait. Up to 24,576 live blobs are
  followed (`table full` says when more are not counted).
- How to read them: small "own task" blobs, mostly mappable and growing in the older columns, are kept BOs (command streams
  or descriptor pools the runtime keeps, or Turnip's cache past its budget: a bug there); unmappable ones of a few MiB are
  textures Core Animation keeps; "wired IOSurface" growing is surfaces kept imported; "held closed" with an oldest age of
  minutes is GPU work that never finishes (a fence lost). A burst that the next quiet 10 s returns ("gone" catching up with
  "made", the counts falling) is a busy UI, not a leak.

**Large blobs and the wired pages' owners** (agent/memory, 2026-12-03). run-v17 (native, 5632 MiB) ended with jetsam's
`wired 1236943` pages (4.7 GiB) and backboardd killed for `vm-pageshortage`; just before, `oneios-gpu-memory` said `own 5024
(3231 MiB), wired 1352 (482 MiB)`, backboardd 3038+468 MiB, and its `64+` count went 11, 21, 33, 43 in 40 s of Safari video.
A third line per client now splits that column (`gpu/OneiOSAdreno.cpp` `blobs::print`, printed with the two above when the
client has any):

```
oneios-gpu-large: backboardd 64 MiB blocks 43 (mappable 2; age <10 s 12, <1 min 31, older 0), dedicated 2 (90 MiB, largest 66)
```

A blob of exactly 64 MiB is one of metal2vulkan's pooled blocks (`memory.rs` `BLOCK_BYTES`): resources up to half a block
live in it (a video frame's YCbCr texture with its converted image and staging copy, about 19 MiB at 1080p in the 624bab3
runtime), and it stays while one does. Any other own blob of 32 MiB or more is a dedicated allocation. "mappable" blocks
(`USE_MAPPABLE`) are host-visible pools (Shared buffers, staging, the upload arena), the rest device-local ones (Private
textures and buffers). With kernel 0096 the same report thread prints `oneios-wired:` (who holds the VM's wired pages, by
XNU's own accounting: the GPU's prepared pages are under IOKIT) and `oneios-pressure-notes:` (the level, its thresholds, and who
was told), every `oneios-wired-log` seconds (30): `kernel/patches/oneios-hosted/README.md`, "0096".

The host's side, in xnuhost's log every 10 s while it changes (`virtio_gpu.c` `blob_note`): `gpu: 10 s: host blobs N (M
MiB), made +A unref'd +B`. N against the guest's `oneios-gpu-memory` live count says whether the host keeps blobs the guest
let go (N larger by more than the display's few 2D surfaces: a host leak); equal, the holding is the guest's.

**Where a surface's pixels go** (widgets, 2026-11-13). On the phone (2026-11-12 23:45) every widget was blank or white
while `WidgetRenderer_Default[174]` had a Metal device (`library validation of NativeAdrenoMetal: error 0`,
`libvulkan_freedreno.dylib: error 0`, `AGXAccelerator` opened 4 times, `WidgetRenderer_ 28+3 MiB` in the clients line).
How a widget reaches the screen, read in 24A446 and in the plug-in (not seen running): `WidgetRenderer_Default` is a
hidden app (`com.apple.chrono.WidgetRenderer-Default`, `WidgetRenderer.framework`) that hosts each widget's archived
SwiftUI view in a scene SpringBoard shows; SwiftUI draws through RenderBox (`RenderBox hosting configured - async? %d,
opaque: %d` in its log, or `RenderBox hosting disabled`), which renders with Metal in the widget renderer's own process
into IOSurfaces (RenderBox's CAMetalLayer path; NativeMetal presents a drawable when its command buffer completes) or
lets Core Animation draw; the render server (backboardd) then composites those IOSurfaces with its own Metal device. The
plug-in makes a texture over an IOSurface by importing the surface's mapping in the process
(`newTextureWithDescriptor:iosurface:plane:` -> a no-copy buffer -> `CREATE_BLOB_USER`, the caller's pages wired), so
each process imports the same physical pages as a blob of its own (a resource of its own on the host, its own udmabufs
over the same RAM memfd range, its own KGSL import): nothing is copied anywhere on this path, and nothing on it zeroes
or clears a surface. The steps where the image can be lost, and the line that shows each (the staged driver's hooks,
`staged/gpu.rs` `GPU3D`, `OneiOSAdreno.cpp` `trail::`, printed with the GPU report while they change):

| Step | Line | What says the image went missing there |
|---|---|---|
| The widget renderer draws with Metal at all | `oneios-gpu-surfaces: WidgetRenderer_ submits +N; writes +W ...` | `submits` 0 (no GPU work); submits but `writes +0` (it renders into no IOSurface: private textures only, or Core Animation draws it) |
| Its GPU work into a surface finishes | the same line: `done +D (closed +C)` | `done` far below `writes`, or only `closed` (the command buffers never complete) |
| The pages of the surface get the pixels | `oneios-gpu-pixels: WidgetRenderer_ S surfaces (M MiB): zero Z, white W, flat F, drawn D; changed X` | its surfaces `zero` (the GPU wrote elsewhere, or not into a format the pages show: a texture the runtime keeps apart and never copies back), `white` (what it drew is white) |
| The render server imports the same pages | `oneios-gpu-pixels: backboardd ...; pages of another process's surfaces N (WidgetRenderer_)` | `N` 0 while the widget renderer has surfaces: the render server never textures them, or gets other pages |
| The render server reads the surface after the write | `oneios-gpu-surfaces: WidgetRenderer_ ... on S surfaces: R since read by another (backboardd), U by none, T read while written` | `R` 0 (no GPU read of them), `T` high (it samples them while the widget's GPU work is still writing: on KGSL the render server's queue runs first, and this plug-in pin never asks the kernel's `SurfaceAwaitWriters` wait) |
| CPU access to GPU-drawn surfaces | `oneios-gpu-locks: 10 s: NAME n (GPU-written g, read-only r)` and `oneios-gpu-sync: ... CPU locks +L ... waited +A, gave up +B` | a snapshotter reading them (`gave up`: the lock waited 500 ms for GPU work that did not end) |
| The host keeps the GPU coherent with the CPUs | `gpu: KGSL imports ... coherence dropped by KGSL D` (xnuhost, section 2.4) | `D` above 0 |

The lines (examples, not from a run):

```
oneios-gpu-sync: 10 s: tickets +40 ended +40 (closed +0, not kept +0); CPU locks +12 (read-only +10, no wait +0): waited +2, gave up +0, mean 900 us, max ever 4000 us; reads that waited for writers +0, gave up +0, max ever 0 us
oneios-gpu-surfaces: WidgetRenderer_ submits +40; writes +24 done +24 (closed +0) on 6 surfaces: 5 since read by another (backboardd), 1 by none, 0 read while written; reads +2: others' +0 (while written +0), with no GPU writer +2
oneios-gpu-pixels: WidgetRenderer_ 6 surfaces (5 MiB): zero 0, white 1, flat 0, drawn 5; changed 3; pages of another process's surfaces 0 (-)
oneios-gpu-pixels: backboardd 40 surfaces (90 MiB): zero 2, white 4, flat 3, drawn 31; changed 9; pages of another process's surfaces 33 (SpringBoard)
oneios-gpu-locks: 10 s: SpringBoard 12 (GPU-written 3, read-only 10); other processes 0; surfaces forgotten for room 0
```

- `oneios-gpu-sync` is the tunnel's own IOSurface counters (`DroidVMVirtioGpu3D.cpp` `surfaceAccess`, `surfaceTrap`,
  `awaitWriters`), which nothing printed before: tickets (one per command buffer that names surfaces) begun and ended,
  ended because the connection closed, uses not kept (its table of 4096 full); CPU locks of IOSurfaces
  (`IOSurfaceLock`) and how many waited for GPU work, gave up after `droidvm_surface_wait_ms` (500), their mean wait;
  the render server's waits for other processes' writers (only a plug-in that asks for them: this pin does not).
- `oneios-gpu-surfaces`, one line per client that submitted or named a surface since the last report, by IOSurface ID
  (from what each command buffer names as it commits: NativeMetal's surfacesync, the surfaces it renders into and those
  it samples): its submissions; its writes begun and ended; the distinct surfaces whose last write ended in the
  interval, and of those how many another client read since (and who), none did, or another read while a write was in
  flight; its own reads of other clients' surfaces (and of surfaces no GPU wrote: a CPU-drawn backing store).
- `oneios-gpu-pixels`, one line per client whose figures changed, by blob: each IOSurface the client imported for the
  GPU (`CREATE_BLOB_USER` over a mapping tagged `VM_MEMORY_IOSURFACE`: the "wired IOSurface" of `oneios-gpu-kinds`),
  read here from its guest pages (`phystokv`, the identity on the RAM window): 8 pages spread over the surface and 16
  pixels in each, all zero, white (every byte 0xf0 or more), one other value, or drawn; "changed" is the import whose
  pixels differ from the last report's; "pages of another process's surfaces" is the import whose first page is the
  first page of an IOSurface another client imported (one physical range seen by both), with the client most of them
  share with. Up to 1536 imports are followed (`table full: some imports not read` when more are not).
- `oneios-gpu-locks`: who locked GPU-used surfaces with the CPU in the interval (the first eight processes).

A client slot is reused when its connection closes and another opens: a line names the slot's current process. What was
checked (Linux PC, 2026-11-13): `kernel gen gpu` in a hosted kernel build compiled `OneiOSAdreno.cpp` with no warning
and the staged driver with the hooks of the trail, and linked `liboneiosgpu.a`; the staged driver with the
`oneios-gpu-read-wait` hook too, compiled alone with the build's own command for an iokit source (it was added after
that build's tool was made); `cargo test -p oneios-kernel --test golden` 10 of 10. **Not done** (the work was paused):
the whole kernel's link, the prelink (`kernel.kc`, audit, stubs check) and a PC boot with these hooks; qemu has no 3D, so
a PC boot would only show that the kernel boots with them, none of these lines. Not yet run on the phone.

**The next phone boot (widgets, 2026-11-13).** The kernel and runtime of this change, the image's `xnuhost.conf`
`boot-args` as the baseline's plus `oneios-iouc=WidgetRenderer_Default,chronod` (0029: every IOSurface user-client call
those two make whose answer changes, so a refused lookup or create shows). Unlock, look at a home screen page with
widgets for a minute (add one from the gallery if none), swipe to it and away twice, and return. From xnuhost's log:
`oneios-gpu-surfaces`, `oneios-gpu-pixels`, `oneios-gpu-locks`, `oneios-gpu-sync` (all of them), `oneios-gpu-clients`,
`oneios-gpu-kinds` and `oneios-gpu-sizes` for `WidgetRenderer_` and `backboardd`, `oneios-gpu-text` and
`oneios-gpu-open`/`oneios-gpu-plugin` for `WidgetRenderer_Default`, `oneios-iouc: WidgetRenderer_Default` and
`chronod`, drm2kgsl's `guest import: KGSL ...` and the host's `gpu: KGSL imports ...`. From iOS's own log
(`oneios-tool phone pull-data data.img`, then):

```
oneios-tool ioslog show data.img --boot last --proc WidgetRenderer_Default --type error,fault
oneios-tool ioslog show data.img --boot last --proc WidgetRenderer_Default --grep 'native-metal|refused|Unsupported|444|_RB4|MTL|Metal|IOSurface|drawable'
oneios-tool ioslog show data.img --boot last --proc WidgetRenderer_Default --grep 'RenderBox|Rendering view|placeholder|Placeholder|Archive was nil|Content load failed|Snapshot|archive'
oneios-tool ioslog show data.img --boot last --proc chronod --grep 'placeholder|timeline|archive|snapshot|extension|reload|fail|error'
oneios-tool ioslog show data.img --boot last --proc backboardd --grep 'native-metal|refused|Unsupported|IOSurface|surface import'
oneios-tool ioslog show data.img --boot last --proc SpringBoard --grep 'widget|Widget|WidgetRenderer|scene|placeholder'
oneios-tool ioslog show data.img --boot last --subsystem com.apple.chrono
oneios-tool ioslog checks data.img --boot last
```

What each would mean, as guesses to test: `native-metal: ... Unsupported ... 444` or `_RB4` in the widget renderer is
RenderBox drawing widgets into its own two-plane 4:4:4 IOSurfaces, which NativeMetal does not render into (Droid-VM's
note in `build-adreno-metal-plugin.py`: the iPad's Weather widget showed rows of stray colour until RenderBox was told
`MTLGPUFamilyApple2` by the caller's image path), with `oneios-gpu-pixels: WidgetRenderer_ ... zero` beside it; then
the fix is the plug-in's (built on the Mac, a new trust list and image seed). `placeholder` / `Archive was nil` /
`Content load failed` is the widget's content never reaching the renderer (chronod and the widget extensions: no GPU
cause). Drawn widget surfaces (`drawn`) that backboardd shares the pages of and reads after the write, while the screen
shows white, put the loss in the render server's composition. If `read while written` is well above 0, a second
session with `oneios-gpu-read-wait=1` added says whether the order of the two processes' GPU work is the cause
(widgets drawn with it, blank without). For the keyboard hang (`docs/newtodo.md` 11, 12): the image's
`xnuhost.conf` `boot-args` as the baseline's, with its `oneios-ubt...` part replaced by

```
oneios-ubt=Spotlight,kbd,backboardd oneios-ubt-at=300 oneios-ubt-every=10 oneios-ubt-count=150 oneios-iouc=kbd,Spotlight oneios-sysfail=kbd,Spotlight
```

(`oneios-ubt-count` is 0061's, on `fix-wifi-late-2`: without it the samples go on every 10 s to the end). Then unlock,
open Settings > Wi-Fi, tap a network and type its password for a minute, and return. From xnuhost's log, the lines
from 2 minutes before the keyboard to the return: `oneios-gpu-memory`, `oneios-gpu-clients`, `oneios-gpu-sizes`,
`oneios-gpu-kinds`, `oneios-gpu-ages` (backboardd, Spotlight, kbd, Preferences), `gpu: 10 s: host blobs`, `gpu: 10 s
host:`, `display: ... flushes`, `oneios-cpu:`, `oneios-perf:` (all of its lines, with `kernel_task: ... most:`),
`oneios-mem:` (four lines), both `memory:` lines, `thermal:`, `input: touch:`, `oneios-ubt:` (each report's lines;
name a thread's addresses with `oneios-tool sym ADDR...`, then `--slide`), `oneios-iouc: kbd`/`Spotlight`,
`oneios-sysfail: kbd`/`Spotlight`. From iOS's own log (`oneios-tool phone pull-data data.img`, then, with `--boot last`
and `--since`/`--until` around the keyboard):

```
oneios-tool ioslog show data.img --boot last --proc kbd --type error,fault
oneios-tool ioslog show data.img --boot last --proc kbd --grep 'ANE|Espresso|E5RT|e5rt|[Nn]eural|LanguageModel|[Mm]odel|timeout|retry'
oneios-tool ioslog show data.img --boot last --proc Spotlight --type error,fault
oneios-tool ioslog show data.img --boot last --proc Spotlight --grep 'ANE|Espresso|E5RT|MTL|Metal|GPU|embedding|query|index|timeout|retry'
oneios-tool ioslog show data.img --boot last --proc InputUI --grep '[Kk]eyboard|session|timeout|fail'
oneios-tool ioslog show data.img --boot last --proc SpringBoard --grep 'UIKeyboard|RemoteKeyboard|[Kk]eyboardArbiter|InputUI|focus'
oneios-tool ioslog show data.img --boot last --proc Preferences --grep '[Kk]eyboard|password|join|timeout'
oneios-tool ioslog show data.img --boot last --proc backboardd --grep '[Kk]eyboard|IOSurface|texture|memory|watchdog|hang|stall'
oneios-tool ioslog show data.img --boot last --subsystem com.apple.TextInput
oneios-tool ioslog show data.img --boot last --proc kernel --grep 'memorystatus|jetsam|idle_demotion|stuck'
oneios-tool ioslog checks data.img --boot last
```

The phone's numbers before this split (backboardd 20 -> 383 -> 431 -> 460 -> 543 -> 925 MiB in 16 min, 2026-11-11) mixed both
kinds; the steps at 543 and 925 came after SpringBoard restarts (it aborted on `processIdentity`, not a GPU fault). The
plug-in keeps each imported surface while anything else in backboardd still retains it and lets it go at the next import, a
command buffer's completion or memory pressure (`NativeBridgeMetalFrontend.mm`, `surfaceBuffer`), and trims the runtime's
empty blocks every 2 s; whether a dead SpringBoard's windows are let go is what "wired" after a restart will show.

"render server frames" are backboardd's fenced submissions (the tunnel counts the compositor's, `droidvm_virtgpu_rs_fences`):
one or more for every frame CoreAnimation draws with Metal, with the time from submission to the GPU being done. While the
screen changes (swipe on the lock screen) they should grow by about the frame rate; if the swaps grow and they do not,
CoreAnimation draws on the CPU. A device that was made but never used shows contexts and blobs with no submits.

`0xe00002d6` (`kIOReturnTimeout`) from the tunnel is mostly not a stall. Turnip's Darwin backend polls fences with a timeout of
0 (`dw_wait_fence_raw(dev, fence, 0)` as it sweeps its retired buffers, and `vkGetFenceStatus`), and the tunnel answers an
unsignalled fence that way; those are not counted. A real wait runs in 100 ms slices and sleeps on the device's interrupt, and
only one that runs out is counted, as "fence timeouts" in the report. In `oneios-iouc` the polls show as status changes
between `0x0` and `0xe00002d6` on the one tunnel selector.

The plug-in's own path in backboardd, by its markers (`oneios-gpu-open` types `0x4147xxxx`): `6800`, `6801`, `6A..` (what the
render server reads for its framebuffer format), `681x` (which cache folder served), `6802` device made, `6803` handed to
Metal; 3 s later its scanout thread opens type `0x4148` (`6700`, `6701`, `6702`). So an open of type `0x4148` by
backboardd already means the device was made.

**The user-client interface** (what `NativeAdrenoMetal.bundle` and Turnip's vdrm backend call; nothing here differs
from Droid-VM's, the header is `external/NativeAdreno/DroidVMVirtgpuABI.h`):

1. `IOServiceGetMatchingService(IOServiceMatching("IOAcceleratorES"))`; the service's class is `AGXAccelerator`.
   Metal's own discovery reads `MetalPluginName` and loads `/System/Library/Extensions/NativeAdrenoMetal.bundle`,
   class `NativeAdrenoMetalDevice`.
2. `IOServiceOpen(service, mach_task_self(), 0x4149, &connection)`: an `AGXDeviceUserClient` for virtgpu alone (one
   connection is one DRM context). Type `0x4147` (NativeAdreno's own KGSL-style client) is refused here: there is no
   hardware behind it. Type `0x4148` (display hand-off) opens and answers through the display archive's presenter.
   Types `0x4147xxxx` with nonzero `xxxx` are progress markers, not connections (`kIOReturnUnsupported` by design).
3. Every call is `IOConnectCallStructMethod(connection, any selector, in, inSize, out, &outSize)` with `in` =
   `{uint32 'NTNL' (0x4e544e4c), uint32 method}` followed by the op's record, `method = 0x7200 + op`
   (`DROIDVM_VIRTGPU_GETPARAM` 0 ... `CREATE_BLOB_USER` 9, and DroidVMVirtioGpu3D.cpp's two after them), and `out`
   exactly the op's reply size. Input over 4096 bytes arrives as a memory descriptor (the same header first; at most
   65536 + 64 bytes).
4. `MAP` returns an address in the caller's task: the context's response buffer (from the host's pool) or a blob's
   guest pages. `EXECBUFFER` with `DROIDVM_VIRTGPU_EXEC_FENCE` answers a fence number, `WAIT_FENCE` waits for it.
5. Closing the connection (or the process dying) destroys the context and unmaps what it mapped.

**`0024-gpu-pool.patch`.** The pool (`/arm-io/virtio-gpu` `drm-host-pool`) is 8 MiB of the host's RAM object between
the kernel's window and the boot framebuffer. The driver maps a context's response buffer from it with
`IOMemoryDescriptor::withPhysicalAddress`, into the client's task and (self-test) at a kernel address. The hosted
pmap handed only window pages to the host's `task_map` / `kernel_map`; the patch adds the pool's range
(`hosted_pa_in_gpu_pool`: from the end of the window to the boot framebuffer, at most 64 MiB), as `0020` did for
the boot framebuffer. copyin/copyout on a pool page still fail (it is not behind `phystokv`).

**Tested on the PC** (`HOSTED_OUT=adreno`, the series through `0024`, display and key store archives linked,
`kernel.kc` from `kernel/prelink/build.sh`, `qemu-aarch64`, 8 vCPUs, boot arguments `oneios-gpu-metal=1
oneios-adreno-selftest=1`):

```
oneios-gpu: the host offers no 3D (features 0x100000000): display only
droidvm-gpu: published for the virtio GPU
droidvm-gpu: Metal accelerator stage 5 status 0
oneios-adreno: selftest: IOKit matched IOAcceleratorES: class AGXAccelerator (parent IOGPU), 136 bytes, MetalPluginName NativeAdrenoMetal, registered 1, chains 5
oneios-adreno: selftest: user client AGXDeviceUserClient opened with type 0x4149; GETPARAM(ABI_VERSION) through the tunnel: status 0, value 1 (the 3D device is not there: gpu state 2)
```

Stage 5 is "registered"; chains 5 is both class chains adopted. The same boot went on through the display's start
and the key store to `hello, launchd` (7 minutes; stopped there by its timeout, before `backboardd`). The kernel
booted had the series through `0022` and the pool patch; the full series with the lead's `0023` and `0024` was
then built from scratch and not booted. **Not tested:** anything past `GETPARAM`
(`CONTEXT_INIT`, blobs, `MAP`, `EXECBUFFER`, fences: they need the host's renderer, and qemu has no KGSL); the pool
mapping of `0024` (no pool property without a renderer); an open from a user process (the sandbox's verdict, the
grant, the user client's method filter); the accelerator's destructor path; anything on the phone. The static
member `AGXAccelerator::superClass` keeps the parent's unslid link address (nothing read it in this boot).

## 6. Not done

1. **Anything on the phone.** Run `gpuctl` first; then `xnuhost --gpu 3d` with a kernel that has `0005` and
   `vgpu-selftest=1` in the boot arguments.
2. **The Metal user client in the kernel: linked and opened in the kernel on the PC** (section 5.1). Left: an open
   from a user process, and every call that needs the host's renderer. The seven kernel imports of the kexts on Metal's path
   that were on the panic stub are paired (2026-11-11, fable-prelink, `kernel/prelink/README.md`): IOGPUFamily's
   `thread_set_allocation_name`, `IOMemoryMap::wireRange` (also IOMobileGraphicsFamily's) and
   `IOSharedDataQueue::withEntries`; IOSurface's `IOMemoryDescriptor::ktraceEmitPhysicalSegments` and
   `IOMultiMemoryDescriptor::withDescriptors`; IOMobileGraphicsFamily's
   `IOFilterInterruptEventSource::filterInterruptEventSource` and `PEGetModelName`. Paired from the import order
   and the code; no caller has reached them in a boot yet. IOGPUFamily, IOSurface and IOMobileGraphicsFamily have
   no import on the stub now.
   NativeAdreno itself calls kext code only through the two bound stubs; the plug-in's
   IOSurface use and IOGPUFamily's own user clients can reach the others.
3. **The Metal plug-in running.** It is built and placed (section 7); nothing has loaded it. The kernel side publishes
   `MetalPluginName = NativeAdrenoMetal`, `MetalPluginClassName = NativeAdrenoMetalDevice`; the interface and the
   boot arguments are in section 5.1.
4. **Hosted mappings of the pool and of guest blobs.** The driver maps the pool with
   `IOMemoryDescriptor::withPhysicalAddress` and blobs into tasks; under the hosted pmap these are pages of the RAM
   memfd outside the kernel's window (the pool: allowed by `0024-gpu-pool.patch`) and ordinary pages (blobs). Not run.
5. **Zero-copy scanout**, EDID (refresh rate), cursor: not done; the display is a row copy per flush.
6. **`gpuctl` passing on the phone** with the VBO fix and the split (section 4.1): not run yet. Until it does,
   whether this KGSL binds several imported udmabufs in a row and runs commands from them is unproven.

## 7. The Metal plug-in (`userland/metal`)

Built with the toolchain of [building.md](building.md) section 9: Xcode's on macOS, the cross toolchain on Linux. The
same command on both; every link is against this guest's own iOS 27 stubs (`out/ios27-tbd`).

Two stacks can be built (`ONEIOS_METAL_STACK`, section 7.2): `555b13d`, the default since 2026-11-27 (NativeMetal `935c468`,
metal2vulkan `555b13d`, the scripts and board patches of Droid-VM/UniXNU `8789b8d`), and `624bab3`, take18's (NativeMetal
`b0d6a07`, metal2vulkan `624bab3`, Droid-VM/UniXNU `62d0b11`), which the rest of this section and 7.1 describe. The
stack 555b13d had not run on a phone when this was written (2026-11-27).

```sh
scripts/bg.sh metal userland/metal/build.sh      # stage, turnip, plugin, finish, addon (each also runs alone)
```

**What it builds**, all for `arm64e-apple-ios27.0`:

| Piece | Source | Notes |
|---|---|---|
| `libvulkan_freedreno.dylib` | `external/mesa-droidvm` cecc0e9 (Droid-VM/mesa, `droidvm`) + the 30 patches listed in Droid-VM-UniXNU `scripts/data/adreno-compiler-inputs.json` (`patches/mesa/`: `turnip-darwin-kmd`, `turnip-darwin-virtgpu`, ...) | meson cross build, `-Dvulkan-drivers=freedreno -Dfreedreno-kmds=darwin`, release. Its 5633 weak flat-namespace imports are bound to the image itself (`macho-weak-self-binds.py`) |
| `libadreno_metal_bridge.a` | `external/metal2vulkan` 624bab3 + NativeMetal `bridge/patches` 0001-0024 (without 0020) + Droid-VM-UniXNU `patches/metal2vulkan` 0011-0038, behind `bridge/NativeMetalBridge.rs` | Rust 1.98.0, target `arm64e-apple-ios`, std built from `rust-src`, fat LTO. No `Cargo.lock` is pinned upstream: the crates are the newest that fit at build time |
| `NativeAdrenoMetal` | `external/NativeMetal` b0d6a07 (`NativeAdrenoMetalPlugin.mm`, `NativeBridgeMetalFrontend.mm`), `external/AdrenoPM4`, the bridge | The Rust objects' callback imports go through `RustPacBoundary.c`; their indirect branches through its trampolines (`rust-pac-rewrite.py`) |

The steps are the kernel base's own scripts (`build-turnip-darwin.py`, `build-adreno-metal-bridge.py`,
`build-adreno-metal-plugin.py`, `--target ios27`), run from a staged copy of its tree in `out/metal/root` with
`userland/metal/shim/` first in `PATH`: `xcrun`'s clang is `scripts/ios/ios-clang` (so the links go through `ios-ld`
and the stubs), `codesign` is `scripts/ios/ios-sign.py`, `strip` and `nm` are the linker's siblings; on macOS every
other `xcrun` question, and any about another SDK (rustc's `--sdk macosx` for the crates' build scripts), goes to
Xcode's `xcrun`, and `SDKROOT` is left unset so those build scripts link for the Mac. The staged copies differ from
upstream in the lines `stage` prints: meson's build-machine compiler, ninja's job count, a longer limit for the Rust
build, no `TurnipReplay.h` (it is recorded by a Mac-only host simulation; the plug-in includes it only when it
exists, so the prefix-replay diagnostic is absent), and, only when the compiler knows the warning (clang 23 on the
Linux PC, not Xcode 27.2's clang 21), `-Wno-error=unused-but-set-global`. Also not made:
`build/prime-list.txt` (the image's `.metallib` paths for shader priming; the plug-in primes nothing without it).
The script's probe daemon `adrenoprobed` is built beside the bundle (`out/metal/root/build/adreno-metal-plugin27/`)
and not placed.

**The bundle** (`out/userland/NativeAdrenoMetal.bundle`): `Info.plist` (`org.blu-sharky.NativeAdrenoMetal`, principal
class `NativeAdrenoMetalDevice`, MinimumOSVersion 27.0), `NativeAdrenoMetal`, `libvulkan_freedreno.dylib` (opened by
path by the plug-in), `oneios-target`. Both binaries are signed by `scripts/ios/ios-sign.py`;
`NativeAdrenoMetal.build.json` beside the bundle records the SDK, the stubs' cache, the source pins, sizes and CDHashes.

**Appended for backboardd** (`stage`, after the address check): `drivers/brightness/BacklightMode.inc` (BLControl,
`docs/hardware.md` 7a) and, since 2026-11-13, `userland/metal/DisplayWide.inc`: when the kernel's boot arguments have
`oneios-display-wide=1` (xnuhost's `display-format=rgba16f`), a constructor sets `CA_FORCE_FP16_FRAMEBUFFER=1` and
writes that option's stored byte (`_ca_debug_options` + 128, `0x1e702516c` + the slide), so the render server's
framebuffer is `RGhA` half floats and the display path keeps them whole
(`kernel/patches/oneios-hosted/display/README.md`, "Colour, depth and the panel"). iOS's log then has `OneiOS display:
half-float framebuffer asked (...)`. The headroom, threshold and virtualized overrides below stay as they are. Not
built or compiled yet (the plug-in builds on the Mac).

**The shared cache addresses.** Upstream's plug-in writes QuartzCore's options at fixed addresses of the iPad17,3
24A446 cache, relative to `CARenderServerStart`. They were re-found in this guest's cache
(`out/image/24A446/systemos.img`, cache UUID `77BC8C63-93DA-3E9B-BB9C-0BE2AF0C0E17`) and are recorded in
`userland/metal/hooks/iPhone18,2-24A446.json`; `stage` rewrites the staged `NativeAdrenoMetalPlugin.mm` from that file
and refuses to go on if the arm64e code holds an address the file does not name.

| What | iPad17,3 (upstream) | iPhone18,2 |
|---|---|---|
| `_CARenderServerStart` (the anchor) | `0x1846dce88` | `0x1846dce88` |
| `CA::WindowServer::IOMFBDisplay::framebuffer_pixel_format`; its `tbnz w8, #0` (word `0x37000608`) | `0x184461838`; `0x184461928` | the same |
| `debug_values[21]` (`CA_DISPLAY_EDR_HEADROOM`) | `0x1e7021014` | `0x1e7025014` |
| `debug_values[81]` (`CA_FP16_MIN_HEADROOM`) | `0x1e7021104` | `0x1e7025104` |
| `_ca_debug_options` (+128 force FP16, +156 EDR mirroring) | `0x1e702116c` | `0x1e702516c` |
| `CADeviceIsVirtualized::is_virtualized` | `0x1e701bdd9` | `0x1e701fdd9` |
| `CADeviceIsVirtualized::once` | `0x1e7020780` | `0x1e7024780` |
| the constant CFString of that query (a diagnostic note) | `0x1e9021680` | `0x1e9025680` |

QuartzCore's code is at the same addresses in both caches; its `__DATA_DIRTY` and the CFString are 0x4000 higher in
the iPhone's. Placed as upstream builds it, the plug-in would have written the headroom, the threshold, the option
byte and the once token 16 KiB below their places in backboardd. How they were found:

```sh
apfs-fuse -o ro out/image/24A446/systemos.img MNT       # the cache: MNT/root/System/Library/Caches/com.apple.dyld/
C=out/ios27-cache/dyld_shared_cache_arm64e              # (a copy of that folder; ipsw reads it much faster)
out/bin/ipsw dyld symaddr $C -i QuartzCore              # the cache has QuartzCore's local symbols:
#   0x1846dce88 _CARenderServerStart                     0x184461838 __ZN2CA12WindowServer12IOMFBDisplay24framebuffer_pixel_formatEv
#   0x184541f10 ___CADeviceIsVirtualized_block_invoke    0x1844eef00 __ZL10init_debugPv
#   0x1e7024fc0 __ZL12debug_values    0x1e702516c _ca_debug_options
#   0x1e701fdd9 __ZZ21CADeviceIsVirtualizedE14is_virtualized    0x1e7024780 __ZZ21CADeviceIsVirtualizedE4once
out/bin/ipsw dyld disass $C --vaddr 0x184461838          # framebuffer_pixel_format reads exactly these:
#   0x184461888 ldr s8, [0x1e7025000 + 0x104]     0x1844618c4 ldrb [.. + 0x1ec]    0x1844618d0 ldrb [.. + 0x208]
#   0x184461914 ldr x8, [0x1e7024000 + 0x780]     0x184461924 ldrb [0x1e701f000 + 0xdd9]
#   0x184461928 08 06 00 37  tbnz w8, #0, 0x1844619e8
out/bin/ipsw dyld disass $C --vaddr 0x184541f10          # adrp/add x0 = 0x1e9025680; strb w0, [0x1e701fdd9]
```

`debug_values[21]` is read by `CA::WindowServer::Display::edr_headroom` (0x18441f638, which that function calls):
`0x18441f660 ldr s0, [0x1e7025000 + 0x14]`. **RenderBox, WebGPU, ANGLE:** the frontend tells each a GPU
family by the caller's image path (`dladdr`), no address: all three images are in this cache under the paths the
code tests. The frontend's `quartzCoreCallers` diagnostic still holds offsets of the iOS 17 QuartzCore, as upstream
has it on the iPad; it only reads inside QuartzCore's image.

**Verified** (2026-11-11, SDK 26.5 headers, iOS 27 stubs): the bundle builds; `scripts/ios/macho-check.py` passes for
both binaries (every library has a stub of 24A446 and every bound import is exported by it; Turnip's 5633 weak
entrypoints are bound to itself); the image hook places the bundle and `owner-trust.json` lists both CDHashes
(sizes and hashes: `out/userland/NativeAdrenoMetal.build.json`).
**Built on the Mac** (2026-11-12, Xcode 27.2: SDK 27.2, Apple clang 21.0.0, ld-27106.1; Rust 1.98.0; stubs of
cache `77BC8C63`, 4723 stubs): `scripts/bg.sh metal userland/metal/build.sh`, 6 minutes 12 seconds with the Rust crates
already fetched (Turnip about 4 minutes, the bridge and the plug-in about 2). `macho-check.py` passes for both binaries
(259 of Turnip's 5892 imports bound to 24A446 stubs, 5633 weak ones bound to itself).

| File | Linux PC (2026-11-11, SDK 26.5, clang 23, ld64-956.6) | Mac (2026-11-12, SDK 27.2, Apple clang 21, Xcode's ld) |
|---|---|---|
| `NativeAdrenoMetal` | 19,091,344 bytes, CDHash `18535d2ab99e64fc2afa989e5000fc02c9e46f61` | 18,894,416 bytes, CDHash `efcefba302d65696438ff061c0a2c298aab86bff` |
| `libvulkan_freedreno.dylib` | 16,738,288 bytes, CDHash `23299678fa1606669218773f458e53c2583f3bc4` | 16,871,920 bytes, CDHash `2899d180e9da5beea0aa7220a12c4f2af39064d9` |

They differ because the compilers, the linkers and the SDK headers differ (the sources and the stubs are the same).
A set built from either lists its own two CDHashes in `owner-trust.json`; the plug-in of one set does not run
under the other's trust list. `ios-sign.py` is not a cause: it writes what Apple's codesign writes (Turnip's dylib
re-signed by both: the same bytes).

**Not verified:** anything at run time. No guest has loaded the bundle: until `0031-gpu-addon-mount.patch` no kernel
showed it to iOS (section 5.1), and that patch has compiled but not run. Whether dyld and AMFI of this guest accept the binaries, whether the
writes above have the effect they have on the iPad, and whether MetalCheck passes are all open.


### 7.1 OneiOS's patches of the Metal stack (take18, 2026-11-27)

`userland/metal/patches/{NativeMetal,metal2vulkan,mesa}/NNNN-<name>.patch`: upstream fixes ported onto the pinned stack
(NativeMetal `b0d6a07`, metal2vulkan `624bab3` with the base's lists, Mesa `cecc0e9`), and a few of OneiOS's own. Each
file's header gives its upstream commit, what it changes, why, its switch and whether it is removable. `build.sh stage`
applies the NativeMetal ones to the staged `drivers/AdrenoMetal`, lists the metal2vulkan ones after the board's `0038` in
the staged `build-adreno-metal-bridge.py` and the Mesa ones after the recorded list in the staged
`adreno-compiler-inputs.json`, so the base's scripts apply and check them as their own. Before any compile it checks that
`build-adreno-metal-plugin.py` finds every line it edits, that the staged Mesa is the pin with its whole list, and that the
bridge script applies its list to the pin (`--manifest-only`).

```sh
ONEIOS_METAL_SKIP="display-links-at-panel-rate mesa/0002" userland/metal/build.sh   # leave patches out (name, number-name, folder/...)
```

A word that names no patch stops the build. Each patch applies with or without any other, except
`NativeMetal/0010`, whose header says `Applies only after: 0008-... 0009-...`: it is left out with either (said on stderr),
and `NativeMetal/0016`, left out with `0003`.
`out/userland/NativeAdrenoMetal.build.json` lists the patches taken (`oneios_patches`) and the skip (`oneios_metal_skip`).

| Patch | Upstream | What | Switch (boot argument) |
|---|---|---|---|
| NativeMetal 0001 | NativeMetal 3c46b5e | a compute pipeline rebuilt with zero constants keeps its function until its reflection is read (cameracaptured's crash) | none |
| NativeMetal 0002 | 46fdc91 / 935c468 | the 2 s idle trim's dispatch timer lives (held by a local under ARC it never fired) | `oneios-idle-trim=0` |
| NativeMetal 0003 | macOS-DroidVM 4f77b11, NativeMetal 43f78ae | backboardd counts a video surface in use only while a command buffer reads it | `oneios-surface-use=video` (default), `all`, `life` |
| NativeMetal 0004 | NativeMetal 0e7550a | at most 3 uncompleted command buffers ahead; backboardd's reads of other processes' surfaces wait for their writers | `oneios-sched-pace=0`, `oneios-read-wait=0` |
| NativeMetal 0005 | none | thread CPU samples (`thread_info`, refused in WebKit's GPU process) only where the trace or journal reads them | none |
| NativeMetal 0006 | none | `pages_identity` stops calling a refused `mach_vm_region_recurse` and asks `mach_vm_region` | `oneios-region-identity=0` |
| NativeMetal 0007 | c6fb605 | a render pipeline refused for an unset constant is made again with the rest zero | none |
| NativeMetal 0008 | 36514d3 + 438a7c5 | `functionConstantsDictionary`, one per unspecialized function of a library | none |
| NativeMetal 0009 | 56044ae | reflection bindings conform to `MTLBufferBinding`, `MTLTextureBinding`, `MTLThreadgroupBinding` | none |
| NativeMetal 0010 | 2fc55d5 | `newArgumentEncoderWithBufferBinding:` | none |
| NativeMetal 0011 | 689d937 | Swift's `await commandBuffer.completed()` resumes (it never did) | none |
| NativeMetal 0012 | c35508d | IOSurface read-only texture row alignment 16, not 128 (WebKit layers drew nothing) | none |
| NativeMetal 0013 | none | with `oneios-compile-here=1`, the thread pipelines are asked on, once a process | none |
| NativeMetal 0014 | upstream OneiOS e84a46e | UIKit's in-process animation links at the panel's rate | `oneios-dl-full=0` |
| NativeMetal 0015 | none (take19) | the five private device queries every process logged "no device answer" for, answered by the bridge: `maxVertexAmplificationCount` 2, `maxComputeThreadgroupMemory` 32768 (the public length), `isLargeMRTSupported` YES, `supportsComputeCompressedTextureWrite` and `supportsConditionalLoadStore` NO; `gpuCoreCount` (the frontend's own 8) no longer asked | on; `oneios-device-answers=0` |
| NativeMetal 0016 | none (take19), after 0003 | backboardd counts an app's CAMetalLayer drawable (surface "CAMetalLayer Display Drawable") in use only from each commit to its completion, not for its texture's life (Maps' nextDrawable timeouts) | `oneios-drawable-release=1` (off by default) |
| NativeMetal 0017 | none (take20) | a client whose temporary directory the boot empties (/private/var/mobile/tmp: SpringBoard, cameracaptured, mediaplaybackd, chrono, messages) keeps its pipeline cache in `$HOME/Library/Caches/<folder>/m2v`, compiled once instead of at every boot | `oneios-client-cache=temp` (on by default) |
| NativeMetal 0018 | none (take20) | the render server keeps its render pipeline states (an equal descriptor returns the kept state at once) and makes its earlier boots' descriptors (prewarm.log, the journal) again 20 s after its first pipeline, on a utility thread | `oneios-prewarm=1` (off by default), `oneios-prewarm-max=N` |
| metal2vulkan 0001 | UniXNU d48df9c (0039) | backboardd's two-plane YCbCr textures over their planes alone where read in place | `oneios-ycbcr-planes=0` |
| metal2vulkan 0002-0004 | macOS-DroidVM a80044a, fec8a28, 3d247c4 (UniXNU 0040-0042) | rate-map buffer and opaque indirect pointer reflection, identity swizzle | none |
| metal2vulkan 0005 | upstream OneiOS 50873fe | spare command pools follow their recent use | `oneios-pool-cut=0` |
| metal2vulkan 0006 | upstream OneiOS cb32176 | the idle trim frees parked images and buffers and spare image blocks | `oneios-idle-spares=0` |
| metal2vulkan 0007 | NativeMetal 4411df9 (0034) | at a memory pressure rise every parked image and buffer goes first | none |
| metal2vulkan 0008 | NativeMetal c135133 (0041) | driver pipelines made on the asking thread where its stack holds 2 MiB | `oneios-compile-here=1` (off by default) |
| mesa 0001 | Mesa 78fd465c (UniXNU ac97948) | unused SP_xS base registers cleared | none |
| mesa 0002 | UniXNU fb9fb47 | Turnip's kernel submissions end only where a command buffer begins (GPU hang at a compositor's start) | none |
| mesa 0003 | upstream OneiOS cb32176 | the idle trim of Turnip's freed-BO cache, once a minute | `oneios-bo-cache-idle=0` |

`userland/metal/Switches.inc` (appended to the plug-in, every process) turns these boot arguments into the variables the
patches read, and sets `METAL2VULKAN_KEEP_ROOM_MIB=8` (upstream OneiOS e84a46e's KeepRoom.inc: the room each pool keeps in
one piece; `oneios-keep-room=MIB`, `0` the runtime's half block). It logs `OneiOS metal switches: ...` once where a boot
argument set one, and backboardd's YCbCr line. Add them with `boot-args-add=` in the image set's `xnuhost.conf`
([booter.md](booter.md) section 1).

**Tested on the PC (2026-11-27):** every series applies in order on the staged trees, and so does every series that
leaves one or two patches out; `build.sh stage` with a stand-in SDK (an empty `usr/include/stdio.h`, a stand-in `ld`)
runs its checks with all 25 and with skips; `cargo check` of the bridge with every patch for `aarch64-apple-darwin` and
`arm64e-apple-ios` (`-Z build-std`), and for `aarch64-apple-darwin` with each patch that shares a Rust file with another
left out in turn; the edited frontend and plug-in have no selector defined twice in one `@implementation`. **Not tested:** no Objective-C++ file was compiled (no iPhoneOS SDK
here), nothing ran on the phone. The CI (`.github/workflows/metal-plugin.yml`) is the first compile.

**CI.** A push to `ci/metal-plugin` builds the plug-in from the pushed commit (the owner approves every push). Commit
with a pathspec (`git commit -- userland/metal .github/workflows/metal-plugin.yml docs/gpu.md`), then
`git push -f origin HEAD:ci/metal-plugin`. "[metal-skip: NAME ...]" in the pushed commit's message, or the dispatch input
`skip`, leaves patches out. The step "Metal plug-in" prints a `metal: staged drivers/AdrenoMetal: patches/NativeMetal/...`
line per NativeMetal patch, the three `metal: checked:` lines, and at its end `OneiOS patches taken:` with the list.

**take20 (2026-11-27, prepared, not built):** NativeMetal 0018 (`oneios-prewarm=1`) applies on `b0d6a07` alone, after 0001-0017
and with 0003, 0005, 0007, 0013, 0014, 0015, 0016 or 0017 left out; its new section and its two in-method hooks pass
`clang++ -fsyntax-only -fobjc-arc` against stand-in declarations (the patch's own reading of the APIs, not Apple's headers); the
key's library print rests on `newLibraryWithFile:` setting the library's bytes and length (it does), and its constants are the
`constantsText` words sorted. Nothing of it has run. Why (take19's -loggpu journal): of backboardd's 586 render pipeline
creations 26 compiled (25 ms mean) and 560 found every artifact cached and still took 1.3-5.1 ms each on the render thread, in
bursts at a view's first use after the boot; that boot's store has no cache file read after its first minute (11:51:33 UTC;
the store sets a file's access time on every hit) while 410 of the 466 came later, so that time is the runtime making the
pipeline from parts in memory, which packing the cache into one file would not shorten.

**take20 (2026-11-27, prepared, not built):** NativeMetal 0017 applies on `b0d6a07` alone, after 0001-0016, and with 0003, 0014,
0015 or 0016 left out; its folder choice (the patch's own functions, cut from the patched plug-in) passes a host test with stand-ins
for CoreFoundation's bundle calls (cameracaptured, SpringBoard, an app's container, the switch, /var/empty, a missing or unwritable
Library/Caches). The CI is its first compile. Why (take19's and take18's Data stores): /var/mobile/tmp/m2v and
/var/mobile/tmp/com.apple.cameracaptured/m2v were written anew at every boot (51 and 52 entries at take19's, 214 and 52 over take18's
session), while backboardd's ~/Library/Caches cache was read at boot and kept.

**take19 (2026-11-27, prepared, not built):** NativeMetal 0015 and 0016 apply on `b0d6a07` + 0001-0014, alone (0015) or with
0003 alone (0016), and the series applies with each patch left out in turn; `build-adreno-metal-plugin.py`'s edits still find
their lines; `cargo check` of the bridge with every patch for `aarch64-apple-darwin` and `arm64e-apple-ios`; the new C++ lines
pass `clang++ -fsyntax-only` against stand-in declarations. The CI is their first compile. Two take18 messages got no patch:
backboardd's `Unsupported image function XRGB` is QuartzCore's variable blur (`CA::OGL::Context::variable_blur_surface`, a
`kCAFilterVariableBlur` filter) given a mask image of an opaque format (BGRX8888, RGBX8, RGBXh, RGBX16: image function XRGB in
`MetalContext::image_parameters`, which asks the device nothing); the blur is drawn with the mask all the same, and the format is
the mask's maker's. `binary archive refused: ... QuartzCore.framework/default.metallib` is the runtime refusing an Apple archive
(GPU binaries, not its container: `BinaryArchive(InvalidFile)`); Core Animation then makes its pipelines without one, and the
runtime still looks in its memo and its shader cache on disk before compiling. Each refusal is Core Animation asking for its
archive again (boot, 06:28:21, 06:42:31), each time before a burst of pipeline creations (the 106 `Metal.Pipelines` signposts
after an app close): it sets its pipelines up anew. Serving its file as an empty archive would only add misses (and refusals
under FailOnBinaryArchiveMiss); whether those creations compiled or hit the caches is what `log-gpu=1`'s pipeline journal says.

**On the phone (iOS's log):** `OneiOS metal switches:` (the boot arguments taken), `OneiOS display links: hooked`, and
for the opt-in `oneios-compile-here=1`, once a process, `native-metal: pipelines asked on thread 'NAME' (..., QoS 0x..,
N KiB of stack): the runtime makes them on it | on a thread of its own still (under 2 MiB of stack)`. backboardd's line
answers whether metal2vulkan 0008 changes anything there: under 2 MiB it does not, and the useful change is then a relay
thread with the asking thread's priority instead (not made). With 0015 no `native-metal: no device answer` line; with
`oneios-drawable-release=1`, in backboardd, `native-metal: CAMetalLayer drawable WxH 'BGRA': in use only while a command buffer
reads it` (the first four), and Maps' `Failed to acquire drawable, rendering to temporary texture` count is the A/B.

### 7.2 The stack 555b13d (2026-11-27): Droid-VM's tested GPU stack, OneiOS's patches carried to it

**What and why.** Droid-VM moved its iPadOS 27 guest to metal2vulkan `555b13d` (2026-11-10: 2,610 commits after the
merge base with our `624bab3`) on 2026-11-16 (Droid-VM/UniXNU `421e982`: "5566: iPadOS 27 boots to the home screen (widgets,
glass, wallpaper), Metal Check 41/42, GPU memory at the home screen as before"), with NativeMetal `935c468` and its board
patches of metal2vulkan carried over (`patches/metal2vulkan` 0011-0015, 0017, 0019-0021, 0023-0025, 0027-0031, 0033, 0036-0038,
0040-0042; 0016, 0018, 0022, 0026, 0032, 0035, 0039 dropped as done by `555b13d` or by bridge patch 0040; 0034 not carried).
`ONEIOS_METAL_STACK=555b13d` builds exactly that combination with OneiOS's patches on top. Not taken, and why:
NativeMetal `7e5c521` (the `macOS` branch: bridge patches 0046-0063 move the translator to `46e7cc96`, tested on macOS's
WindowServer, built by no iPadOS tree: UniXNU `8789b8d` pins `935c468`), and metal2vulkan `development`'s head (its old
runtime crate was deleted on 2026-11-20, `5d725aee`; the new runtime has another API, none of the board's patches, and its
only bridge is upstream UniXNU/AdrenoMetal's pull request 72 of 2026-11-25 on a fork of metal2vulkan). The survey with the
evidence: `/mnt/giochi/Linux/oneios/metal-upgrade/README.txt` (not in git).

```sh
userland/metal/build.sh                              # the stack 555b13d (out/metal-555b13d, patches-555b13d/, Switches-555b13d.inc)
ONEIOS_METAL_STACK=624bab3 userland/metal/build.sh   # take18's stack (out/metal, patches/, Switches.inc); with
                                                     # ONEIOS_METAL_SKIP=screenrec the sources of ci/metal-plugin 68f7072
scripts/setup/get-references.sh NativeMetal-935c468 metal2vulkan-555b13d Droid-VM-UniXNU-8789b8d   # the stack's three sources
```

The kernel is not built from `Droid-VM-UniXNU-8789b8d` (`kernel/pins.sh` keeps `62d0b11`); its `drivers/Adreno740`,
`drivers/GopFramebuffer` and `kits/AdrenoPM4` are the commits the kernel base has, so the plug-in speaks to the same kernel
interface (the read wait's method `0x7200+11` and its "ReadWait" answer included). The CI (`.github/workflows/metal-plugin.yml`)
builds the stack on a push to `ci/metal-upgrade`; `[metal-stack: 624bab3]` in the first line of the pushed commit's message,
or the dispatch input `stack`, builds the other (run 46049251449, the branch's first, built the stack 624bab3 with
`ScreenRecord.inc` that way by mistake: its commit's body named the tag, which was then looked for in the whole message).

**OneiOS's patches on this stack** (`userland/metal/patches-555b13d`; each header says what changed in the port):

| 624bab3 stack (7.1) | On 555b13d | Why |
|---|---|---|
| NativeMetal 0001, 0007-0012 | dropped | the same upstream commits are in `935c468` (0001, 0010, 0012 reverse-apply cleanly) |
| NativeMetal 0002 (idle timer), 0004 (pacing, read wait) | dropped; their switches are `NativeMetal/0002-base-features-switches` | `935c468` has the timer fix and `0e7550a`; it has no boot argument for them |
| NativeMetal 0003 (surface use) | `NativeMetal/0001-surface-use-while-commands-read` | `935c468` counts per command buffer only on macOS and for in-place 4:2:0; iOS's render server kept the life count |
| NativeMetal 0005 | `NativeMetal/0003-cpu-samples-only-for-diagnostics` | gate is `diag=1` |
| NativeMetal 0006 | `NativeMetal/0004-pages-identity-latch` | unchanged |
| NativeMetal 0013, metal2vulkan 0008 | dropped | bridge patch 0041 is the same code; the plug-in sets it ON in every process (`oneios-compile-here=0` turns it off) |
| NativeMetal 0014 | `NativeMetal/0005-display-links-at-panel-rate` | unchanged, at the file's new end |
| NativeMetal 0015 (take19) | `NativeMetal/0006-private-device-answers` | same code |
| NativeMetal 0016 (take19) | `NativeMetal/0007-drawables-in-use-while-read` | unchanged; after 0001; OFF |
| NativeMetal 0017 (take20) | `NativeMetal/0008-client-cache-kept-across-boots` | now behind the base's same-user shared directory |
| NativeMetal 0018 (take20) | `NativeMetal/0009-render-pipelines-kept-and-made-at-boot` | unchanged; OFF; the base has a warm pass of its own (below) |
| - | `NativeMetal/0010-pipeline-wait-bounded-switch` | new, OFF: `oneios-pipeline-wait-ms=N` |
| - | `NativeMetal/0012-prime-key-and-cache-line-by-compiler-ids` | new, no switch: the priming pass's key ends in Turnip's pipeline cache id, not its dylib's LC_UUID; the `shader cache` line (below) |
| staging edits of the frontend (OpenGL ES, 02-03/12) | `NativeMetal/0013-opengl-es-renderer-calls` | the same answers as a patch: `935c468`'s frontend differs at three of the five places |
| - | `NativeMetal/0015-opengl-es-programs` | new, ON (`oneios-gl-programs=0` turns it off; `oneios-gl-dump=1` writes each program out): a GLSL program's shaders (GL IR, `newFunctionWithGLESIR:inputsDescription:functionType:`) are made AIR by the system's own converter (`libGLVMPlugin.dylib`, `oglCodeGenServiceGenerateIR`) and taken by the bridge as libraries, so AppleMetalGLRenderer's pipelines are made instead of refused as "foreign function"; no Metal client sends those selectors. `userland/metal/tools/glir2ll.py` reads the IR's format, `userland/metal/tests/glir-check.py` compiles GL Probe's IRs with the stack's translator. Second round (run-gl1c): the converter's `air.mad` / `air.mod` calls respelled as `air.fma` / `air.fmod` (a mat4 uniform drew nothing); what happens to a GL app's programs, refused pipelines and first viewports is written to the app's `tmp/oneios-gl/programs.log`; the renderer's passes that ask to be drawn inverted (the private `yInvert` of a colour attachment: a CAEAGLLayer's or GLKView's drawable) are mirrored top to bottom, which Delta's upside-down picture lacked (`oneios-gl-yinvert=0`: as before; `oneios-gl-flip=1`: an experiment, one more mirroring of passes into IOSurface textures). Not done: OpenGL mode's clip space (z from -w), so a 3D GL app loses the near half of its depth range. Third round (run-gl2: two cocos2d games black with nothing of theirs reaching the plug-in): from a process's first GL context the log also holds every unanswered call, the textures made and refused and the first passes; `isComplete` of textures and buffers, the blit encoder's copy with options and the depth/stencil state's reads/writes answers are added; after 0013 now. Fourth round (run-gl4c): the cause of the black games: the renderer's swizzle on every depth renderbuffer, which the runtime refuses on a render target (`Texture(SwizzleWithWrites)`); such a texture is made without it in a GL process (`oneios-gl-swizzle=0`: as before). Fifth round (run-gl5): the renderer's private primitive types 5 (line loop) and 6 (triangle fan), which refused a whole command buffer, are drawn through index buffers made at the draw; ES 1's fixed-function modules are respelled so that the translator takes them |
| - | `NativeMetal/0016-gl-fan-loop-indices-kept` | new (2026-12-04), ON (`oneios-gl-fan-cache=0`: a buffer at every draw, as the fifth round): a GL app's triangle fans in order draw from ONE index buffer of the pattern (0, i, i + 1) for the largest fan seen (made once, never rewritten, replaced by a larger one); loops and indexed fans and loops are written into 256 KiB pages the command buffer holds, back to the spares in its completed handler; a restart index in an indexed fan or loop now begins the next one. The passes' milestone lines say how many each way drew |
| - | `NativeMetal/0017-gl-late-multisample-resolve` | new (2026-12-04), ON (`oneios-gl-resolve=0`: not done, as before): the resolve AppleMetalGLRenderer names at a pass's end (`setColorResolveTexture:...[yInvert:]atIndex:`) is done once the pass ended, on the same command buffer: a copy of a one-sample attachment of the target's format, or a draw with a pipeline of the patch's own Metal source that converts the format (RGBA8 renderbuffer, BGRA8 drawable), mirrors the rows (a CAEAGLLayer's drawable) and averages the samples of a real multisampled attachment (`oneios-msaa=1`); for the draw a GL process's multisampled colour textures are made with ShaderRead added and a memoryless one private (the bridge binds no texture for reading without ShaderRead; a memoryless one keeps nothing past its pass with `oneios-msaa=1`). Not antialiasing by default: the textures have one sample unless `oneios-msaa=1` |
| - | `NativeMetal/0018-gl-clip-space-depth` | new (2026-12-04), ON (`oneios-gl-clip=0`: as before): GL's clip space for z. A converted GL vertex function writes z' = (z + w) / 2 (edited on the converter's module through its LLVM's C API) and a GL pass's viewport gets znear' = 2 znear - zfar, the renderer's 0..1 clear viewport excepted, so a 3D GL app keeps the near half of its depth range and its depth is GL's |
| - | `NativeMetal/0019-app-frame-rate-cap-lifted` | new (2026-12-04), ON (`oneios-120hz=0`: off; `=cap`: the cap only): in a third-party app (an .app not of `com.apple.`) QuartzCore's `CADeviceDisableMinimumFrameDurationOnPhone()` answers YES, as the Info.plist key makes it (its dispatch_once token run first, its byte then set; both addresses in the hooks file and checked against six instruction words of a reader and two of the key's block), so display links, CAAnimations and CAMetalLayer presents are no longer clamped to 60 Hz; `setFrameInterval:1` gives the display's own rate. A rate an app asks (preferredFramesPerSecond 60) is kept |
| metal2vulkan 0001 (YCbCr planes) | dropped | bridge patch 0040 makes such textures over their planes in every process |
| metal2vulkan 0002-0004 | dropped | the base's `patches/metal2vulkan` 0040-0042 |
| metal2vulkan 0005, 0006, 0007 | dropped | `555b13d`'s `spares.rs` and bridge 0040's room thread and pressure path; no knob (`oneios-pool-cut`, `oneios-idle-spares` are gone) |
| mesa 0001, 0002 | dropped | in the base's recorded list (34 patches) |
| mesa 0003 | `mesa/0001-idle-bo-cache-trim` | unchanged |
| `ScreenRecord.inc` (screen recording, `/mnt/giochi/Linux/oneios/screenrec`) | appended for both stacks | opt-in `oneios-screenrec=1`; `ONEIOS_METAL_SKIP=screenrec` leaves it out |

**What changes without any switch** (read before the first session):
- Every pipeline cache entry is made again once: the runtime's and the translator's versions changed (`RUNTIME_VERSION` 2016,
  `SEMANTICS_VERSION` 2024 with the board's patches) and so did the build's id. The first session compiles as a new install.
- **What the shader cache is keyed by, and what a new build keeps** (read in a Data store that ran three CI builds of the same
  compilers, 2026-11-28). Not the plug-in's build, CDHash or date. (a) Translations: `<cache>/v1/<build>/`, `<build>` the SHA-256
  of the translator's version, its two artifact versions and its source digest (the runtime's `shader_cache`, `this_build()`):
  the runtime's own sources and the frontend are not in it. (b) The driver's pipeline data (`M2VPPLC` records in the content
  directory): named by Turnip's `pipelineCacheUUID`, which the base's `build-turnip-darwin.py` derives from Mesa's pin, the
  diff of its patches and its extra sources (`-Dtu-build-id`), not from the dylib's LC_UUID or file time. So a CI build that
  changes only the frontend or `.inc` files reads everything the build before wrote; a change of a metal2vulkan (translator)
  patch empties (a), a change of the Mesa pin or of ANY Mesa patch (ours too, `mesa/0001-idle-bo-cache-trim`) empties (b).
  (c) The priming pass's `prime-done` was the one key that followed the build (Turnip's LC_UUID, new at every link): NativeMetal
  0012 gives it Turnip's pipeline cache id instead (`OneiOSTurnipBuild.h`, written by `userland/metal/build.sh` from the turnip
  step's id; the build record's `turnip_cache_id`). The proof on the phone, without a switch, once a boot in backboardd (60 s
  after its first render pipeline, and at the prewarm pass's end): `native-metal: shader cache (WHEN): F found, N not found,
  W written; kept by translator T, Turnip U`. Two builds that print the same T and U share the files; a first boot of the
  newer one then has N far under F. What is made again at EVERY boot, new build or not: the driver's pipeline objects
  themselves (from the kept data) and, with `oneios-prewarm=1`, the kept states (`native-metal: prewarm: ...`).
- The cache directory: backboardd and every process of user `mobile` that may write it use
  `/var/mobile/Library/Caches/org.unixnu.metal` (SharedShaderCache.h: shared between processes, kept across boots); backboardd's
  old `/var/mobile/Library/Caches/com.apple.backboardd/m2v` is its next choice and is no longer written (its files can be
  removed from a Data store). The journal `pipelines.log` (`log-gpu=1`) is in the directory the device took.
- The warm pass (`metal-flow` bit 4, on): each pipeline state a program makes is recorded in
  `<cache>/pipeline-records-<program>.bin`; the program's next process makes them again in the background as its device opens.
- Driver pipelines are made on the asking thread where it has 2 MiB of stack (`METAL2VULKAN_COMPILE_ON_ASKING_THREAD=1`).
- No multisampling: every process's textures, passes and pipelines are made with one sample whatever it asks
  (`NATIVE_METAL_SINGLE_SAMPLE`, NativeMetal `8c1ea13` and later; `b0d6a07` kept the asked counts). Less GPU work in every
  multisampled pass (Core Animation's, VectorKit's), edges without their antialiasing. `oneios-msaa=1` keeps the asked counts.
- Two-plane YCbCr surface textures of `ShaderRead` usage alone are made over their planes in every process (take18: backboardd).
- `setPurgeableState:` discards: idle Volatile or Empty textures, buffers and heaps go on memory pressure and after ten seconds
  (NativeMetalPurge.rs; `gpu-purge=0`).
- NOT changed, by OneiOS's own doing: the render server's queue priority. NativeMetal `935c468` no longer sets
  `METAL2VULKAN_QUEUE_PRIORITY=high` in the render server (upstream `2dc12fb` forwards Core Animation's `setGPUPriority:` to
  Turnip's `tu_darwin_set_priority`), and the board's Turnip has no such function (it is in `turnip-gmem-mutable-swap.patch`,
  outside the board's Mesa list; `llvm-nm` of the built library shows it), so the compositor's ring would be an app's and the
  host would see no deadline queue (`turnip-darwin-deadline-queue.patch` asks for one only for a queue made at high or
  realtime priority). `Switches-555b13d.inc` sets `high` in backboardd again, as `b0d6a07`'s plug-in did
  (`oneios-queue-priority=low|medium|high|realtime`, or `=base` for none). Found by checking the CI's Turnip for the symbol.
- `METAL2VULKAN_KEEP_ROOM_MIB=8` stays OneiOS's default, measured on the older runtime only (`oneios-keep-room=0`: the runtime's).

**Switches.** OneiOS's (boot arguments, `Switches-555b13d.inc` and `NativeMetal/0002`): `oneios-surface-use=video|all|life`,
`oneios-idle-trim=0`, `oneios-sched-pace=0`, `oneios-read-wait=0`, `oneios-region-identity=0`, `oneios-bo-cache-idle=0`,
`oneios-keep-room=MIB`, `oneios-dl-full=0`, `oneios-device-answers=0`, `oneios-drawable-release=1`,
`oneios-client-cache=temp`, `oneios-prewarm=1` (`oneios-prewarm-max=N`), `oneios-ycbcr-planes=0`, `oneios-compile-here=0`,
`oneios-pipeline-wait-ms=N`, `oneios-queue-priority=low|medium|high|realtime|base`, `oneios-msaa=1`, `oneios-screenrec=1`, and the
OpenGL ES ones (`oneios-gl-programs=0`, `oneios-gl-dump=1`, `oneios-gl-yinvert=0`, `oneios-gl-answers=0`, `oneios-gl-swizzle=0`,
`oneios-gl-flip=1`, `oneios-gl-fan-cache=0`, `oneios-gl-resolve=0`, `oneios-gl-clip=0`), and `oneios-120hz=0|cap` (NativeMetal 0019).

**The CI's caches (2026-12-04).** `build.sh keys` keys each long build by its own inputs only (its comment lists them): a
NativeMetal patch of the frontend, a switch, an `.inc` file or another part of `build.sh` no longer rebuilds the Rust bridge
(23-25 minutes) or Turnip; only a metal2vulkan patch, a NativeMetal patch that edits `bridge/` (today 0004, 0006, 0010), the
bridge's scripts, Cargo's lock or the Rust toolchain do (and a Mesa patch, its scripts and tools, or the stubs for Turnip).
Checked here on the staged `bridge/`: its hash is the same with and without 0016 or 0019 and differs without 0004 or 0010. The
key names carry the runner's OS and architecture. A run that hits both caches takes about 10 minutes on the Intel runner (the
tools, the sources, the stage and the plug-in step), against 35-40 with the bridge built (run 47384382855's steps).
When no arm64 Mac is free: `gh workflow run metal-plugin.yml --ref BRANCH -f runner=macos-15-intel`, on the branch whose pushes
filled the caches (GitHub restores a branch's caches only on that branch and the default one), or a push to `ci/appinst-intel`.
The base's own, read by the plug-in from the boot arguments as each process opens its device:

| Boot argument | Default | Effect |
|---|---|---|
| `metal-flow=N` | 7 | bits: 1 render encoder calls lowered on the runtime's lowering thread, 2 a command buffer submitted at its commit, 4 the warm pass; a value given also logs the `FL` counts |
| `gpu-purge=0` | on | nothing declared Volatile is discarded |
| `gpu-ycbcr-planes=0` | on | two-plane YCbCr surface textures with their converted image |
| `ca-triple-buffer=1` | off | backboardd: Core Animation's `CA_FORCE_TRIPLE_BUFFERED_LATENCY` (a frame rendered ahead instead of each frame waiting for the last one's buffer). Droid-VM's iPadOS board sets it; OneiOS's native images do not |
| `log-gpu=1`, `diag=1`, `gpu-trace=1` | off | the GPU stack's log lines and the pipeline journal; every diagnostic (telemetry table, `timing.log`, `runtime-policy.log`); the frame trace |
| `tu-debug=FLAGS`, `tu-cb=1` | `nocb`, off | Turnip's `TU_DEBUG` for every process (also the file `/private/var/ngpu/tu_debug`); concurrent binning |
| `metal-tile=1` | off | the device answers `supportsTileShaders` yes (Core Animation's tile downsample and blur paths; the runtime refuses part of tile shading) |
| `wallpaper-freeze=1` | off | a Poster renderer stops submitting once it stored a frame of two million pixels or more |
| `fb-bgra=1`, `swaptest=1` | off | the framebuffer format branch of QuartzCore patched; the plug-in's swap test in the render server |

Files under `/private/var/ngpu/debug`, read as a process opens its device (the GPU addon can carry them:
`ONEIOS_ADDON_DEBUG="NAME NAME=TEXT ..." userland/metal/build.sh addon`; not tried on a phone, and a file written once may stay
in the Data store): `env` (each `NAME=VALUE` line goes into the process's environment: every `METAL2VULKAN_*`, `TU_*`,
`NATIVE_METAL_*` variable and Turnip's driconf options without a rebuild), `no-scheduled-pacing`, `scheduled-depth`,
`no-surface-sync`, `no-surface-flush`, `no-display-hold`, `keep-room-mib`, `block-mib`, `client-bo-cache-mb`,
`bo-cache-unsplit`, `no-lazy-bos`, `no-backing-cover`, `no-inline-memoryless`, `no-answer-cache`, `no-ycbcr-planes`,
`no-encode-thread`, `encode-thread`, `no-encode-priority`, `encode-priority`, `client-mem`, `texture-log`, `draw-stats`,
`dump-libraries`, `dump-now`, `dump-cb-now`, `mesa-log`, `gpu-traces`, `source-race`, and the board's `dont-care-store`,
`dont-care-mask`, `full-barriers`, `rot-kernel`, `rot-swap`, `rot-noload`. Environment variables of note (through `debug/env`):
`NATIVE_METAL_SHARED_CACHE_DIR` (empty: no shared directory), `NATIVE_METAL_NO_SHADER_CACHE`, `NATIVE_METAL_SINGLE_SAMPLE=0`
(a process's own sample counts instead of single-sample rendering), `METAL2VULKAN_BLOCK_MIB`, `METAL2VULKAN_KEEP_ROOM_MIB`,
`METAL2VULKAN_BACKING_COVER=0`, `METAL2VULKAN_POOL_REPORT=1`, `METAL2VULKAN_LOG_PIPELINES`, `METAL2VULKAN_LOG_MEMORY`,
`METAL2VULKAN_LOG_SHADOWS`, `TU_DARWIN_BO_CACHE_MB`, `TU_DARWIN_BO_CACHE_SMALL_MB`, `TU_DARWIN_LAZY_BOS=0`.
Also in the base and unused by OneiOS so far: a pipeline pack in the addon (`NativeAdrenoMetal.m2vpack`, imported into the
render server's cache directory before the runtime reads it; `NativeAdrenoMetal.cacheexport` makes the plug-in export one).

**Tested on the PC (2026-11-27):** `build.sh stage` of both stacks with a stand-in SDK (555b13d: the 10 NativeMetal patches, the
hooks' six addresses replaced, the base's plug-in script finding every line it edits, the staged Mesa `cecc0e9` with its 35
patches, the bridge script applying its 36 metal2vulkan patches to `555b13d`; 624bab3: 33 Mesa and 59 metal2vulkan patches, as
take18); every NativeMetal patch of `patches-555b13d` left out in turn (0007 with 0001); `cargo +1.98.0 check -Z build-std` of
the staged bridge crate for `arm64e-apple-ios`: clean, no warning. **Not tested:** no Objective-C++ compile outside the CI, no
run in iOS. On the phone: `OneiOS metal switches:` in iOS's log; serial `oneios-gpu-text: NAME[pid] cache
Library/Caches/org.unixnu.metal` for each client that took a kept directory; backboardd's marker `0x6815` (the shared
directory served it) or `0x6814` (its own folder).
