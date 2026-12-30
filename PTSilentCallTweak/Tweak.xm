// ============================================================
// PTSilentCall 1.0.0 —— 来电静音 + 收进灵动岛 + 按 SIM 线路过滤
//
// 骨像是 PTProbe 2.9.2（真机验证过的收岛链，一行未改），新增的是静音。
// 0.4.2 起有四档行为开关：总开关 / 静音 / 来电收岛 / 专注限定。
// 0.8.6 加「生效线路」列表，设置页共五项。1.0.0 起不含任何诊断输出机制。
//
// 【静音为什么只有一句，却要单独一个进程】
//   唯一有效开关是 -[TUCall suppressRingtone]（0.3.16 真机 4/4，
//   0.3.32 逐字回退复核：拿掉它以外的一切写法都不响）。但 SpringBoard
//   里的 TUCall 不是真正播铃的那个对象，在那儿调是空转 —— 0.3.32 日志
//   四条成功全在 InCallService，[桌面] 零条。所以本包注入两个进程：
//     SpringBoard    → 取号 + 收岛 + 画号码
//     InCallService  → 只做 suppressRingtone
//   两边各自的配置来源不同：SpringBoard 读得到 prefs；InCallService 在沙盒里
//   读不到（这是 0.8.9 实测确认的，不是推测），只能读 SpringBoard 写进它
//   容器的那份小配置。跨进程只传配置，不传任何运行时参数。
//   唯一需要跨进程共享的运行时状态是「现在是不是专注模式」：SpringBoard 被动
//   镜像 DND，写进 Darwin 通知状态；InCallService 读不到就按「未知 = 不满足」
//   处理，宁可不动也不误静音。
//
// 【一条链，三步，顺序固定】（0.22 实测：iPhone15,3 / iOS 16.4.1）
//   ① _alertingSource 2 -> 0        isAlerting 读的是这个「来源枚举」
//   ② setAlerting:NO                + _updateAlertAssertionIfNecessary
//   ③ 系统自己把 layoutMode 3 -> 2，横幅在 0.13 秒内收成胶囊
// 只做②实测 isAlerting 仍为 1、画面不动；只做①也不动。两步合起来才成立。
//
// 【号码为什么等岛停稳才出现】
// 屏幕上那块黑由 InCallService 远程进程（ScenePresenterView）绘制，我们的
// 垫片在 SpringBoard 按容器 bounds 绘制，两者动画不同源，实测差约 9pt/边。
// 收岛途中跟着画，两侧必然露出直角台阶。所以动画期间整块不显示，等宽度
// 速度降到肉眼静止（|Δw|<=0.16pt/帧，连续 3 帧 = 24ms）再从岛底边长出来。
// 判据只能看「速度」不能看「宽度」：2.8 用 sw<=190 当帧起步，快速收缩段
// 一帧就采到 189，那时离视觉停稳还差 300ms，结果就是上下割裂。
//
// 【垫片为什么是「长出来」不是「淡进来」】
// 黑块在亮壁纸上做半透明，50% 就是一块灰 —— 实测是"很淡 → 中灰 → 实心"
// 三段跳，比不做动画更难看。所以垫片全程 opacity=1，只有底边在 0.11 秒里
// 从岛底边往下走 15.5pt，文字等黑底盖过自己再浮现。
//
// 【铁律】
//   不用 dyld 名字 API / 不用 objc_getClassList
//   每个 hook 必调原 IMP / 启动路径零 CF 零 ObjC
//   （1.1.1 在 constructor 里读 CFPreferences，直接崩在 dyld 初始化阶段）
//
// 【开关】
//   设置 → PTSilentCall（com.123bnb.ptsilentcall 域）：
//     on      总开关      默认开      关掉 = 收岛和静音一起停
//     silent  静音        默认开      只管铃声与震动
//     island  来电收岛    默认开      只管收岛与号码行
//     focus   专注限定    默认关      开 = 只有专注模式中才动作，否则整组不动作
//     simMode 生效线路    默认关（全部线路）  开 = 只对 simUUID 那一张卡动作
//   生效 = on && (对应功能键) && (focus ? 专注中 : YES) && (simMode ? 本通是所选线路 : YES)
//   紧急文件 touch /tmp/PTSilentCall.off 仍然最高优先级，但只有 SpringBoard
//   侧确定能读到（ICS 的 /tmp 可能是容器目录），日常请用总开关。
// ============================================================

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "PTShared.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <stdio.h>
#import <stdlib.h>
#import <stddef.h>
#import <math.h>
#import <notify.h>

// ============================ 调参表 ============================
// 会影响观感的数字全在这一段，调行为只改这里。

// --- 收岛时序 ---
#define AL_STEP_DELAY      0.03   // 横幅成形 -> 清 _alertingSource
#define AL_SETTLE_DELAY    0.15   // 压完 alerting -> 复查 layoutMode
#define ADOPT_POLL_GAP     0.10   // 兜底轮询间隔
#define ADOPT_POLL_MAX     12     // 轮询上限（1.2s），之后不再打扰用户手动展开

// --- 停稳判据：决定号码何时开始生长 ---
#define ISLAND_MAX_W     190.0    // 胶囊量级的宽度上限
#define STILL_EPS          0.16   // 每帧允许的宽度变化，≈20pt/s
#define STILL_FRAMES          3   // 连续满足帧数，24ms
#define EXPANDED_W       400.0    // 展开态（横幅）判定

// --- HUD 尺寸与生长 ---
#define HUD_GAP            1.5    // 文字上沿距岛底边
#define HUD_H             12.0    // 文字行高
#define HUD_FONT           9.5
#define HUD_GROW           0.11   // 底边从岛底边长满的用时
#define HUD_EASE0          0.15   // easeOutCubic 起点：首帧就有位移
#define HUD_EXTRA (HUD_GAP + HUD_H + 2.0)   // 岛底边以下最大露出高度 = 15.5
#define HUD_TEXT_RP        0.46   // 黑底盖过文字下沿时的进度，文字开始浮现
#define HUD_TEXT_FADE      0.22   // 文字淡入占用的进度
#define PAD_MOVE_EPS     0.002    // 垫片几何变化阈值（远小于一个像素 0.33pt）

// --- 驱动 ---
#define HUD_TICK           0.008  // 8ms ≈ 120Hz
#define HUD_WAIT_MAX        1000  // 等容器上屏的上限帧数（8s）
#define BUILD_RETRY_MAX        6  // sceneView 未就绪的重试次数
#define BUILD_RETRY_GAP     0.08

// --- 安装 ---
#define INSTALL_TRY_MAX       30
#define INSTALL_FAST_GAP     0.5  // 前 10 次
#define INSTALL_SLOW_GAP     2.0

// ============================ 进程标识 ============================
static int gIsSB = 0;      // 1=SpringBoard（取号+收岛） 0=InCallService（只静音）

static BOOL flag_exists(const char *name) {
    char p[256];
    snprintf(p, sizeof(p), "/var/mobile/Library/Preferences/%s", name);
    if (access(p, F_OK) == 0) return YES;
    snprintf(p, sizeof(p), "/tmp/%s", name);
    return access(p, F_OK) == 0;
}

// ============================ 运行时工具 ============================
// 私有类没有头文件，只能按名字问。这些包装只做一件事：把「有就调用、没有就
// 返回默认值」收敛到一处，避免每个调用点重复 respondsToSelector 与强转样板。

