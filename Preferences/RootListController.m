// ============================================================
// PTSilentCall 设置页（1.0.0）
//
// 五个开关，全部写 com.123bnb.ptsilentcall 域：
//   on      总开关      默认开
//   silent  静音        默认开
//   island  来电收岛    默认开
//   focus   专注限定    默认关
//   simMode 生效线路    默认关（全部线路）—— 由「生效线路」列表点选，不是开关
//
// 列表部分只用标准 PSButtonCell（线路条目、刷新），不自绘 cell。
// 0.3.x 的自绘页是为了同时画「线路选择 + 点击恢复」才写的；现在线路选择用
// PSButtonCell 就能做，不需要自定义 UITableViewCell，也就没有那套 iOS16
// 生命周期崩溃。总原则没变：少一层自绘，就少一类崩溃。
//
// 两条从 0.3.x 崩溃日志里换来的规矩照旧：
//   ① 类名必须全局唯一（NSPrincipalClass 就叫 PTSilentCallRootListController），
//      否则和别的插件抢 RootListController 这个名字，点开是别人的页面；
//   ② 不转调父类没有实现的可选代理方法，父类不实现就自己处理。
// ============================================================

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSViewController.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <notify.h>
#import "../PTSilentCallTweak/PTShared.h"

#define PT_DOMAIN CFSTR("com.123bnb.ptsilentcall")

// 与 Tweak.xm 里同名同义：五个开关打包成 Darwin 通知状态。
// 位序定义在 PTShared.h（PT_BIT_ON..PT_BIT_SIM），两边不再各写一份；
// state = mask + 1，0 表示从未发布。
// InCallService 在自己的沙盒里读不到本域 prefs，只能靠这条推送式通道。
static const char *kCfgNotify = "com.123bnb.ptsilentcall.cfg";

// 0.8.2：请求 SpringBoard 重新静态枚举线路。刷新按钮和进入页面都 post 它。
static const char *kRescanNotify = "com.123bnb.ptsilentcall.rescan";

static int ptFlag(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, PT_DOMAIN);
    if (!v) return -1;
    int r = -1;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        r = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int t = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &t)) r = t ? 1 : 0;
    }
    CFRelease(v);
    return r;
}

static NSString *ptStr(NSString *key) {
    if (!key) return nil;
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, PT_DOMAIN);
    if (!v) return nil;
    NSString *r = nil;
    if (CFGetTypeID(v) == CFStringGetTypeID())
        r = [NSString stringWithString:(__bridge NSString *)v];
    CFRelease(v);
    return r;
}

static NSArray *ptArr(NSString *key) {
    if (!key) return nil;
    // SB 刚写进去的 lines 要先让 cfprefsd 把缓存放出来，否则还是旧值。
    CFPreferencesAppSynchronize(PT_DOMAIN);
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, PT_DOMAIN);
    if (!v) return nil;
    NSArray *r = nil;
    if (CFGetTypeID(v) == CFArrayGetTypeID())
        r = [NSArray arrayWithArray:(__bridge NSArray *)v];
    CFRelease(v);
    return r;
}

@interface PTSilentCallRootListController : PSListController
@end

@implementation PTSilentCallRootListController

// 读：cfprefsd 优先，键不存在时用 specifier 上挂的默认值。
// 不走 NSUserDefaults —— 那读的是 Preferences 进程自己的域，不是插件的域。
- (id)readPreferenceValue:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"];
    id def = [spec propertyForKey:@"default"];
    if (!key) return def;
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, PT_DOMAIN);
    if (!v) return def;
    return (__bridge_transfer id)v;
}

// 写：CFPreferencesSetAppValue + Synchronize + 发布位图。
// 发布这一步不能省：静音在 InCallService 执行，而它读不到本域 prefs
// （沙盒 + 进程内缓存），只能读这条 Darwin 通知。少这一步，总开关就
// 只管得住收岛、关不掉静音。
//
// 0.8.0：位图扩到 5 位，bit4 = simMode（是否只对指定线路生效）。
// 线路的 UUID 是字符串，塞不进 uint64 的 notify state —— 它由 SpringBoard
// 写进 ICS 容器的 ptsilentcall.cfg。这里 post 一下，SB 收到就立刻重写那份文件。
// 抽成一个 C 函数，集中发布位图。
static void pt_publish_mask(void) {
    int on     = ptFlag(@"on");     if (on < 0)     on = 1;
    int silent = ptFlag(@"silent"); if (silent < 0) silent = 1;
    int island = ptFlag(@"island"); if (island < 0) island = 1;
    int focus  = ptFlag(@"focus");  if (focus < 0)  focus = 0;
    int sim    = ptFlag(@"simMode"); if (sim < 0)   sim = 0;
    int mask = ((on & 1) << PT_BIT_ON) | ((silent & 1) << PT_BIT_SILENT)
             | ((island & 1) << PT_BIT_ISLAND) | ((focus & 1) << PT_BIT_FOCUS)
             | ((sim & 1) << PT_BIT_SIM);

    int token = 0;
    if (notify_register_check(kCfgNotify, &token) == NOTIFY_STATUS_OK) {
        notify_set_state(token, (uint64_t)(mask + 1));
        notify_post(kCfgNotify);
        // 不 cancel。Darwin notify 的 state 由持有该 name 的 token 共同维持，
        // cancel 掉最后一个 token 时 notifyd 会回收 state。设置页往往在 SB/ICS
        // 起来之前就被打开，这时我们手里这个就是唯一引用 —— 一撤，刚写进去的
        // 位图就没了，插件起来读到 -1（0.4.4 的 mask=-1 就是这么来的）。
        // 进程退出时系统自己回收，这里多留一个 token 没有任何代价。
    }
}