static id MSG0(id o, const char *s) {
    if (!o) return nil;
    SEL sel = sel_registerName(s);
    if (![o respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, sel);
}

static long long MSGI(id o, const char *s) {
    if (!o) return -999;
    SEL sel = sel_registerName(s);
    if (![o respondsToSelector:sel]) return -999;
    return ((long long (*)(id, SEL))objc_msgSend)(o, sel);
}

// BOOL 返回值单独一个包装：arm64 上 BOOL 只有 w0，用 long long 读 x0
// 会把高位垃圾一起读进来，判 == 1 时偶发失败。
static BOOL MSGB(id o, const char *s) {
    if (!o) return NO;
    SEL sel = sel_registerName(s);
    if (![o respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel);
}

static void MSGV(id o, const char *s) {
    if (!o) return;
    SEL sel = sel_registerName(s);
    if (![o respondsToSelector:sel]) return;
    ((void (*)(id, SEL))objc_msgSend)(o, sel);
}

// 带一个 BOOL 参数的调用（setXxx:）。0.4.6 起用来把「压住铃声」显式放开。
static void MSGVB(id o, const char *s, BOOL v) {
    if (!o) return;
    SEL sel = sel_registerName(s);
    if (![o respondsToSelector:sel]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(o, sel, v);
}

// 按名字读写 ivar，不硬编码偏移；全部主线程调用，无并发。
static long long iv_q(id obj, const char *name) {
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return -999;
    return *(long long *)((char *)obj + ivar_getOffset(iv));
}

static long long iv_q_set(id obj, const char *name, long long val) {
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return -999;
    long long *p = (long long *)((char *)obj + ivar_getOffset(iv));
    long long old = *p; *p = val; return old;
}

static BOOL HK(Class c, const char *sel, IMP repl, IMP *orig) {
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, sel_registerName(sel));
    if (!m) {  return NO; }
    *orig = method_setImplementation(m, repl);
    
    return YES;
}

// 给「继承来的方法」用：viewWillAppear: 是 UIViewController 的，直接
// method_setImplementation 会改掉父类实现，全系统所有控制器一起中招。
// class_addMethod 先给本类加一个自己的 IMP，父类保持原样。
static BOOL HKOwn(Class c, const char *sel, IMP repl, IMP *orig) {
    if (!c) return NO;
    SEL s = sel_registerName(sel);
    Method m = class_getInstanceMethod(c, s);
    if (!m) {  return NO; }
    const char *t = method_getTypeEncoding(m);
    if (!t) return NO;
    IMP old = method_getImplementation(m);
    if (class_addMethod(c, s, repl, t)) *orig = old;          // 本类新增，父类不动
    else                                *orig = method_setImplementation(m, repl);
    
    return YES;
}

static const char *geo_cls(id o) {
    return o ? class_getName(object_getClass(o)) : "nil";
}

// ============================ 开关 ============================
// 四个键，同一个域 com.123bnb.ptsilentcall，设置页写的也是这里：
//   on      总开关      默认开
//   silent  静音        默认开
//   island  来电收岛    默认开
//   focus   专注限定    默认关（开 = 只有专注模式下才动作）
// 总开关是总闸；silent / island 各管自己那一条；focus 是加在前两者前面的
// 时间条件 —— 满足不了，本通就完全按系统原生走，等于没装。
//
// 判定组合（feat 为 silent 或 island）：
//   生效 = on && feat && (focus ? 当前专注中 : YES)
static const char *kFocusNotify = "com.123bnb.ptsilentcall.focus";
static const char *kCfgNotify   = "com.123bnb.ptsilentcall.cfg";
// 0.8.2：设置页点「刷新线路列表」/ 每次进入设置页时 post 这个 name，
// SpringBoard 收到就重新静态枚举一次（0.8.1 的刷新按钮只重读了本地数组，
// 从来没触发过扫描 —— 所以点了永远没反应）。
static const char *kRescanNotify = "com.123bnb.ptsilentcall.rescan";

// 四档开关的跨进程镜像（bit0=on bit1=silent bit2=island bit3=focus）。
// 为什么不能只读 prefs：InCallService 跑在自己的沙盒里，0.4.4 的真机日志
// 已经给出结论 —— CFG on=-1 silent=-1 island=-1 focus=-1，四个键一个都读
// 不到（cfprefsd 拒绝 + /var/mobile/Library/Preferences 被沙盒挡）。静音在
// ICS 执行，所以总开关以前根本管不住静音。
//
// 两条通道，都是「谁改谁发布、ICS 只读」：
//   ① Darwin 通知状态（快，秒级）
//   ② ICS 自己容器里的一个小文件（稳，SB 直接写进去，ICS 读 $HOME）
// 通知这条 0.4.4 失败的原因是生命周期：state 挂在 name 的注册上，最后一个
// client cancel 掉，notifyd 会把 name 连同 state 一起释放。所以 token 必须
// 常驻，进程活多久就留多久。
static int  gCfgTok = 0, gFocusTok = 0;
static BOOL gCfgTokOk = NO, gFocusTokOk = NO;

static int cfg_token(void) {
    if (!gCfgTokOk)
        gCfgTokOk = (notify_register_check(kCfgNotify, &gCfgTok) == NOTIFY_STATUS_OK);
    return gCfgTokOk ? gCfgTok : 0;
}

static int focus_token(void) {
    if (!gFocusTokOk)
        gFocusTokOk = (notify_register_check(kFocusNotify, &gFocusTok) == NOTIFY_STATUS_OK);
    return gFocusTokOk ? gFocusTok : 0;
}

// —— 通道②：文件 ——
// 路径是 ICS 的数据容器：/var/mobile/Containers/Data/Application/<UUID>/
// Library/Caches/ptsilentcall.cfg。SB 不在沙盒里，按容器元数据找到 InCallService
// 那一份；ICS 读自己的 $HOME，纯文件，不经过任何跨进程服务。
static char gCfgFile[256] = {0};
static char gCfgFileSig[128] = {0};   // 上次写进去的完整内容，一样就不再动盘
static int  gCfgScanning = 0;

static int  cfg_int(const char *key, int def);
static void line_prefs_uuid(char *out, size_t cap);
static void cfg_file_write(int mask);

// 0.7.3：这里原来是在主线程同步枚举的。
// iPhone 上 /var/mobile/Containers/Data/Application 下有几百个容器目录，
// 每个都要读一次 metadata.plist（闪存随机读），整趟下来几十毫秒。
// 而它的调用点是 try_install 的第一轮（启动后 0.3s）—— 正是 SpringBoard
// 启动最敏感的时候，等于每次 respring 都在这里顿一下。
// 现在丢到后台队列，算完再回主线程落账；没算完之前 cfg_file_write 直接跳过，
// 由 Darwin 通知通道顶上（0.4.5 已实测 notify 通道可用），不影响功能。
// 0.8.1：block 不能捕获 C 数组（clang 报 cannot refer to declaration with
// an array type inside block），但可以按值捕获 struct。MRC 下 block 捕获
// 对象会走 retain/release —— 那正是 0.8.0「一开设置页就 SIGBUS」的根因；
// 用 struct 装字符缓冲，block 里只做字节拷贝，完全不碰 objc 引用计数。
typedef struct { char p[256]; } pt_path_box;
typedef struct { char ph[64]; char nm[64]; char ln[32]; char uu[64]; } pt_ident_box;

static void cfg_file_init(void) {
    if (gCfgFile[0] || gCfgScanning) return;
    gCfgScanning = 1;
    // 0.8.0 修（这次是崩溃）：这下面必须用纯字节传递结果，不能用 NSString。
    // 本 tweak 是 MRC 编译（只有 Preferences 那个 bundle 开了 -fobjc-arc）。
    // 原写法是 NSString *found 在 @autoreleasepool 里赋成 autorelease 对象，
    // pool 退出时对象已 dealloc，指针悬垂；随后 dispatch_async 复制内层 block
    // 要 retain 它 —— 就是在这条指令上 SIGBUS：
    //   objc_retain -> _Block_object_assign -> _Block_copy -> dispatch_async
    // 崩溃报告的故障线程 queue=com.apple.root.utility-qos、返回地址
    // PTSilentCall.dylib+0x7250，与这段代码逐条对得上。
    // 现在路径在 pool 内就拷进 struct（C 数组不能进 block，struct 可以按值
    // 拷贝），MRC/ARC 都不会再碰 objc_retain。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        pt_path_box box;
        memset(&box, 0, sizeof(box));
        @autoreleasepool {
            NSString *base = @"/var/mobile/Containers/Data/Application";
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray *us = [fm contentsOfDirectoryAtPath:base error:NULL];
            // 认容器元数据里的 bundle id 找到 InCallService 那一份。
            for (NSString *u in us) {
                NSString *dir = [base stringByAppendingPathComponent:u];
                NSString *meta = [dir stringByAppendingPathComponent:
                                  @".com.apple.mobile_container_manager.metadata.plist"];
                NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:meta];
                if (![d[@"MCMMetadataIdentifier"] isEqualToString:@"com.apple.InCallService"]) continue;
                NSString *caches = [dir stringByAppendingPathComponent:@"Library/Caches"];
                [fm createDirectoryAtPath:caches withIntermediateDirectories:YES
                               attributes:nil error:NULL];
                NSString *full = [caches stringByAppendingPathComponent:@"ptsilentcall.cfg"];
                const char *c = [full UTF8String];       // 仍在 pool 内，对象有效
                if (c) snprintf(box.p, sizeof(box.p), "%s", c);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (box.p[0] && !gCfgFile[0]) {
                snprintf(gCfgFile, sizeof(gCfgFile), "%s", box.p);
                gCfgFileSig[0] = 0;     // 强制下一轮真写一次
                // 路径一找到就先落一份完整配置：否则装完第一次开机，SB 还没走到
                // 任何 publish 点，ICS 手里是空的，第一通电话就判不了。
                int sim = (cfg_int("simMode", 0) == 1) ? 1 : 0;
                int m = ((cfg_int("on", 1) & 1) << PT_BIT_ON) |
                        ((cfg_int("silent", 1) & 1) << PT_BIT_SILENT) |
                        ((cfg_int("island", 1) & 1) << PT_BIT_ISLAND) |
                        ((cfg_int("focus", 0) & 1) << PT_BIT_FOCUS) |
                        (sim << PT_BIT_SIM);
                cfg_file_write(m);
            }
            gCfgScanning = 0;
        });
    });
}

// 0.9.0：这个文件就是 ICS 的整份配置。
// 以前只写开关位图，于是「选了哪张卡」永远过不去 —— ICS 在沙盒里读不到 prefs
// （0.8.9 日志 CFG on=-1 silent=-1 ... LINE ics cfg=none 实证）。
// 现在把 simMode 和 simUUID 一起写进来，ICS 只认这一份，不再碰 prefs。
// 格式三行：mask / simMode / simUUID（未选线路时为空）。
static void cfg_file_write(int mask) {
    if (!gIsSB) return;
    cfg_file_init();
    if (!gCfgFile[0]) return;

    int sim = (cfg_int("simMode", 0) == 1) ? 1 : 0;
    char uu[64] = {0};
    if (sim) line_prefs_uuid(uu, sizeof(uu));
    char b[208];
    int n = snprintf(b, sizeof(b), "%d\n%d\n%s\n", mask & 0x1F, sim, uu);
    if (n <= 0) return;
    if (!strcmp(b, gCfgFileSig)) return;        // 内容没变，不白写一次闪存

    // 0.9.1：原子替换。原来 O_TRUNC 直接改目标文件，ICS 若恰好在「已截断、
    // 还没写完」的那几微秒里读，会拿到空文件 → 本通放行。写临时文件再 rename，
    // ICS 永远只会看到完整的旧版或新版。
    char tmp[264];
    snprintf(tmp, sizeof(tmp), "%s.tmp", gCfgFile);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    ssize_t r = write(fd, b, (size_t)n); (void)r;
    close(fd);
    if (rename(tmp, gCfgFile) != 0) unlink(tmp);
    snprintf(gCfgFileSig, sizeof(gCfgFileSig), "%s", b);
}

// 读回整份配置。成功返回 mask（0..31），失败 -1。
// 旧格式只有第一行（更早的只有 mask、没有后面几行），缺失项按默认值处理
// —— simMode=0（不过滤）、uuid 空，都不会误拦。
static int cfg_file_read_ex2(int *simOut, char *uuidOut, size_t cap) {
    if (simOut) *simOut = 0;
    if (uuidOut && cap) uuidOut[0] = 0;
    // HOME 是首选（SB 写的就是这个容器路径）；万一环境变量没给，用
    // NSHomeDirectory 补 —— 它跟 HOME 指向同一个容器，不依赖 shell 环境。
    char home[192] = {0};
    const char *h = getenv("HOME");
    if (h && h[0]) snprintf(home, sizeof(home), "%s", h);
    if (!home[0]) {
        NSString *nh = NSHomeDirectory();
        const char *c = nh ? [nh UTF8String] : NULL;
        if (c) snprintf(home, sizeof(home), "%s", c);
    }
    if (!home[0]) return -1;
    char p[256];
    snprintf(p, sizeof(p), "%s/Library/Caches/ptsilentcall.cfg", home);
    int fd = open(p, O_RDONLY);
    if (fd < 0) return -1;
    char b[208] = {0};
    ssize_t r = read(fd, b, sizeof(b) - 1);
    close(fd);
    if (r <= 0) return -1;
    b[r] = 0;
    int m = atoi(b);
    if (!PT_MASK_VALID(m)) return -1;           // 0.9.5：上限收口到 PT_MASK_ALL（bit0..bit5）
    char *l2 = strchr(b, '\n');
    if (l2) {
        if (simOut) *simOut = atoi(l2 + 1);
        char *l3 = strchr(l2 + 1, '\n');
        if (l3) {
            char *s = l3 + 1;
            char *e = strchr(s, '\n');
            size_t n = e ? (size_t)(e - s) : strlen(s);
            if (uuidOut && cap) {
                size_t k = n >= cap ? cap - 1 : n;
                memcpy(uuidOut, s, k);
                uuidOut[k] = 0;
            }
        }
    }
    return m;
}

static int cfg_file_read_ex(int *simOut, char *uuidOut, size_t cap) {
    return cfg_file_read_ex2(simOut, uuidOut, cap);
}

static int cfg_file_read(void) { return cfg_file_read_ex(NULL, NULL, 0); }

// 哨兵：state = mask + 1，0 表示从未发布
static void cfg_publish(int mask) {
    mask &= 0x1F;               // bit4 = simMode（bit0..bit4）
    cfg_file_write(mask);
    notify_set_state(cfg_token(), (uint64_t)(mask + 1));
    notify_post(kCfgNotify);
}

// -1 = 从未发布
//
// 0.7.3：原来这里每次读都 register_check + cancel。Darwin notify 的 state 是
// 挂在 name 上、由所有持有该 name 的 token 共同维持的；cancel 掉最后一个 token
// 时 notifyd 会回收 state。SB 和 ICS 同时启动，谁先读到、谁后读到全看调度，
// 于是「刚发出去的开关位图读回来是 -1」—— 0.4.4 那次的 mask=-1 就是这个，
// 当时只在写端加了常驻 token，读端没动，病根还在。
// 现在读端优先用常驻 token（只读不撤），拿不到才临时注册一次。
static int cfg_mask_read(void) {
    uint64_t st = 0;
    int tok = cfg_token();
    if (tok) {
        if (notify_get_state(tok, &st) == NOTIFY_STATUS_OK && st >= 1 && st <= 64)
            return (int)st - 1;
        return -1;
    }
    int token = 0;
    if (notify_register_check(kCfgNotify, &token) == NOTIFY_STATUS_OK) {
        int got = (notify_get_state(token, &st) == NOTIFY_STATUS_OK);
        notify_cancel(token);           // 兜底路径才撤，且此时本进程没有常驻 token
        if (got && st >= 1 && st <= 64) return (int)st - 1;
    }
    return -1;
}