- (void)publishMask {
    pt_publish_mask();
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"];
    if (!key) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             PT_DOMAIN);
    CFPreferencesAppSynchronize(PT_DOMAIN);
    [self publishMask];
}

// 直接写一个键（线路选择不走 PSSwitchCell，用不到 specifier 那套）。
- (void)ptWrite:(NSString *)key value:(id)value {
    if (!key) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             PT_DOMAIN);
    CFPreferencesAppSynchronize(PT_DOMAIN);
}

- (PSSpecifier *)ptSwitch:(NSString *)name key:(NSString *)key def:(BOOL)def {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                    target:self
                                                       set:@selector(setPreferenceValue:specifier:)
                                                       get:@selector(readPreferenceValue:)
                                                    detail:nil
                                                      cell:PSSwitchCell
                                                      edit:nil];
    [s setProperty:key forKey:@"key"];
    [s setProperty:@(def) forKey:@"default"];
    return s;
}

- (PSSpecifier *)ptGroup:(NSString *)name footer:(NSString *)footer {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:name];
    if (footer) [g setProperty:footer forKey:@"footerText"];
    return g;
}

// 线路条目用标准 PSButtonCell，不自绘：UIKit 自带、Preferences 只管点击回调，
// 是设置页里最不容易崩的一种 cell。
- (PSSpecifier *)ptButton:(NSString *)title line:(NSString *)uuid action:(SEL)action {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:title
                                                    target:self
                                                       set:action
                                                       get:nil
                                                    detail:nil
                                                      cell:PSButtonCell
                                                      edit:nil];
    // PSButtonCell 认的是 buttonAction（PSSpecifier 里独立的 property）；
    // preferenceSpecifierNamed: 的 set: 只填了 @public SEL action 这个 ivar，
    // 而 PSButtonCell 的 buttonClicked 不读它 —— 只设 set: 就是点了毫无反应。
    // 两个都设：不管系统走哪条，回调都能到。
    s.buttonAction = action;
    [s setProperty:uuid ?: @"" forKey:@"lineUUID"];
    return s;
}

// 点击回调的参数，不同 iOS 版本给的可能是 specifier，也可能是 cell。
static PSSpecifier *ptSpecOf(id obj) {
    if ([obj isKindOfClass:[PSSpecifier class]]) return obj;
    if ([obj respondsToSelector:@selector(specifier)]) return [obj specifier];
    return nil;
}

- (void)pickLine:(id)obj {
    PSSpecifier *spec = ptSpecOf(obj);
    NSString *u = [spec propertyForKey:@"lineUUID"];
    if (u.length) {
        [self ptWrite:@"simMode" value:@1];
        [self ptWrite:@"simUUID" value:u];
    } else {
        [self ptWrite:@"simMode" value:@0];
        // simUUID 留着不清：切回「全部」再切回来不用重选；mode=0 时根本不判它。
    }
    [self publishMask];      // bit4 和线路一起发布，SB 收到立刻重写 ICS 那份配置
    _specifiers = nil;
    [self reloadSpecifiers];
}

// 0.8.2：刷新必须是「让 SpringBoard 重扫」，不是「自己重读数组」。
// 0.8.1 只把 _specifiers 置空再 reload —— 读的还是同一份空数组，点一百次
// 也不会冒出线路来。
- (void)ptReread {
    if (!self.isViewLoaded || !self.view.window) return;   // 页面已离开就别刷了
    _specifiers = nil;
    [self reloadSpecifiers];
}

- (void)reloadLines:(id)obj {
    (void)obj;
    notify_post(kRescanNotify);
    // 后台枚举 + cfprefsd 落盘要一点时间：0.5s / 1.5s 各重读一次，
    // 快的当场出现，慢的第二次兜住。
    [self performSelector:@selector(ptReread) withObject:nil afterDelay:0.5];
    [self performSelector:@selector(ptReread) withObject:nil afterDelay:1.5];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 进页面就扫一次：不该逼用户先点刷新才看得见线路。
    notify_post(kRescanNotify);
    [self performSelector:@selector(ptReread) withObject:nil afterDelay:1.0];
}

// 版本号（0.9.5）：优先「正在跑的那份 dylib」的版本 —— Tweak 启动时把它写进
// prefs 的 ptVer。读不到才退回本 bundle 的 Info.plist。
// 区别很实际：装了新包但 SpringBoard 没重启时，bundle 版本是新的、ptVer 是旧的，
// 页面显示旧版就是在告诉你「还没生效」，而不是骗你说已经升级了。
- (NSString *)ptVersion {
    NSString *v = ptStr(@"ptVer");
    if (v.length) return v;
    NSString *b = [[NSBundle bundleForClass:[self class]]
                      objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return b.length ? b : @"?";
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *a = [NSMutableArray array];

        // 0.9.5：组标题右侧显示版本号。headerDetailText 是 Preferences 的标准属性
        // （PSHeaderDetailTextGroupKey），不新增行、不改 cell。
        PSSpecifier *g0 = [self ptGroup:@"PTSilentCall"
                                footer:@"两个开关按来电形态分工，互不重叠、互不代劳。"
                                       @"总开关是总闸，专注限定是加在前两者前面的时间条件。"
                                       @"改完下一通来电即生效，无需 respring。"];
        [g0 setProperty:[NSString stringWithFormat:@"v%@", [self ptVersion]]
                 forKey:@"headerDetailText"];
        [a addObject:g0];
        [a addObject:[self ptSwitch:@"启用 PTSilentCall" key:@"on" def:YES]];

        [a addObject:[self ptGroup:@"功能"
                            footer:@"锁屏全屏来电 —— 由「静音」控制。关掉则照常响铃与震动。\n"
                                   @"解锁横幅 / 灵动岛来电 —— 由「收岛」控制。收岛的同时铃声即停，"
                                   @"因为 iOS 在解锁态不提供「铃不响、横幅还留着」这个状态。\n"
                                   @"两个场景互补：锁屏看静音，解锁看收岛。"]];
        [a addObject:[self ptSwitch:@"静音（锁屏来电）" key:@"silent" def:YES]];
        [a addObject:[self ptSwitch:@"来电收岛（解锁来电 · 含静音）" key:@"island" def:YES]];

        [a addObject:[self ptGroup:@"专注限定"
                            footer:@"打开后，只有在系统专注模式（勿扰 / 工作 / 睡眠 / 个人 / 自定义，"
                                   @"任意一种）生效期间，上面的功能才动作。\n"
                                   @"不在专注模式时，本通来电完全按系统原生处理 —— 相当于插件没装。"]];
        [a addObject:[self ptSwitch:@"仅在专注模式下生效" key:@"focus" def:NO]];

        // ---------- 生效线路（0.8.6 引入）----------
        int sim = ptFlag(@"simMode"); if (sim < 0) sim = 0;
        NSString *cur = ptStr(@"simUUID");
        NSArray *lines = ptArr(@"lines");

        [a addObject:[self ptGroup:@"生效线路"
                            footer:@"只对选中那张卡的来电执行上面的功能；另一张卡的来电完全按系统原生处理"
                                   @"（该响就响、该留横幅就留横幅）。\n"
                                   @"判定用的是这张卡接电话时系统交给本插件的那串 UUID，不是「主号 / 副号」"
                                   @"这个名字 —— 名字你在系统里随时能改。\n"
                                   @"列表在插件启动时直接从系统读一次，不用打电话预热；主副卡互换卡槽后"
                                   @"UUID 会跟着槽位走，请进本页重新选一次。"]];
        [a addObject:[self ptButton:(sim == 0 ? @"✓ 全部线路（不过滤）" : @"全部线路（不过滤）")
                               line:@""
                             action:@selector(pickLine:)]];

        for (id e in lines) {
            if (![e isKindOfClass:[NSString class]]) continue;
            // 格式 "uuid \t 标签 \t 号码"，分隔符与 Tweak 侧共用 PT_LINE_SEP
            NSArray<NSString *> *kv = [e componentsSeparatedByString:@PT_LINE_SEP];
            if (kv.count == 0) continue;
            NSString *u = kv[0];
            if (u.length < 8) continue;
            NSString *nm  = (kv.count > 1 && kv[1].length) ? kv[1] : @"线路";
            NSString *ph  = (kv.count > 2 && kv[2].length) ? kv[2] : @"";
            BOOL sel = (sim == 1 && cur.length && [u isEqualToString:cur]);
            NSString *title;
            if (ph.length) {
                // 号码显示全：+8613480930950，不截尾号
                title = [NSString stringWithFormat:@"%@%@ · %@",
                         sel ? @"✓ " : @"", nm, ph];
            } else {
                // 卡被禁用时系统不返回号码，如实标出来，不编假数据
                title = [NSString stringWithFormat:@"%@%@ · 号码未取到",
                         sel ? @"✓ " : @"", nm];
            }
            [a addObject:[self ptButton:title line:u action:@selector(pickLine:)]];
        }

        [a addObject:[self ptGroup:@""
                            footer:(lines.count == 0
                                    ? @"正在读取线路… 若 2 秒后仍为空，点下面的「刷新线路列表」重试。"
                                    : nil)]];
        [a addObject:[self ptButton:@"刷新线路列表" line:@"" action:@selector(reloadLines:)]];

        _specifiers = a;
    }
    return _specifiers;
}

@end