// 读一个键；-1 = 读不到（cfprefsd 与磁盘文件都没有）。
// InCallService 在沙盒里可能根本读不到这个域，所以调用方必须能区分
// 「用户没设置」和「我读不到」—— 两者的处理完全相反。
static int cfg_lookup(const char *key) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    if (!k) return -1;
    CFPropertyListRef v = CFPreferencesCopyAppValue(k, CFSTR("com.123bnb.ptsilentcall"));
    CFRelease(k);
    if (!v) {
        // cfprefsd 里没有 -> 退回旧版写过的 plist 文件；还没有就是读不到
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                           @"/var/mobile/Library/Preferences/com.123bnb.ptsilentcall.plist"];
        id x = d ? d[[NSString stringWithUTF8String:key]] : nil;
        return x ? [x intValue] : -1;
    }
    int r = -1;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        r = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int t = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &t)) r = t;
    }
    CFRelease(v);
    return r;
}

static int cfg_int(const char *key, int def) {
    int r = cfg_lookup(key);
    return r < 0 ? def : r;
}

// 专注状态：0=非专注 1=专注中 2=未知。
// SpringBoard 是状态源头（被动镜像 DND 推送）；InCallService 没有 DND 访问权，
// 只能读 SB 发布出来的镜像。两个进程读法不同，统一到下面这一个入口。
static int gFocusPub = 2;      // SB 已发布过的值，去重用
static int gFocusActive = 0, gFocusSuppress = 0, gFocusEver = 0;

// SB：直接读内存镜像 —— 门控和日志里的 FOCUS state 必须是同一个变量。
// 0.4.2 的错误是 SB 自己也去读跨进程通道，读到的是上一次发布留下的残值：
// 241.30 内存已是「专注中」，260.21 门控却判 focus=0（该收的岛不收）；
// 到 343 内存早已是「非专注」，门控反而放行（不该收的岛收了）。所以专注
// 模式在真机上看完全是随机反的。
// ICS：先读 Darwin 通知（哨兵编码：1/2/3 = 非专注/专注/未知，0 = 从未发布），
// 读不到再退回 prefs。
static int focus_bridge(void) {
    uint64_t st = 0;
    // 同 cfg_mask_read：优先常驻 token，避免把最后一个引用 cancel 掉。
    int tok = focus_token();
    if (tok && notify_get_state(tok, &st) == NOTIFY_STATUS_OK && st >= 1 && st <= 3)
        return (int)st - 1;
    if (!tok) {
        int token = 0;
        if (notify_register_check(kFocusNotify, &token) == NOTIFY_STATUS_OK) {
            int got = (notify_get_state(token, &st) == NOTIFY_STATUS_OK);
            notify_cancel(token);
            if (got && st >= 1 && st <= 3) return (int)st - 1;
        }
    }
    int p = cfg_int("focusState", -1);
    return (p >= 0 && p <= 2) ? p : 2;
}

static int focus_read(void) {
    if (gIsSB) return gFocusEver ? ((gFocusActive || gFocusSuppress) ? 1 : 0) : 2;
    return focus_bridge();
}

// 取三项判定值。返回 NO = 连开关都读不到，本通一律不动作。
// SB 读 prefs（它读得到），顺手把位图发布给 ICS；ICS 先读通知位图，再读
// 容器文件，两条都拿不到才退回 prefs（沙盒里多半读不到），仍读不到就不动
// —— 总开关必须能真正关掉静音，宁可这一通不静音，也不能误静音。

static BOOL gate_cfg(const char *feat, int *master, int *own, int *focusReq) {
    if (gIsSB) {
        CFPreferencesAppSynchronize(CFSTR("com.123bnb.ptsilentcall"));
        *master   = cfg_int("on", 1);
        *focusReq = cfg_int("focus", 0);
        *own      = cfg_int(feat, 1);
        int sim    = cfg_int("simMode", 0);
        int m = ((*master & 1) << PT_BIT_ON) |
                ((cfg_int("silent", 1) & 1) << PT_BIT_SILENT) |
                ((cfg_int("island", 1) & 1) << PT_BIT_ISLAND) |
                ((*focusReq & 1) << PT_BIT_FOCUS) |
                (((sim == 1) ? 1 : 0) << PT_BIT_SIM);    // bit4 = 线路过滤
        cfg_publish(m);
        return YES;
    }

    int mask = cfg_mask_read();
    if (mask < 0) mask = cfg_file_read();
    if (mask >= 0) {
        *master   = mask & 1;
        *own      = (mask >> (feat[0] == 's' ? 1 : 2)) & 1;
        *focusReq = (mask >> 3) & 1;
        return YES;
    }

    CFPreferencesAppSynchronize(CFSTR("com.123bnb.ptsilentcall"));
    int a = cfg_lookup("on"), b = cfg_lookup(feat), c = cfg_lookup("focus");
    if (a < 0 || b < 0) return NO;
    *master = a; *own = b; *focusReq = (c < 0) ? 0 : c;
    return YES;
}

// 返回 YES 表示本通可以动作；NO 时把四项判定值一起打出来，现场可判。
static BOOL gate(const char *feat) {
    if (flag_exists("PTSilentCall.off")) return NO;      // 紧急开关，纯 syscall
    int master = 1, own = 1, focusReq = 0;
    if (!gate_cfg(feat, &master, &own, &focusReq)) {
        
        return NO;
    }
    int fs = 2;
    if (focusReq) fs = focus_read();

    BOOL ok = master && own && (!focusReq || fs == 1);
    if (!ok) {
        
    }
    return ok;
}

// ======================= 专注镜像（只在 SpringBoard） =======================
// 0.3.33 验证过的被动镜像：不主动 query DNDStateService（SpringBoard 里没注册
// client，查出来恒为 -1，正是 0.3.28「只有关掉专注开关才生效」的根因），只挂
// SpringBoard 自己那套 DND 推送 + DNDState 的两个 getter，系统一查就顺手记下。
static IMP gImpDndUpdate = NULL, gImpDndActive = NULL, gImpDndSuppress = NULL;

static void focus_publish(void) {
    int v = gFocusEver ? ((gFocusActive || gFocusSuppress) ? 1 : 0) : 2;
    if (v == gFocusPub) return;
    gFocusPub = v;
    int nok = 0;
    // 哨兵编码：1/2/3 才是有效状态，0 表示这个名从未被发布过。
    // 直接用 0 当「非专注」会把「没发布」伪装成「非专注」（0.4.2 的 CFG fs=0）。
    // token 常驻不 cancel：一 cancel，notifyd 连 name 带 state 一起回收。
    nok = (notify_set_state(focus_token(), (uint64_t)(v + 1)) == NOTIFY_STATUS_OK);
    if (nok) notify_post(kFocusNotify);
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &v);
    if (n) {
        CFPreferencesSetAppValue(CFSTR("focusState"), n, CFSTR("com.123bnb.ptsilentcall"));
        CFRelease(n);
    }
    CFPreferencesAppSynchronize(CFSTR("com.123bnb.ptsilentcall"));
}

static void focus_take(id state) {
    if (!state) return;
    @try {
        if ([state respondsToSelector:sel_registerName("isActive")]) {
            gFocusActive = MSGB(state, "isActive") ? 1 : 0;
            gFocusEver = 1;
        }
        if ([state respondsToSelector:sel_registerName("willSuppressInterruptions")]) {
            gFocusSuppress = MSGB(state, "willSuppressInterruptions") ? 1 : 0;
            gFocusEver = 1;
        }
        focus_publish();
    } @catch (...) {}
}

static void h_dndUpdate(id self, SEL _cmd, id service, id state) {
    if (gImpDndUpdate) ((void (*)(id, SEL, id, id))gImpDndUpdate)(self, _cmd, service, state);
    focus_take(state);
}
static BOOL h_dndIsActive(id self, SEL _cmd) {
    BOOL v = gImpDndActive ? ((BOOL (*)(id, SEL))gImpDndActive)(self, _cmd) : NO;
    gFocusActive = v ? 1 : 0; gFocusEver = 1; focus_publish();
    return v;
}
static BOOL h_dndSuppress(id self, SEL _cmd) {
    BOOL v = gImpDndSuppress ? ((BOOL (*)(id, SEL))gImpDndSuppress)(self, _cmd) : NO;
    gFocusSuppress = v ? 1 : 0; gFocusEver = 1; focus_publish();
    return v;
}

// DND 的类可能比 SA 更晚加载，单独一条重试链，不占用主 hook 的 30 次配额。
static int gFocusTry = 0;
static void focus_install(void *ctx) {
    (void)ctx;
    gFocusTry++;
    Class cSvc = objc_lookUpClass("DNDNotificationsService");
    Class cSt  = objc_lookUpClass("DNDState");
    if (cSvc && !gImpDndUpdate)
        HK(cSvc, "stateService:didReceiveDoNotDisturbStateUpdate:", (IMP)h_dndUpdate, &gImpDndUpdate);
    if (cSt && !gImpDndActive)
        HK(cSt, "isActive", (IMP)h_dndIsActive, &gImpDndActive);
    if (cSt && !gImpDndSuppress)
        HK(cSt, "willSuppressInterruptions", (IMP)h_dndSuppress, &gImpDndSuppress);
    if (gImpDndActive && gImpDndSuppress) { focus_publish(); return; }
    if (gFocusTry >= 40) {
        
        return;
    }
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, focus_install);
}

// ============================ 静音 ============================
// 本体只有一句：-[TUCall suppressRingtone]。0.3.16 真机 4/4「响铃和震动都关了」，
// 0.3.32 逐字回退复核过：suppressRingtoneForIncomingCall、setRingerMuted、
// TUCallSoundPlayer 四入口、_updateRingerState 全部无效，最后那个还留过
// 「用完永久静音」的副作用。只有这一句是对的。
//
// 执行进程必须是 InCallService：SpringBoard 里的 TUCall 不是真正播铃的那个
// 对象，在桌面侧调用是空转 —— 0.3.32 日志 4 条成功全在 [来电] 侧，[桌面] 零条。
// 所以本文件在 ICS 里只干这一件事，SB 侧只取号收岛。
//
// 两边判定的 on 布尔不靠各读各的 plist：ICS 在沙盒里读不到（0.8.9 实证），
// 走的是 SB 发布的通知位图 / 容器文件那两条通道。0.3.29 的教训是 ICS 重跑
// 「专注 + 号码」三关会全灭，所以现在 ICS 只认一条已经算好的结论。

// 对象优先用 statusChangedForCall: 的参数 —— 它就是要静音的那一通，一步到位。
// 参数为空时（首通偶发信号早于参数落地）走下面的多级回退。

// 0.4.5 的真机教训：suppressRingtone 压的不只是「这一通」。
// 关掉静音开关后，ICS 里的新来电照样没声没震，一直要卸载插件 + 注销才恢复。
// 也就是说「不再调用 suppressRingtone」并不等于「把铃声放开」—— 压下去的状态
// 留在进程里，得显式写回去。所以 0.4.6 起每通都双向写一次：
//   该静音 -> suppressRingtone（YES）
//   该响   -> 找到反向 setter，显式置 NO
// 反向 setter 的准确名字不能靠猜，先探测；猜不中就把 TUCall 上所有带
// uppress / ingtone 的方法名打到日志，下一次按真名改，不再盲试。
static SEL gSilClear = NULL;
static int gSilClearState = 0;   // 0=未探测 1=有 2=没有

static SEL sil_clear_sel(void) {
    if (gSilClearState) return gSilClear;
    Class c = objc_getClass("TUCall");
    // 类还没加载时不能记降级：启动 0.31s 那次探测若抢在 CallKit 前面，
    // 旧代码会把 gSilClearState 永久置 2，本次进程内再也拿不到反向 setter。
    if (!c) return NULL;
    gSilClearState = 2;
    static const char *cands[] = {
        "setSuppressRingtone:", "setShouldSuppressRingtone:",
        "setRingtoneSuppressed:", "_setShouldSuppressRingtone:", NULL
    };
    for (int i = 0; cands[i]; i++) {
        SEL s = sel_registerName(cands[i]);
        if (class_respondsToSelector(c, s)) { gSilClear = s; gSilClearState = 1; break; }
    }
    if (gSilClearState == 1) {
        
    } else {
        unsigned n = 0;
        Method *ms = class_copyMethodList(c, &n);
        int hit = 0;
        for (unsigned i = 0; i < n && hit < 12; i++) {
            const char *nm = sel_getName(method_getName(ms[i]));
            if (strstr(nm, "uppress") || strstr(nm, "ingtone")) {  hit++; }
        }
        free(ms);
        
    }
    return gSilClear;
}

// ==== 铃声状态的唯一真相：自己记账 ====
// shouldSuppressRingtone 不能当判据，两版实测已经把它证死了：
//   0.4.7 第 1 通：它返回 1，电话照样响 —— 假阳性。
//   0.4.8 第 4 通：它返回 0，电话却静着 —— 假阴性。
// 原因是这个属性只是「写接口的副产物」：suppressRingtone 是边沿触发，
// 状态位已经是 1 时再调是空转；反向 setter 同理，0->0 也空转。
// 它描述的是「系统记的账」，铃声播放器信的是另一份。
//
// 真正决定响不响的，是「这个进程的铃声播放器有没有被压住」。这是进程级的，
// 不随通话对象走 —— 0.4.5 卸载重装才恢复，正是因为它留在进程里。
// 所以真相只能自己记：gSilPressed。
static int gSilPressed = 0;      // 1=我们压过且尚未撤销
static id  gSilCall = nil;       // 压的是哪一通，同一通不重复压
static id sil_any_call(void);    // 前置声明：多级回退取当前来电
static BOOL line_allow(id call, const char *tag);   // 0.8.0 前置：线路过滤

static void sil_do(id hint, const char *via) {
    // 0.8.0：call 先取。线路判定需要这一通的身份，不能等 gate 判完再找。
    id call = hint ? hint : sil_any_call();
    if (!call) {
        
        return;
    }
    // 线路过滤放在开关之后：未开过滤时 line_allow 直接返回 YES，行为与 0.7.3
    // 逐行一致。非选中线路 → want=NO，顺着下面的撤销分支把上一通压住的铃声
    // 平掉（不会静音，也不会把正在响的掐一下）。
    BOOL want = gate("silent") && line_allow(call, "sil");
    if (MSGB(call, "isOutgoing")) return;        // 去电不静音
    if (!MSGB(call, "isIncoming")) return;       // 只认来电

    SEL clr = sil_clear_sel();
    int before = gSilPressed;
    int sup = (int)MSGB(call, "shouldSuppressRingtone");

    if (want) {
        // 同一通、已压、状态位也还在 -> 真压着，不重复（status 与 pvc 会各来一次）。
        // 状态位被系统重置回 0 时必须重压：日志里 sup 自己弹回 0 的情况很常见，
        // 只信 gSilPressed 会让铃声在中途悄悄响起来。
        if (gSilPressed && call == gSilCall && sup) return;
        // 状态位是 1 时先清成 0，保证 suppressRingtone 走的是 0->1 的边沿。
        if (clr && sup) ((void (*)(id, SEL, BOOL))objc_msgSend)(call, clr, NO);
        MSGV(call, "suppressRingtone");
        gSilPressed = 1;
        gSilCall = call;
        
        return;
    }

    // 该响：只有「确实压过」才需要撤销。没压过还去写，会把正在响的铃声掐一下。
    if (!gSilPressed) {
        
        return;
    }
    if (clr) {
        // 强制造出 1->0 的边沿：状态位是 0 时 setter 空转，先压回 1。
        // 这一句就是 0.4.8 第 4 通静音的解 —— 旧代码看到 sup=0 就
        // 「本来就该响」直接 return，可播放器明明还被上一通压着。
        if (!sup) MSGV(call, "suppressRingtone");
        ((void (*)(id, SEL, BOOL))objc_msgSend)(call, clr, NO);
        gSilPressed = 0;
        gSilCall = nil;
        
    } else {
        gSilPressed = 0;    // 没有反向 setter 也得把账平掉，否则以后不再压
        gSilCall = nil;
        
    }
}

// 取当前来电，多级回退。收岛之后 incomingCall 会变空，所以留了 currentCall
// 和 calls.lastObject 两个后手；pvc 入口在接听后也会走一次，靠这个兜住。
static id sil_any_call(void) {
    Class cc = objc_getClass("TUCallCenter");
    if (!cc) return nil;
    id center = MSG0((id)cc, "sharedInstance");
    if (!center) return nil;
    id c = MSG0(center, "incomingCall");     // 响铃阶段的准对象
    if (c) return c;
    c = MSG0(center, "currentCall");         // 收岛后 incomingCall 可能已空
    if (c) return c;
    id arr = MSG0(center, "calls");
    if ([arr isKindOfClass:[NSArray class]] && [arr count]) return [arr lastObject];
    return nil;
}

// ===================== 本通身份：主副号 + 来电者 + 号码 =====================
// 唯一入口：TUCallNotificationManager -statusChangedForCall: 的参数 call。
// 唯一时刻：响铃那一刻。
// 唯一来源：localSenderIdentity.localizedName（线路名）/ displayName（来电者）/
//           handle.value（号码）/ localSenderIdentityUUID（判定）。
// 不查 TUCallCenter（响铃瞬间它的 calls 是空的，1.4~2.0 全栽在这）、不轮询、
// 不试第二来源。读到立刻拷成纯 C 字节，绝不留 NSString 跨 runloop
// （0.3.18 的崩溃链就是这么来的）。
static char gPhone[64] = {0};    // 号码，原样保留系统给的格式
static char gName[64]  = {0};    // 通讯录姓名（0.9.4）：系统给的 displayName，没有就是空
static char gLine[32]  = {0};    // 线名：用户在设置里定的「主号 / 副号」
static char gIdentUUID[64] = {0};// 本通线路 UUID（0.8.0：判定主键，不是显示用）
static int  gIdentVer  = 0;      // 每采到一次新内容 +1，HUD 据此补刷新


// 只允许在主线程调用：gPhone / gName / gLine / gIdentUUID / gIdentVer 的唯一写入口。
static void ident_store(const char *ph, const char *nm, const char *ln, const char *uu) {
    BOOL ch = NO;
    if (strcmp(ph, gPhone)) { snprintf(gPhone, sizeof(gPhone), "%s", ph); ch = YES; }
    if (strcmp(nm, gName))  { snprintf(gName,  sizeof(gName),  "%s", nm); ch = YES; }
    if (strcmp(ln, gLine))  { snprintf(gLine,  sizeof(gLine),  "%s", ln); ch = YES; }
    if (uu && uu[0] && strcmp(uu, gIdentUUID)) {
        snprintf(gIdentUUID, sizeof(gIdentUUID), "%s", uu);
        ch = YES;
    }
    if (ch) {
        gIdentVer++;
        
    }
}

static void ident_take(id call) {
    @try {
        if (!call) return;
        if (MSGI(call, "isIncoming") != 1) return;   // 只认来电，去电不采

        char ph[64] = {0}, who[64] = {0}, ln[32] = {0};

        // 0.9.4：来电者显示名。系统在把来电交给 CallKit 之前就已经查过通讯录，
        // displayName 就是它查完的结果 —— 有联系人是姓名，没有就是号码。
        // 只读这个现成属性：不引 Contacts 框架、不申请通讯录权限、不额外 IO。
        // 读不到就留空，由 hud_text 退回号码。
        id dn = MSG0(call, "displayName");
        if ([dn isKindOfClass:[NSString class]] && [dn length]) {
            const char *s = [dn UTF8String];
            if (s) snprintf(who, sizeof(who), "%s", s);
        }

        id si = MSG0(call, "localSenderIdentity");
        id nm = MSG0(si, "localizedName");
        if ([nm isKindOfClass:[NSString class]] && [nm length]) {
            const char *s = [nm UTF8String];
            if (s) snprintf(ln, sizeof(ln), "%s", s);
        }

        id hd = MSG0(call, "handle");
        id vl = MSG0(hd, "value");
        if ([vl isKindOfClass:[NSString class]] && [vl length]) {
            const char *s = [vl UTF8String];
            if (s) snprintf(ph, sizeof(ph), "%s", s);
        }

        // 0.8.0：本通线路 UUID —— 线路过滤的判定主键。名称只是显示，
        // 用户随时能在系统里把「主号/副号」改掉，绝不能拿它当判据。
        // 顺序：localSenderIdentityUUID（iOS16 实锤有）→ localSenderIdentity.UUID。
        char uu[64] = {0};
        {
            id u = MSG0(call, "localSenderIdentityUUID");
            if (!u) u = MSG0(MSG0(call, "localSenderIdentity"), "UUID");
            id us = MSG0(u, "UUIDString");
            if ([us isKindOfClass:[NSString class]]) {
                const char *s = [us UTF8String];
                if (s) snprintf(uu, sizeof(uu), "%s", s);
            }
        }

        // 0.7.3：statusChangedForCall: 走的是 CallKit 的内部队列，不在主线程；
        // 而 hud_tick（CADisplayLink）在主线程读这几个变量。原来两边直接读写
        // 同一块 C 缓冲，snprintf 不是原子的 —— 最坏情况 HUD 显示到半截号码。
        // 0.8.0：改成把值拷进 struct，block 只捕获 struct（按值拷贝）。
        // 原因同上：本 tweak 是 MRC，block 捕获 NSString 会走 retain/release，
        // 一旦对象已经进了 autoreleasepool 的回收窗口，就是 SIGBUS。
        pt_ident_box box;
        memset(&box, 0, sizeof(box));
        snprintf(box.ph, sizeof(box.ph), "%s", ph);
        snprintf(box.nm, sizeof(box.nm), "%s", who);
        snprintf(box.ln, sizeof(box.ln), "%s", ln);
        snprintf(box.uu, sizeof(box.uu), "%s", uu);
        dispatch_async(dispatch_get_main_queue(), ^{
            ident_store(box.ph, box.nm, box.ln, box.uu);
        });
    } @catch (NSException *ex) {
        
    }
}

// 「线路 · 来电者」：来电者优先用通讯录姓名，没有姓名退回号码，
// 号码也读不到才写「来电」；线路名读不到就只写来电者。
static void hud_text(char *out, size_t cap) {
    const char *ln  = gLine[0]  ? gLine  : "";
    const char *who = gName[0]  ? gName  : (gPhone[0] ? gPhone : "来电");
    if (ln[0]) snprintf(out, cap, "%s · %s", ln, who);
    else       snprintf(out, cap, "%s", who);
}

// 收岛动作之前打一次已采到的身份，作为日志判据。
static void ident_log(void) {
    
}

// ===================== 生效线路过滤（0.8.0） =====================
// 需求：只对「指定那一张 SIM 卡」的来电动作，另一张卡完全走系统原生。
//
// 判据只有一个：TUCall.localSenderIdentityUUID。
//   · localizedName（主号 / 副号）是用户能在系统里随手改的标签，不能当判据；
//   · 槽位号也不等于系统内部顺序，同样不能当判据；
//   · 0.3.34 的真机数据已证明两张卡的 UUID 稳定、互不相同（…0001 / …0002）。
//
// 甲出口：开了过滤却读不到本通 UUID → 本通不动作，绝不冒充「匹配」。
// 关掉过滤（simMode=0，默认）→ 完全不判，行为与 0.7.3 逐行一致。
//
// 配置怎么跨进程：ICS 在沙盒里读不到本域 prefs（0.8.9 日志 CFG on=-1 实证）。
// 0.9.0 收口成一条路：SB 把整份配置（mask + simMode + simUUID）写进 ICS 容器里的
// ptsilentcall.cfg，ICS 读 $HOME 那一份；notify 只负责「变了，快去写」。

static void line_prefs_uuid(char *out, size_t cap) {
    out[0] = 0;
    CFStringRef k = CFStringCreateWithCString(NULL, "simUUID", kCFStringEncodingUTF8);
    if (!k) return;
    CFPropertyListRef v = CFPreferencesCopyAppValue(k, CFSTR("com.123bnb.ptsilentcall"));
    CFRelease(k);
    if (!v) return;
    if (CFGetTypeID(v) == CFStringGetTypeID())
        CFStringGetCString((CFStringRef)v, out, (CFIndex)cap, kCFStringEncodingUTF8);
    CFRelease(v);
}





// 本通线路 UUID。永远优先从「这一通」的 call 上现取 —— gIdentUUID 是
// statusChangedForCall: 采到的那一份，正常情况下就是本通，但它有清理时机
// 的问题（上一通没收岛时不一定会被清），所以只当 call 拿不到时的兜底。
static void line_uuid_of(id call, char *out, size_t cap) {
    out[0] = 0;
    if (!call) {
        if (gIdentUUID[0]) snprintf(out, cap, "%s", gIdentUUID);
        return;
    }
    @try {
        id u = MSG0(call, "localSenderIdentityUUID");
        if (!u) u = MSG0(MSG0(call, "localSenderIdentity"), "UUID");
        id s = MSG0(u, "UUIDString");
        if ([s isKindOfClass:[NSString class]]) {
            const char *c = [s UTF8String];
            if (c) snprintf(out, cap, "%s", c);
        }
    } @catch (...) {}
    if (!out[0] && gIdentUUID[0]) snprintf(out, cap, "%s", gIdentUUID);
}



// ===================== 静态线路枚举 =====================
// 历史（0.8.2 实机日志，当时两条路都失败）：
//     LINE scan via=TUSenderIdentityClient arr=nil       ← 连 err 都没有
//     LINE scan slot=0..3 present=0                      ← CTXPC 被 present 挡住
// 教训：present（SIM 可用状态）的 XPC 查询在 SpringBoard 里恒 NO，拿它当门，
// 等于把唯一有数据的来源挡在门外。TUSenderIdentityClient 始终拿不到数组，
// 这条备用路 0.8.6 已整段删除，不要再加回来。
//
// 判据见下面 ptLineScanCT 上方的两条。名字和号码只用于显示与辨认，
// 不参与线路匹配 —— 匹配永远比 UUID。

typedef struct {
    int  n;
    char via[40];
    char uuid[4][64];
    char name[4][32];
    char ph[4][64];
} ptLineScan;

// 把一个私有对象转成可打印字符串：NSUUID / NSString / NSNumber /
// CTPhoneNumber(-digits) / 其他(-description)。只在该对象的 pool 内调用。
static void ptStrOf(id o, char *out, size_t cap) {
    out[0] = 0;
    if (!o || o == [NSNull null]) return;
    @try {
        if ([o isKindOfClass:[NSUUID class]]) {
            id s = [(NSUUID *)o UUIDString];
            if ([s isKindOfClass:[NSString class]]) {
                const char *c = [s UTF8String];
                if (c) snprintf(out, cap, "%s", c);
            }
            return;
        }
        if ([o isKindOfClass:[NSString class]]) {
            const char *c = [(NSString *)o UTF8String];
            if (c) snprintf(out, cap, "%s", c);
            return;
        }
        if ([o isKindOfClass:[NSNumber class]]) {
            snprintf(out, cap, "%s", [[(NSNumber *)o stringValue] UTF8String]);
            return;
        }
        id s = MSG0(o, "digits");           // CTPhoneNumber
        if (![s isKindOfClass:[NSString class]]) s = MSG0(o, "description");
        if ([s isKindOfClass:[NSString class]]) {
            const char *c = [s UTF8String];
            if (c) snprintf(out, cap, "%s", c);
        }
    } @catch (...) {}
}

// 读私有对象的字段：CTSimLabel._text / CTPhoneNumberInfo._number 没有公开 getter，
// 只能走 KVC（它会自动找到 _text / _number 这两个 ivar）。
static void ptKVC(id o, const char *k, char *out, size_t cap) {
    out[0] = 0;
    if (!o) return;
    @try {
        id v = [o valueForKey:[NSString stringWithUTF8String:k]];
        ptStrOf(v, out, cap);
    } @catch (...) {}
}

static int ptLineAdd(ptLineScan *o, const char *uu, const char *nm, const char *ph) {
    if (!o || !uu || !uu[0]) return 0;
    if (!strcmp(uu, "00000000-0000-0000-0000-000000000000")) return 0;   // 全零 = 空槽
    // 0.8.9：UUID 有值、但名字和号码都取不到的槽，是系统留下的无效订阅记录
    // （实体卡已不在，CTXPC 仍给一个上下文）。它永远等不到来电，列出来只会
    // 让人选中一张死卡 —— 直接不收。
    if ((!nm || !nm[0]) && (!ph || !ph[0])) {
        
        return 0;
    }
    if (o->n >= 4) return 0;
    snprintf(o->uuid[o->n], sizeof(o->uuid[0]), "%s", uu);
    snprintf(o->name[o->n], sizeof(o->name[0]), "%s", (nm && nm[0]) ? nm : "线路");
    snprintf(o->ph[o->n],   sizeof(o->ph[0]),   "%s", (ph && ph[0]) ? ph : "");
    o->n++;
    return 1;
}

// ---- 静态枚举（0.8.9）：两条判据 ----
//   ① uuid 非全零                    —— 全零是空槽
//   ② 名字和号码不同时为空            —— 两者皆空是删卡 / eSIM 之后的残留槽，
//                                       实体卡已不在，永远等不到来电
// 实测（iPhone 15,3 / iOS 16.4.1）：
//   slot=0 全零（空槽）
//   slot=1 …0001 主号 +8613480930950
//   slot=2 …0002 副号 +8618923414231
//   slot=3 …0003 无名无号（残留）—— 0.8.9 起丢弃
// present、labelID、providers 白名单在 SpringBoard 里全部不可靠（实测 present 恒 0、
// labelID 恒 -999、被禁用的卡仍留在 providers 名单里），一律不进判据。
// 名字和号码 CTXPC 的 -label / -phoneNumber 恒空，只有 CoreTelephonyClient 给得了。
static void ptLineScanCT(ptLineScan *o) {
    Class cCtx = objc_lookUpClass("CTXPCServiceSubscriptionContext");
    if (!cCtx) {  return; }
    SEL sSlot = sel_registerName("contextWithSlot:");
    if (![(id)cCtx respondsToSelector:sSlot]) {  return; }

    static id  sCli   = nil;
    static int sTried = 0;
    if (!sTried) {
        sTried = 1;
        Class cCli = objc_lookUpClass("CoreTelephonyClient");
        if (cCli) {
            id c = ((id (*)(id, SEL))objc_msgSend)((id)cCli, sel_registerName("alloc"));
            if (c) c = ((id (*)(id, SEL, dispatch_queue_t))objc_msgSend)(
                c, sel_registerName("initWithQueue:"),
                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            sCli = c;
        }
        
    }

    for (long long slot = 0; slot < 4; slot++) {
        @autoreleasepool {
            @try {
                id ctx = ((id (*)(id, SEL, long long))objc_msgSend)((id)cCtx, sSlot, slot);
                char uu[64] = {0};
                ptStrOf(MSG0(ctx, "uuid"), uu, sizeof(uu));
                if (!uu[0] || !strcmp(uu, "00000000-0000-0000-0000-000000000000")) {
                    
                    continue;
                }

                char lb[40] = {0}, ph[64] = {0};
                if (sCli) {
                    id lab = ((id (*)(id, SEL, id, id *))objc_msgSend)(
                        sCli, sel_registerName("getSimLabel:error:"), ctx, NULL);
                    ptKVC(lab, "text", lb, sizeof(lb));
                    id num = ((id (*)(id, SEL, id, id *))objc_msgSend)(
                        sCli, sel_registerName("getPhoneNumber:error:"), ctx, NULL);
                    ptKVC(num, "number", ph, sizeof(ph));
                }

                ptLineAdd(o, uu, lb, ph);
            } @catch (NSException *ex) {
            }
        }
    }
    if (o->n) snprintf(o->via, sizeof(o->via), "%s", "CTXPC");
    
}



static void ptLineScanBG(ptLineScan *o) {
    memset(o, 0, sizeof(*o));
    snprintf(o->via, sizeof(o->via), "%s", "none");
    @autoreleasepool { ptLineScanCT(o); }
}

// 扫卡结果直接存 prefs（"uuid\t标签\t号码"），设置页只读这一个数组。
// 扫到 0 张时不清空旧列表 —— 换卡瞬间或系统繁忙，设置页不该变白。
static void line_save(const ptLineScan *o) {
    if (!gIsSB || !o || o->n <= 0) return;
    CFMutableArrayRef arr = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    if (!arr) return;
    for (int i = 0; i < o->n; i++) {
        // 必须显式按 UTF-8 建串。CFString 的 "%s" 走系统编码（iOS = MacRoman），
        // 中文标签会被逐字节错解成「‰∏ªÂè∑」这种乱码；号码是 ASCII 才侥幸正常。
        char buf[192];
        snprintf(buf, sizeof(buf), "%s" PT_LINE_SEP "%s" PT_LINE_SEP "%s",
                 o->uuid[i], o->name[i], o->ph[i]);   // 分隔符与设置页共用 PTShared.h
        CFStringRef e = CFStringCreateWithBytes(NULL, (const UInt8 *)buf,
                                                (CFIndex)strlen(buf),
                                                kCFStringEncodingUTF8, false);
        if (e) { CFArrayAppendValue(arr, e); CFRelease(e); }
    }
    CFPreferencesSetAppValue(CFSTR("lines"), arr, CFSTR("com.123bnb.ptsilentcall"));
    CFPreferencesAppSynchronize(CFSTR("com.123bnb.ptsilentcall"));
    CFRelease(arr);
}

static void line_scan_apply(const ptLineScan *o) {
    line_save(o);
    
}

static int gScanBusy = 0;

// 可以被来电/设置页随时再触发：扫描只读，多次调用无副作用。
static void line_scan_static(void) {
    if (!gIsSB) return;
    if (gScanBusy) {  return; }
    gScanBusy = 1;
    
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        ptLineScan res;
        ptLineScanBG(&res);
        dispatch_async(dispatch_get_main_queue(), ^{
            line_scan_apply(&res);
            gScanBusy = 0;
        });
    });
}

// 返回 YES = 本通可以动作。
// 三态：读不到配置 → 不动手；明确关闭 → 不过滤；开启 → 比对 UUID。
// 「读不到」必须和「关闭」分开：把它当成 0 会让所有来电都被静音。
// 判定只做一次字符串比较（ICS 那次多读一个不到 100 字节的小文件），不调 CoreTelephony。
static BOOL line_allow(id call, const char *tag) {
    int sim = 0;
    char t[64] = {0};

    if (gIsSB) {
        CFPreferencesAppSynchronize(CFSTR("com.123bnb.ptsilentcall"));
        sim = cfg_lookup("simMode");
        if (sim < 0) {  return NO; }
        if (sim & 1) line_prefs_uuid(t, sizeof(t));
    } else {
        // ICS 在沙盒里读不到 prefs（0.8.9 日志 CFG on=-1 实证）。
        // 0.9.0 起改读 SB 写进自己容器的那份配置 —— simMode 和 simUUID 都在里面，
        // 与 SB 用的是同一份数据，两边判定不再各走一套。
        int m = cfg_file_read_ex(&sim, t, sizeof(t));
        if (m < 0) {  return NO; }
    }

    if (!(sim & 1)) return YES;                 // 明确不过滤

    if (!t[0]) {  return NO; }

    char u[64] = {0};
    line_uuid_of(call, u, sizeof(u));
    if (!u[0]) {  return NO; }

    BOOL ok = !strcmp(u, t);
    
    return ok;
}

// ============================ 收岛状态 ============================
static id  gElem  = nil;     // 本通的 SBSystemApertureSceneElement，retain 持有
static unsigned gElemGen = 0;   // 代际号：每换一次元素 +1
static unsigned gStageGen = 0;  // 本轮收岛启动时的代际号，用于中途换人检测
static int gStage = 0;       // 0=待命 1=已清来源 2=已压 alerting 3=本通完成

static IMP gImpJindoAct = NULL;
static IMP gImpLayout = NULL, gImpSetAlerting = NULL, gImpUpdateAlert = NULL;

static void al_step(void *ctx);

// —— 元素句柄 ——
// 0.7.3：原来 gElem 是裸指针。收岛链在 0.03s / 0.15s 后才回来看这个元素，
// 如果这期间用户接听或挂断，系统会销毁元素，而我们手里的指针还指着那块内存，
// iv_q(e, "_layoutMode") 就是野指针解引用 —— SpringBoard 直接崩。
// 所以收岛期间自己持一份引用，并把「换人」用代际号标出来：
// al_step 每 tick 校验代际，对不上就立刻收手，绝不去碰别人的元素。
static void al_hold(id e) {
    if (e == gElem) return;
    if (gElem) { [gElem release]; gElem = nil; }
    gElem = e ? [e retain] : nil;
    gElemGen++;
}
static void al_drop(void) {
    if (gElem) { [gElem release]; gElem = nil; }
    gElemGen++;
}

static ptrdiff_t gOffJindo = -2;   // -2=未查 -1=没有这个 ivar 其它=偏移
static void init_offsets(Class c) {
    if (gOffJindo != -2 || !c) return;
    Ivar v = class_getInstanceVariable(c, "_jindoElement");
    gOffJindo = v ? ivar_getOffset(v) : -1;
}

// ============================ HUD ============================
// 号码行挂在容器的父视图上（兄弟关系），避开容器 bounds 动画对子视图坐标的干扰。
// 垫片是 CAShapeLayer，插到胶囊图层下面：被胶囊盖住的部分自动不可见，胶囊底边
// 两个圆角之外的空白正好被它填平，合起来就是一条连续变高的胶囊 —— 不用去贴合
// 任何圆弧，也就没有「圆角对不上」这个类别的问题。
static id            gHud      = nil;   // SBSystemApertureContainerView（retain）
static UILabel      *gHudLabel = nil;
static CAShapeLayer *gHudPad   = nil;
static int  gHudOn    = 0;
static int  gHudGone  = 0;              // 还没上屏时等了多少帧
static int  gHudSeen  = 0;              // 是否已上过屏
static int  gHudVer   = -1;             // 上次写进 label 的 gIdentVer
static int  gHudRetry = 0;              // sceneView 未就绪的重试计数
static double gPadL = -1e9, gPadR = -1e9, gPadT = -1e9, gPadB = -1e9;  // 上一帧垫片几何

// 显影门控：收岛动画期间整块不可见，容器停稳后才开始长。
static double gHudPrevW = -1.0;
static int    gHudStill = 0;            // 连续多少帧宽度几乎没变
static int    gHudRevOn = 0;            // 0=收岛动画中 1=开始从岛底边长出来
static double gHudRevT0 = 0;            // 开始长出的时刻（CFAbsoluteTime）

static id hud_find_container(id start) {
    id cur = start;
    for (int i = 0; i < 10 && cur; i++) {
        if (strcmp(class_getName(object_getClass(cur)),
                   "SBSystemApertureContainerView") == 0) return cur;
        cur = MSG0(cur, "superview");
    }
    return nil;
}

static void hud_teardown(const char *why) {
    @try {
        [gHudLabel removeFromSuperview];
        [gHudLabel release];
        gHudLabel = nil;
        // 垫片与胶囊同一帧撤：先脱离图层树，再放掉我们 alloc 的那一份
        [gHudPad removeFromSuperlayer];
        [gHudPad release];
        gHudPad = nil;
        if (gHud) { CFRelease((CFTypeRef)gHud); gHud = nil; }
    } @catch (NSException *ex) {}
    
    gHudOn = 0;
    gHudGone = 0;
    gHudSeen = 0;
    gHudRetry = 0;
    gPadL = gPadR = gPadT = gPadB = -1e9;   // 下一通第一帧必须重画
    gHudPrevW = -1.0;
    gHudStill = 0;
    gHudRevOn = 0;
    gHudRevT0 = 0;
}

// 容器还活着吗？返回 0 表示本帧到此为止（可能已经在里面 teardown）。
static int hud_gate(void) {
    UIView *hv = (UIView *)gHud;
    if (!hv.window) {
        if (gHudSeen) { hud_teardown("gone"); return 0; }
        // 第一通可能正赶上远程 scene 装配，容器暂时不在 window 上；它一旦上屏，
        // 下一帧就会自己出现。上限 8 秒，通话结束还有 layout0 兜底。
        if (++gHudGone > HUD_WAIT_MAX) { hud_teardown("never shown"); return 0; }
        return 0;
    }
    gHudSeen = 1;
    gHudGone = 0;
    if (hv.hidden) { hud_teardown("hidden"); return 0; }
    CGRect cf = hv.frame;
    if (cf.size.width < 120 || cf.size.height < 20) { hud_teardown("collapsed"); return 0; }
    return 1;
}

// 停稳判据 + 生长进度。
// 只认速度，不认位置：宽度只是位置，速度才是「停」。0.16pt/帧 ≈ 20pt/s，
// 100ms 才走 2pt，肉眼已是静止；快速收缩段是 1000pt/s 量级，相差 50 倍，
// 不可能误触。3 帧 = 24ms 观察期，比 2.7 的 8 帧(64ms) 早约 40ms。
static double hud_reveal(double sw, double sh) {
    if (sw >= EXPANDED_W) {
        gHudRevOn = 0;                      // 展开态，重新等下一次收岛
        gHudStill = 0;
        gHudRevT0 = 0;
    } else if (!gHudRevOn) {
        if (sw <= ISLAND_MAX_W && gHudPrevW > 0 && fabs(sw - gHudPrevW) <= STILL_EPS) gHudStill++;
        else                                                                          gHudStill = 0;
        if (gHudStill >= STILL_FRAMES) {
            gHudRevOn = 1;
            gHudRevT0 = CFAbsoluteTimeGetCurrent();
            
        }
    }
    gHudPrevW = sw;

    if (!gHudRevOn) return 0.0;
    double rp = (CFAbsoluteTimeGetCurrent() - gHudRevT0) / HUD_GROW;
    if (rp < 0.0) return 0.0;
    if (rp > 1.0) return 1.0;
    return rp;
}

// easeOutCubic 加起点：首帧(8ms)就出 2.3pt，眼睛立刻看到「在长」。
// 纯 smoothstep 起步那 25% 时间只走 15% 高度，等于又藏了 40ms 的延迟。
static double hud_ease(double rp) {
    double u = 1.0 - rp;
    double e = HUD_EASE0 + (1.0 - HUD_EASE0) * (1.0 - u * u * u);
    return e > 1.0 ? 1.0 : e;
}

// 文字要等黑底盖过自己的下沿才亮：HUD_EXTRA 处是文字下沿，对应 rp≈0.46。
static double hud_alpha(double rp) {
    if (rp <= HUD_TEXT_RP) return 0.0;
    double a = (rp - HUD_TEXT_RP) / HUD_TEXT_FADE;
    return a > 1.0 ? 1.0 : a;
}

static CGRect hud_place_label(CGPoint pp, double sw, double sh, double a) {
    CGRect f = CGRectMake(pp.x - sw * 0.5, pp.y + sh * 0.5 + HUD_GAP, sw, HUD_H);
    gHudLabel.alpha = a;
    gHudLabel.frame = f;
    return f;
}

// CAShapeLayer 不是 UIView 的 layer，改 path / opacity 默认带 0.25 秒隐式动画。
// 每帧设一个新目标、它用 0.25 秒去追，永远追不上 —— 录像里「垫片慢半拍」就是
// 这个，不是采样慢。放进 CATransaction 并关掉 action，改完就是这一帧的值。
static void pad_tx_begin(void) {
    Class tx = objc_lookUpClass("CATransaction");
    if (!tx) return;
    ((void (*)(id, SEL))objc_msgSend)((id)tx, sel_registerName("begin"));
    ((void (*)(id, SEL, BOOL))objc_msgSend)((id)tx, sel_registerName("setDisableActions:"), YES);
}
static void pad_tx_commit(void) {
    Class tx = objc_lookUpClass("CATransaction");
    if (!tx) return;
    ((void (*)(id, SEL))objc_msgSend)((id)tx, sel_registerName("commit"));
}

static void hud_place_pad(CGPoint pp, double sw, double sh, double extra,
                          CALayer *lay, double rp, double a) {
    if (!gHudPad) return;

    if (!gHudRevOn) {
        // 收岛动画期间不显示：两个进程的动画不同源，跟着画必露直角台阶。
        pad_tx_begin();
        gHudPad.opacity = 0.0f;
        pad_tx_commit();
        return;
    }

    double left  = pp.x - sw * 0.5;
    double right = pp.x + sw * 0.5;
    // 垫片从胶囊中线起：顶边一条直线被胶囊完全盖住，左右两条垂线与胶囊最宽处
    // 相切，底边两角用 sh/2 的真圆弧 —— 露出来的部分正好把胶囊下半两个圆角
    // 缺口填平，整体轮廓是一条连续的胶囊。
    double top   = pp.y;
    double bot   = pp.y + sh * 0.5 + extra;       // 从岛底边往下长，不透明度不变
    double rb    = sh * 0.5;                      // 与胶囊半径一致
    double padH  = bot - top;
    if (rb > padH) rb = padH;                     // 只做合法性保护

    // 8ms 轮询比屏幕 16.7ms 快，同一渲染帧会被读到两次。几何没变就什么都不做，
    // 省掉一半 path 重建和事务提交。0.002pt 远小于一个像素，慢缩阶段照样逐帧跟。
    BOOL moved = (fabs(left - gPadL) > PAD_MOVE_EPS || fabs(right - gPadR) > PAD_MOVE_EPS ||
                  fabs(top  - gPadT) > PAD_MOVE_EPS || fabs(bot   - gPadB) > PAD_MOVE_EPS);
    if (!moved) return;
    gPadL = left; gPadR = right; gPadT = top; gPadB = bot;

    // 底部两角用真圆弧，不用 quadCurve：二次贝塞尔 90° 出口比圆弧更「尖」，
    // 半径相同也能看出和胶囊顶端的半圆不是一条曲线。
    UIBezierPath *bp = [UIBezierPath bezierPath];
    [bp moveToPoint:CGPointMake(left, top)];
    [bp addLineToPoint:CGPointMake(left, bot - rb)];
    [bp addArcWithCenter:CGPointMake(left + rb, bot - rb) radius:rb
               startAngle:M_PI endAngle:M_PI_2 clockwise:NO];
    [bp addLineToPoint:CGPointMake(right - rb, bot)];
    [bp addArcWithCenter:CGPointMake(right - rb, bot - rb) radius:rb
               startAngle:M_PI_2 endAngle:0.0 clockwise:NO];
    [bp addLineToPoint:CGPointMake(right, top)];
    [bp closePath];

    pad_tx_begin();
    gHudPad.path = bp.CGPath;
    gHudPad.opacity = 1.0f;
    pad_tx_commit();

}

// 每帧：读容器这一帧真实的渲染几何，文字和垫片照着放。不猜曲线、不做自己的动画。
static void hud_sync(void) {
    if (!gHudOn || !gHud || !gHudLabel) return;
    @try {
        // 号码晚于 HUD 到达时补一次文案：只比一个 int，每帧零成本
        if (gHudVer != gIdentVer) {
            gHudVer = gIdentVer;
            char txt[128] = {0};
            hud_text(txt, sizeof(txt));
            gHudLabel.text = [NSString stringWithUTF8String:txt];
            
        }

        if (!hud_gate()) return;

        CALayer *lay = (CALayer *)MSG0(gHud, "layer");
        CALayer *pl  = lay ? lay.presentationLayer : nil;
        if (!pl) pl = lay;
        if (!pl) return;

        CGRect  pb = pl.bounds;
        CGPoint pp = pl.position;
        CGAffineTransform tr = pl.affineTransform;
        if (pb.size.width < 2) return;

        // 系统若用 transform 缩放做 morph，视觉尺寸要乘上它
        double sw = pb.size.width  * (tr.a > 0.01 ? tr.a : 1.0);
        double sh = pb.size.height * (tr.d > 0.01 ? tr.d : 1.0);

        double rp    = hud_reveal(sw, sh);
        double ease  = hud_ease(rp);
        double extra = HUD_EXTRA * ease;          // 岛底边以下露出的高度
        double a     = hud_alpha(rp);

        CGRect f = hud_place_label(pp, sw, sh, a);
        hud_place_pad(pp, sw, sh, extra, lay, rp, a);

    } @catch (NSException *ex) {
        hud_teardown("exception");
    }
}

// 驱动用 GCD 主队列递归，不用 CADisplayLink。
// 2.2.0 的第一通是铁证：link 建成功、addToRunLoop 也返回了，可接下来 6.66 秒
// hud_sync 一次都没进 —— 第一通系统把主 runloop 压在私有 mode 上做一次性场景
// 装配，加在 common modes 的 displayLink 照不到。GCD 主队列不受 runloop mode
// 影响。8ms ≈ 120Hz，比 ProMotion 的 8.3ms 还细。
static void hud_pump(void *ctx) {
    (void)ctx;
    if (!gHudOn) return;
    hud_sync();
    if (!gHudOn) return;                 // hud_sync 内部可能已经 teardown
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(HUD_TICK * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, hud_pump);
}

// element 是 model 对象不是 UIView；按常见属性名找它持有的 view。
// 第一通时 sceneView 还是 nil（第二通才建好），所以上层还有重试。
static id geo_elem_view(id e) {
    static const char *ks[] = {"view", "_view", "contentView", "_contentView", "sceneView",
                               "_sceneView", "elementView", "_elementView",
                               "containerView", "_containerView"};
    for (int i = 0; i < 10; i++) {
        SEL s = sel_registerName(ks[i]);
        if (![e respondsToSelector:s]) continue;
        @try {
            id v = ((id (*)(id, SEL))objc_msgSend)(e, s);
            
            Class uiv = objc_lookUpClass("UIView");
            if (uiv && v && [v isKindOfClass:uiv]) return v;
        } @catch (NSException *ex) {
            
        }
    }
    return nil;
}

static void hud_build(void *ctx) {
    (void)ctx;
    @try {
        if (gHudOn) return;
        id e = gElem;
        if (!e) {  return; }

        id v = geo_elem_view(e);
        if (!v) {
            // 只等 6 × 80ms，等不到就如实放弃，不无限重试。
            if (gHudRetry < BUILD_RETRY_MAX) {
                gHudRetry++;
                
                dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(BUILD_RETRY_GAP * NSEC_PER_SEC)),
                                 dispatch_get_main_queue(), NULL, hud_build);
            } else {
                
            }
            return;
        }

        UIView *c = (UIView *)hud_find_container(v);
        if (!c) {  return; }
        UIView *host = c.superview ? c.superview : c;

        CGRect hb = host.bounds;
        

        // 号码行：挂到容器的父视图（兄弟关系），避开容器 bounds 动画的干扰
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, -200, 0, HUD_H)];
        char txt[128] = {0};
        hud_text(txt, sizeof(txt));                 // 文案只来自 gName / gLine / gPhone
        l.text = [NSString stringWithUTF8String:txt];
        l.font = [UIFont systemFontOfSize:HUD_FONT];
        l.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
        l.textAlignment = NSTextAlignmentCenter;
        l.adjustsFontSizeToFitWidth = YES;
        l.minimumScaleFactor = 0.55;
        l.userInteractionEnabled = NO;
        l.alpha = 0.0;
        [host addSubview:l];

        // 垫片：CAShapeLayer 插到胶囊图层下面（上层会盖住系统头像）。只建壳，
        // 形状每帧重画。
        Class shpc = objc_lookUpClass("CAShapeLayer");
        CALayer *hostLayer = host.layer;
        CALayer *cLayer    = c.layer;
        if (shpc && hostLayer) {
            CAShapeLayer *pad = (CAShapeLayer *)[[shpc alloc] init];
            if (pad) {
                pad.fillColor = [UIColor colorWithWhite:0.0 alpha:1.0].CGColor;
                pad.opacity = 0.0f;

                unsigned int idx = 0;
                NSArray *subs = hostLayer.sublayers;
                if (subs && cLayer) {
                    NSUInteger n = subs.count;
                    for (NSUInteger i = 0; i < n; i++) {
                        if ([subs objectAtIndex:i] == cLayer) { idx = (unsigned int)i; break; }
                    }
                }
                [hostLayer insertSublayer:pad atIndex:idx];
                gHudPad = pad;
                
            }
        }

        gHud      = (id)CFRetain((CFTypeRef)c);
        gHudLabel = l;
        gHudOn    = 1;
        gHudGone  = 0;
        gHudSeen  = 0;
        gHudPrevW = -1.0;
        gHudStill = 0;
        gHudRevOn = 0;                 // 收岛动画期间不显示，稳定后从岛底边长出来
        gHudRevT0 = 0;
        gPadL = gPadR = gPadT = gPadB = -1e9;
        gHudVer  = gIdentVer;          // 初始文案已写入，别让首帧重复写一遍

        
        hud_pump(NULL);                // 立刻跑第一帧，不等驱动预热
    } @catch (NSException *ex) {
        
        hud_teardown("build exception");
    }
}

// ============================ 收岛动作 ============================
// 一个 runloop 之后再走下一步：让系统把上一步的结果吃进去。
// （0.22 实证：source 清零后系统接受 setter 只差一个 runloop，不是靠等待时长。）
static void al_later(double delay) {
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, al_step);
}

// 每通只跑一次，不干扰用户手动展开。
static void al_kick(id e) {
    if (gStage != 0) return;
    if (gHudOn) hud_teardown("new call");       // 上一通残留兜底
    gHudRetry = 0;                              // 新一通，sceneView 重试计数清零

    // 0.7.0 职责划分（真机实测确立，永不交叉）：
    //   静音开关 = 锁屏静音。锁屏全屏来电的铃声在 InCallService 的
    //              PHRingtoneController 里播，由 ICS 侧 sil_do 负责，SB 不参与。
    //   收岛开关 = 解锁的收岛 + 静音。解锁横幅/岛的铃声在 SpringBoard 的
    //              alert 层播，而 _alertingSource=0 既是收岛的唯一开关，
    //              也是停它的唯一开关 —— 两者同生共死，拆不开。
    // 所以 SB 侧只看收岛开关。静音开关在这里没有任何动作可做：
    // 0.6.0 已实测 setAlerting:NO + 撤断言之后布局未动、铃声照响，是空转。
    if (!gate("island")) { gStage = 3;  return; }

    al_hold(e);
    gStage = 1;
    gStageGen = gElemGen;                        // 记住本轮是谁
    
    al_later(AL_STEP_DELAY);
}

// 0.7.1 —— 收岛三步链，PTProbe 原样，一行未改。
//
//   ① _alertingSource 2 -> 0    标记告警结束
//   ② setAlerting:NO + _updateAlertAssertionIfNecessary   撤提醒断言
//   ③ 系统自行 layoutMode 3 -> 2（带真实动画）
//
// 0.7.0 我把 ② 当成"静音动作"删掉了，只留 ①。结果 lm 一直是 3，
// 只能靠直调 setLayoutMode:2 硬改 ivar —— 动画没有、HUD 垫片拿不到停稳信号，
// 视觉上岛根本没收回。② 不是静音动作，它和 ① 一起才是收岛的完整动作。
//
// 语义上没有变化：解锁态收岛 = 停铃，同一个开关。锁屏态仍归 ICS 的静音开关。
static void al_step(void *ctx) {
    (void)ctx;
    @try {
        if (!gate("island")) {                       // 进行中关掉 -> 立刻停手
            if (gHudOn) hud_teardown("gate off");
            gStage = 3;
            return;
        }
        id e = gElem;
        if (!e) { gStage = 3; return; }
        // 中途换人（上一通退场、新一通进场）就别接着做了：gStageGen 是启动时
        // 那一轮的代际号，对不上说明这个 e 已经不是当前这通了。
        if (gStageGen != gElemGen) {
            
            gStage = 3;
            return;
        }

        switch (gStage) {
        case 1: {
            long long lm  = iv_q(e, "_layoutMode");
            long long src = iv_q(e, "_alertingSource");
            if (lm != 3)  {    gStage = 3; return; }
            if (src != 2) {  gStage = 3; return; }
            // 0.8.0：线路过滤。放在改布局之前 —— 不是选中线路就一行都不动，
            // 横幅/岛按系统原生走。此刻布局已起来，现查也能拿到这通 call。
            if (!line_allow(sil_any_call(), "alex")) {
                gStage = 3;
                
                return;
            }
            ident_log();

            // 收岛动作之前就把字挂上（此时横幅还是原始尺寸、alpha=0 不可见）。
            hud_build(NULL);
            iv_q_set(e, "_alertingSource", 0);
            
            gStage = 2;
            al_later(AL_STEP_DELAY);
            return;
        }
        case 2: {
            if (gImpSetAlerting)
                ((void (*)(id, SEL, BOOL))gImpSetAlerting)(e, sel_registerName("setAlerting:"), NO);
            if (gImpUpdateAlert)
                ((void (*)(id, SEL))gImpUpdateAlert)(e, sel_registerName("_updateAlertAssertionIfNecessary"));
            BOOL al = ((BOOL (*)(id, SEL))objc_msgSend)(e, sel_registerName("isAlerting"));
            
            gStage = 3;
            al_later(AL_SETTLE_DELAY);
            return;
        }
        case 3: {
            long long lm = iv_q(e, "_layoutMode");
            
            // 保留 gElem，等 mode<=0 退场时再清，避免同通电话被重新 arm
            return;
        }
        default:
            return;
        }
    } @catch (NSException *ex) {
        
        gStage = 3;
    }
}

// ============================ hooks ============================
// SB 侧：本通身份。参数 call 就是这通来电本身，原样交给 ident_take。
static IMP gImpStatusChanged = NULL;
static void h_statusChanged(id self, SEL _cmd, id call) {
    if (gImpStatusChanged) ((void (*)(id, SEL, id))gImpStatusChanged)(self, _cmd, call);
    ident_take(call);
}

// ICS 侧：同一个 selector，只做静音。两个进程各自注入，互不干扰。
static IMP gImpSilStatus = NULL;
static IMP gImpPvcWill = NULL;                    // 提前声明：h_silStatus 要补挂它
static void h_pvcWill(id self, SEL _cmd, BOOL animated);

static void h_silStatus(id self, SEL _cmd, id call) {
    if (gImpSilStatus) ((void (*)(id, SEL, id))gImpSilStatus)(self, _cmd, call);
    // PHCallViewController 是懒加载的，0.3s 那一轮常常还没注册。借来电这一下
    // 补挂一次（挂上后 gImpPvcWill 非空，后续直接跳过）。它只是补刀入口，
    // 挂不上也不影响主入口静音。
    if (!gImpPvcWill) {
        Class c = objc_lookUpClass("PHCallViewController");
        if (c) HKOwn(c, "viewWillAppear:", (IMP)h_pvcWill, &gImpPvcWill);
    }
    sil_do(call, "status");
}

// ICS 侧补刀：16 版实测 viewWillAppear 比横幅更早，是抢在铃声前的第二个点。
// 这里不传缓存对象（上一通可能已释放），交给 sil_any_call 现查，避免野指针。
static void h_pvcWill(id self, SEL _cmd, BOOL animated) {
    if (gImpPvcWill) ((void (*)(id, SEL, BOOL))gImpPvcWill)(self, _cmd, animated);
    sil_do(nil, "pvc");
}

// 兜底：adopt 后 1.2s 内每 0.1s 自检一次 (src==2 && lm==3)。
// 只挂 setLayoutMode:3 一旦系统改了调用顺序就整通失效。
static int gPollN = 0;
static void adopt_poll(void *ctx) {
    (void)ctx;
    gPollN++;
    if (gPollN > ADOPT_POLL_MAX) return;          // 之后停，避免误伤用户手动展开
    if (gStage != 0 || !gElem) return;            // 已由 layout 事件处理
    if (iv_q(gElem, "_alertingSource") == 2 && iv_q(gElem, "_layoutMode") == 3) {
        al_kick(gElem);
        return;
    }
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ADOPT_POLL_GAP * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, adopt_poll);
}

static void h_jindoAct(id self, SEL _cmd) {
    if (gImpJindoAct) ((void (*)(id, SEL))gImpJindoAct)(self, _cmd);
    if (gOffJindo < 0) init_offsets(object_getClass(self));
    if (gOffJindo < 0) return;
    id e = *(id *)((char *)self + gOffJindo);
    if (!e) return;
    if (e != gElem) {
        if (gHudOn) hud_teardown("new elem");     // 上一通没收干净，换人时补一刀
        al_hold(e);
        gStage = 0;                               // 新来电，重新允许
        
        gPollN = 0;
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ADOPT_POLL_GAP * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, adopt_poll);
    }
}

static void h_layout(id self, SEL _cmd, long long mode, long long reason) {
    if (gImpLayout) ((void (*)(id, SEL, long long, long long))gImpLayout)(self, _cmd, mode, reason);
    if (mode == 3) {
        // 不依赖 adopt 时序：元素自己就是判据，_alertingSource==2 才是来电告警
        if (iv_q(self, "_alertingSource") == 2) { al_kick(self); }
    } else if (mode <= 0) {
        // 2.9.1：清号必须确认「退场的是本通自己、且本通确实已经起来了」。
        // 实测（2.9.0 第 4 通）：statusChanged 先到、旧元素 layout0 后到 20ms，
        // 无条件清号会把刚采到的新号直接抹掉，HUD 起来只剩「来电」两字。
        // 本通没 kick 过（gStage==0）也没建过 HUD，这个 layout0 只可能是上一通
        // 的元素在收尾 —— 它的号该由上一通自己清，不能动这一通的。
        if (self == gElem && (gStage != 0 || gHudOn)) {
            al_drop(); gStage = 0;
            if (gHudOn) hud_teardown("layout0");  // 通话结束，立刻撤垫片
            // 本通结束即丢弃身份，绝不让上一通的号码漏到下一通
            gPhone[0] = 0; gName[0] = 0; gLine[0] = 0; gIdentUUID[0] = 0; gIdentVer++;
            
        } else {
            
        }
    }
}

// 这两个壳的唯一作用：在 try_install 里通过 method_setImplementation 取到原 IMP，
// 供 al_step 直接调用。两个都必须调原 IMP，不能吞。
static void h_setAlerting(id self, SEL _cmd, BOOL v) {
    if (gImpSetAlerting) ((void (*)(id, SEL, BOOL))gImpSetAlerting)(self, _cmd, v);
}
static void h_updateAlert(id self, SEL _cmd) {
    if (gImpUpdateAlert) ((void (*)(id, SEL))gImpUpdateAlert)(self, _cmd);
}

// ============================ 安装 ============================
static int gTry = 0;

static void try_install(void *ctx) {
    (void)ctx;
    gTry++;
    if (gTry == 1) {
        // 0.3s 之后 CF 早已就绪：SB 发布一次完整配置，不等第一通电话。
        if (gIsSB) {
            int sim0 = (cfg_int("simMode", 0) == 1) ? 1 : 0;
            int mask = ((cfg_int("on", 1) & 1) << PT_BIT_ON) |
                   ((cfg_int("silent", 1) & 1) << PT_BIT_SILENT) |
                   ((cfg_int("island", 1) & 1) << PT_BIT_ISLAND) |
                   ((cfg_int("focus", 0) & 1) << PT_BIT_FOCUS) |
                   (sim0 << PT_BIT_SIM);
            cfg_publish(mask);              // 开机先发一次，不等第一通电话
            // 0.9.5：把「真正在跑的 dylib 版本」落进 prefs，设置页优先显示它。
            // 包装上了但 SpringBoard 还没重启时，页面会显示旧版本 —— 这正是我们要
            // 暴露的情况；只读 bundle 版本则永远显示「装的那个」，看不出没生效。
            CFPreferencesSetAppValue(CFSTR("ptVer"), CFSTR(PT_VERSION),
                                     CFSTR("com.123bnb.ptsilentcall"));
            CFPreferencesAppSynchronize(CFSTR("com.123bnb.ptsilentcall"));
            if (!gCfgFile[0]) cfg_file_init();   // 异步起扫，算完自己打 CFG file=
            line_scan_static();             // 0.8.6：开机扫一次，结果直接写 prefs
        } else {
            sil_clear_sel();                // ICS：启动就探测反向 setter，不等来电
        }
    }

    // ---- InCallService：只挂静音的两个入口，一个收岛相关的都不碰 ----
    if (!gIsSB) {
        Class cNotif = objc_lookUpClass("TUCallNotificationManager");
        Class cPVC   = objc_lookUpClass("PHCallViewController");
        if (cNotif && !gImpSilStatus)
            HK(cNotif, "statusChangedForCall:", (IMP)h_silStatus, &gImpSilStatus);
        if (cPVC && !gImpPvcWill)
            HKOwn(cPVC, "viewWillAppear:", (IMP)h_pvcWill, &gImpPvcWill);

        // 两个入口都挂上才算完。旧代码只要 statusChanged 挂上就 return，而
        // PHCallViewController 是懒加载的 —— 那一刻若还没注册，pvc 入口就
        // 永久缺失。锁屏来电恰恰只有 pvc 能触发（statusChangedForCall:
        // 在锁屏时一次都不来），这条死角等于锁屏静音整条废掉。
        if (gImpSilStatus && gImpPvcWill) {
            
            return;
        }
        if (gTry >= INSTALL_TRY_MAX) {
            
            return;
        }
        double sgap = (gTry < 10) ? INSTALL_FAST_GAP : INSTALL_SLOW_GAP;
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sgap * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, try_install);
        return;
    }

    // ---- SpringBoard：取号 + 收岛 ----
    // 0.9.0：设置页一改（开关或线路），立刻把整份配置重写进 ICS 容器那份文件。
    // 只写文件、不 post —— cfg_publish 自己会 post，这里再 post 就是自我循环。
    static int sCfgWatch = 0;
    if (!sCfgWatch) {
        notify_register_dispatch(kCfgNotify, &sCfgWatch,
                                 dispatch_get_main_queue(), ^(int t) {
            (void)t;
            int sim = (cfg_int("simMode", 0) == 1) ? 1 : 0;
            int m = ((cfg_int("on", 1) & 1) << PT_BIT_ON) |
                    ((cfg_int("silent", 1) & 1) << PT_BIT_SILENT) |
                    ((cfg_int("island", 1) & 1) << PT_BIT_ISLAND) |
                    ((cfg_int("focus", 0) & 1) << PT_BIT_FOCUS) |
                    (sim << PT_BIT_SIM);
            cfg_file_write(m);
        });
    }

    // 0.8.2：设置页的「刷新线路列表」走这里。设了 busy 也要能重来 ——
    // 用户手动点刷新，就是在说「上一次的结果不对，再扫一遍」。
    static int sRescanWatch = 0;
    if (!sRescanWatch) {
        notify_register_dispatch(kRescanNotify, &sRescanWatch,
                                 dispatch_get_main_queue(), ^(int t) {
            (void)t;
            gScanBusy = 0;
            line_scan_static();
        });
    }

    Class cSess  = objc_lookUpClass("SBInCallPresentationSession");
    Class cElem  = objc_lookUpClass("SBSystemApertureSceneElement");
    Class cNotif = objc_lookUpClass("TUCallNotificationManager");

    if (cNotif && !gImpStatusChanged)
        HK(cNotif, "statusChangedForCall:", (IMP)h_statusChanged, &gImpStatusChanged);
    if (cSess && !gImpJindoAct)
        HK(cSess, "_activeJindoElementIfNeeded", (IMP)h_jindoAct, &gImpJindoAct);
    if (cElem) {
        if (!gImpLayout)      HK(cElem, "setLayoutMode:reason:", (IMP)h_layout, &gImpLayout);
        if (!gImpSetAlerting) HK(cElem, "setAlerting:", (IMP)h_setAlerting, &gImpSetAlerting);
        if (!gImpUpdateAlert) HK(cElem, "_updateAlertAssertionIfNecessary", (IMP)h_updateAlert, &gImpUpdateAlert);
    }

    if (gImpJindoAct && gImpLayout && gImpSetAlerting && gImpUpdateAlert && gImpStatusChanged) {
        
        return;
    }
    if (gTry >= INSTALL_TRY_MAX) {
        
        return;
    }
    double gap = (gTry < 10) ? INSTALL_FAST_GAP : INSTALL_SLOW_GAP;
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gap * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, try_install);
}

__attribute__((constructor))
static void ptinit(void) {
    const char *proc = getprogname();
    gIsSB = (proc && strcmp(proc, "SpringBoard") == 0);
    // 0.3s 足够系统注册 SA / 通话类；没注册好 try_install 会自己重试。
    // 必须主队列：早期初始化时后台线程做 method_setImplementation 会和
    // 主线程的 objc_msgSend 抢方法缓存。
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), NULL, try_install);
    // 专注镜像只有 SpringBoard 需要装：ICS 只读发布出来的状态。
    if (gIsSB) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                         dispatch_get_main_queue(), NULL, focus_install);
    }
}
