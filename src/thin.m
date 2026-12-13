//
// thin.m — Coda 锁屏歌词 v7（纯 Objective-C，零内存扫描、零 Swift 运行时）
//
// 设计原则（针对 v6 闪退）：
//   1. 不做任何裸指针解引用 / ivar 偏移读取 / 堆扫描 —— v6 的闪退就来自这里。
//   2. 不引入 Swift 代码 —— 去掉 swiftCore 依赖与 Swift 陷阱式崩溃。
//   3. 歌词改为「拦截 App 自己的歌词请求 → 自己解析」，全程只处理 NSData/NSString。
//   4. 任何异常一律吞掉：解析不出来就什么都不做，App 表现与未装插件完全一致。
//   5. 90 秒内第 3 次加载自动写 disable 自停用，保证 App 一定能打开。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <unistd.h>
#import <zlib.h>

#pragma mark - 日志

static NSString *LRCDiagLogPath(void)
{
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableArray *cands = [NSMutableArray arrayWithObject:@"/var/mobile/Library/CodaLockLyrics/diag.log"];
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (docs) [cands addObject:[docs stringByAppendingPathComponent:@"diag.txt"]];
        for (NSString *d in cands) {
            [fm createDirectoryAtPath:[d stringByDeletingLastPathComponent]
          withIntermediateDirectories:YES attributes:nil error:NULL];
            if (![fm fileExistsAtPath:d]) [fm createFileAtPath:d contents:nil attributes:nil];
            if ([fm isWritableFileAtPath:d]) { p = d; break; }
        }
    });
    return p ?: @"/var/mobile/Library/CodaLockLyrics/diag.log";
}

static void LRCRotateLog(void)
{
    @try {
        NSString *p = LRCDiagLogPath();
        NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:p error:NULL];
        if ([a fileSize] < 400 * 1024) return;
        NSString *all = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        if (all.length < 200 * 1024) return;
        NSString *tail = [all substringFromIndex:all.length - 200 * 1024];
        [tail writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } @catch (NSException *e) {}
}

static void LRC(NSString *fmt, ...)
{
    @autoreleasepool {
        va_list ap; va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        static NSFileHandle *fh = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            @try {
                fh = [NSFileHandle fileHandleForWritingAtPath:LRCDiagLogPath()];
                [fh seekToEndOfFile];
            } @catch (NSException *e) {}
        });
        NSDateFormatter *df = [NSDateFormatter new];
        df.dateFormat = @"HH:mm:ss";
        NSString *line = [NSString stringWithFormat:@"%@ [%d] %@\n",
                          [df stringFromDate:[NSDate date]], getpid(), msg];
        if (fh) {
            @try { [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh synchronizeFile]; }
            @catch (NSException *e) {}
        }
        NSLog(@"[CodaLyrics] %@", msg);
    }
}

#pragma mark - 全局状态

static NSMutableArray<NSNumber *> *gTimes = nil;   // 行起始时间
static NSMutableArray<NSString *> *gTexts = nil;   // 行文本
static NSMutableArray<NSNumber *> *gKinds = nil;   // 行类型：0 歌词 / 1 制作名单
static NSMutableArray<NSString *> *gTrans = nil;    // 行中文翻译（与 gTexts 对齐，缺译留空）
static NSString *gLyricSource = @"none";
static NSString *gFetchNote = nil;   // 最近一次取词失败原因

static NSString *LRCCachePath(NSString *, NSString *);
static void LRCRemoveCacheFile(NSString *, NSString *);
static NSString *LRCBareTitle(NSString *);
static BOOL LRCShouldKeepExisting(NSDictionary *);
static BOOL LRCIsExplicitSource(void);
static void LRCTryParsePlain(NSString *body);
static BOOL LRCIsLyricURL(NSString *u);
static NSString *LRCOriginBase(NSString *s);
static void LRCQSExec(NSMutableURLRequest *, void(^)(NSData *, NSInteger, NSString *));
static volatile int gFetching;
static NSString *gFetchKey;
static int gFetchCount;
static NSTimeInterval gFetchAt;
static volatile int gNativeFallback = 0;  // 原生模式宽限期后兜底自取置位

static NSDictionary *LRCSettings(void);
static NSString *LRCSubtitleMode(void);
static NSString *LRCSubtitleText(NSInteger active);

/// 设置文件统一放一个「真的能写」的位置：
/// 真机上 /var/mobile/Library 常常是只读沙盒外，写失败还是静默的，
/// 结果就是开关点了不生效 —— 所以先试设备路径，写不进去就落回 App 容器 Documents。
static NSString *LRCSettingsStorePath(void)
{
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dev = @"/var/mobile/Library/CodaLockLyrics/settings.plist";
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSString *alt = docs ? [docs stringByAppendingPathComponent:@"settings.plist"] : nil;
        NSString *devDir = [dev stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:devDir withIntermediateDirectories:YES attributes:nil error:NULL];
        BOOL devOK = [fm isWritableFileAtPath:devDir];
        if ([fm fileExistsAtPath:dev] && devOK) { p = dev; return; }
        if (alt && [fm fileExistsAtPath:alt]) { p = alt; return; }
        if (devOK) { p = dev; return; }
        p = alt ?: dev;
    });
    return p;
}

static BOOL LRCEngineEnabled(void)
{
    id v = LRCSettings()[@"Enabled"];
    if (!v) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/CodaLockLyrics/settings.plist"];
        v = [d isKindOfClass:[NSDictionary class]] ? d[@"Enabled"] : nil;
    }
    return v ? [v boolValue] : YES;
}

/// 歌词来源模式：native = Coda 原生歌词（只拦截 Coda 自己取的词）；
/// 其余（默认 plugin）= 插件歌词源（走本插件公开接口自取词）。
static BOOL LRCNativeMode(void)
{
    id v = LRCSettings()[@"LyricMode"];
    return [v isKindOfClass:[NSString class]] &&
           [(NSString *)v isEqualToString:@"native"];
}

static int gCapturedBodies = 0;
static NSString *gLastBodyHash = nil;  // 同一正文去重，避免双钩子重复提交

static IMP gOrigSetNowPlaying = NULL;
static int gHookOK = 0;
static NSString *const kSetVer = @"v1.76";
static NSString *const kEntryName = @"歌词显示";          // 入口按钮沿用原文字
static NSString *const kProductName = @"Coda播放器歌词增强"; // 成品名称（文件名 / 关于页）
static const CGFloat kEntryFontSize = 17.0;   // 与导航栏「完成」同款系统 semibold
static NSString *const kGitHubURL = @"https://github.com/GJY1026/coda-lyrics";
static int gPushCount = 0;

static double gElapsed = 0, gRate = 1.0, gDuration = 0;
static NSTimeInterval gElapsedAt = 0;
static unsigned long long gTrackID = 0;
static NSTimeInterval gTrackSeenAt = 0;     // 本次换歌时间，用来给 App 自己的歌词留几秒窗口
static volatile int gParsingOwn = 0;        // 1 = 正在解析我们自己取的词
static volatile int gWinnerOwn = 0;         // 当前内存 winner 是否来自插件自取（0 = 被动拦截宿主词）
static NSString *gOwnTag = nil;             // 自己取词时的来源名（netease/qq/qq/kugou/qishui/bodian/cache）
static NSString *gPassiveSource = nil;      // 被动拦截正文按 URL/信封推断出的上游来源（netease/qq/kugou/...）
static NSString *gLastReqURL = nil;         // 最近一次网络请求 URL，供纯 JSON 回调反查来源
static NSString *gPrefSource = nil;         // 本次显式选择的歌词来源（nil/auto = 自动优选）
static NSString *gRealTitle = nil;
static NSString *gRealArtist = nil;
static NSString *gLastShown = nil;
static NSInteger gLastActive = -1;

static int gTrackGen = 0;      // 每次“确认换歌”+1，异步结果回来自检用
static int gFetchGen = 0;      // 发起取词时的代号
static int gExplicitFallbackGen = -1;  // 显式来源已尝试且未出词、已回退优选其他源的代次
static int gManualSwitchGen = -1;      // 播放中手动切源所在代次：该代次内不回退其他源

// ---- v1.44 换歌去抖动 + 提交归属闸门 ----
// 快速连切时 App 的 nowPlayingInfo 会被多条写入路径乱序回写（实测 1 秒内标题反复横跳），
// 旧逻辑「读到不同 id 就立刻清词 + 换代」会跟着横跳，且换代后新发起的取词又能合法提交，
// 于是邻歌的词被顶到当前曲目上。改成：候选先挂起等稳定，确认后才清词换代；
// 提交侧再用「已确认曲目」做归属比对，不再依赖会抖动的当前标题。
static unsigned long long gCandID = 0;           // 待确认的候选曲目
static NSString *gCandTitle = nil;               // 候选原始歌名
static NSString *gCandArtist = nil;              // 候选原始歌手
static NSTimeInterval gCandAt = 0;               // 候选最后一次被观测到的时间
static int gCandHits = 0;                        // 候选连续出现次数
static NSTimeInterval gLastAcceptAt = 0;         // 上次确认换歌的时间（回写静默窗口）
static NSString *gConfTitle = nil;               // 已确认曲目的歌名
static NSString *gConfArtist = nil;              // 已确认曲目的歌手
static unsigned long long gTextsOwnerID = 0;     // 内存里这套歌词的归属曲目

static BOOL LRCTrackCandidatePending(void);
static void LRCAcceptTrack(unsigned long long hid, NSString *title, NSString *artist);
static BOOL LRCStaleFor(NSString *title, NSString *artist);
static NSArray<NSNumber *> *LRCVersionParts(NSString *v);
static NSString *LRCFirstTagName(NSData *d);
static BOOL LRCVersionGreaterThan(NSArray *a, NSArray *b);

static void LRCForceRepushNow(void);
static void LRCTick(void);

static void LRCResetLyrics(void)
{
    gFetchNote = nil;
    @synchronized ([NSNull null]) {
        gTimes = [NSMutableArray array];
        gTexts = [NSMutableArray array];
        gKinds = [NSMutableArray array];
        gTrans = [NSMutableArray array];
    }
    // 内存词清空时一并作废 winner 身份、兜底标记与来源标签：
    // 否则上一曲残留的 gWinnerOwn=1 会在新源提交时走「保留」分支，把刚重置成 none 的来源名漏出来。
    gWinnerOwn = 0;
    gNativeFallback = 0;
    gOwnTag = nil;
    gParsingOwn = 0;
    gPassiveSource = nil;
    gLyricSource = @"none";
    // 最近请求 URL 与去重正文哈希随曲目一并作废，避免上一曲端点/正文泄漏到新曲归属
    gLastReqURL = nil;
    gLastBodyHash = nil;
}

/// 切换「Coda 原生 / 插件歌词源」时调用：清空另一来源留在内存里的歌词与抓取状态，
/// 并删掉当前歌曲在插件磁盘缓存里的记录，保证两边缓存互不混用、切完按新来源重新取词。
static void LRCResetForSourceSwitch(void)
{
    LRCResetLyrics();
    gFetching = 0;
    gFetchKey = nil;
    gFetchCount = 0;
    gFetchAt = 0;
    gParsingOwn = 0;
    gWinnerOwn = 0;
    gOwnTag = nil;
    gNativeFallback = 0;
    gLastActive = -2;
    // 作废切换前在途的异步取词：旧结果回来时 gFetchGen != gTrackGen 会自弃，避免晚到邻歌覆盖新词
    gTrackGen++;
    LRCRemoveCacheFile(gRealTitle, gRealArtist);
}

/// 快照当前内存歌词（主动取词重置前用）。新源解析失败时回滚，避免把已有好词清空成空词。
static NSArray<NSArray *> *LRCSnapshotLyrics(void)
{
    NSArray<NSNumber *> *ts; NSArray<NSString *> *tx; NSArray<NSNumber *> *kd;
    NSArray<NSString *> *tr;
    @synchronized ([NSNull null]) {
        ts = [gTimes copy]; tx = [gTexts copy]; kd = [gKinds copy];
        tr = [gTrans copy];
    }
    if (ts.count < 2) return nil;
    NSMutableArray *snap = [NSMutableArray array];
    for (NSUInteger i = 0; i < ts.count; i++) {
        [snap addObject:@[ts[i], tx[i], kd[i], i < tr.count ? tr[i] : @""]];
    }
    return snap;
}

/// 回滚 LRCSnapshotLyrics 拍下的旧歌词（新源解析失败时恢复）
static void LRCRestoreSnapshot(NSArray<NSArray *> *snap)
{
    if (!snap) return;
    NSMutableArray<NSNumber *> *ts = [NSMutableArray array];
    NSMutableArray<NSString *> *tx = [NSMutableArray array];
    NSMutableArray<NSNumber *> *kd = [NSMutableArray array];
    NSMutableArray<NSString *> *tr = [NSMutableArray array];
    for (NSArray *m in snap) {
        [ts addObject:m[0]]; [tx addObject:m[1]]; [kd addObject:m[2]];
        [tr addObject:m[3]];
    }
    @synchronized ([NSNull null]) {
        gTimes = ts; gTexts = tx; gKinds = kd; gTrans = tr;
    }
}

#pragma mark - 时间/文本工具

static double LRCParseTime(NSString *raw)
{
    NSString *s = [[raw stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]]
                   stringByReplacingOccurrencesOfString:@"s" withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@""];
    if ([s containsString:@":"]) {
        NSArray *p = [s componentsSeparatedByString:@":"];
        double t = 0;
        for (NSString *seg in p) t = t * 60.0 + seg.doubleValue;
        return t;
    }
    return s.doubleValue;
}

static NSString *LRCStripTags(NSString *s)
{
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
    BOOL inTag = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '<') { inTag = YES; continue; }
        if (c == '>') { inTag = NO; continue; }
        if (!inTag) [out appendFormat:@"%C", c];
    }
    // 逐字词括号偏移标签：QQ/QRC 为 (start,len,channel) 三字段，部分源是 (start,len) 两字段；
    // 旧正则只认三字段，两字段的 (22262,217) 会残留成乱码，这里两/三字段一并剥除。
    static NSRegularExpression *parenRe = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        parenRe = [NSRegularExpression regularExpressionWithPattern:
                   @"\\(\\d{1,7},\\d{1,7}(?:,-?\\d{1,3})?\\)" options:0 error:NULL];
    });
    if (parenRe) {
        NSString *stripped = [parenRe stringByReplacingMatchesInString:out options:0
                                                                range:NSMakeRange(0, out.length) withTemplate:@""];
        out = [stripped mutableCopy];
    }
    [out replaceOccurrencesOfString:@"&amp;" withString:@"&" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"&lt;" withString:@"<" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"&gt;" withString:@">" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"&quot;" withString:@"\"" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"&apos;" withString:@"'" options:0 range:NSMakeRange(0, out.length)];
    return [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 清掉歌词行里的换行/转义残留，折叠多余空白
static NSString *LRCCleanText(NSString *s)
{
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    s = [s stringByReplacingOccurrencesOfString:@"\\r\\n" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\\n" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\\r" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:NULL];
    if (re) s = [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@" "];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 冒号前的标签是否为制作角色。对齐宿主 LyricsParser.isCreditRole：
/// 去空白、小写后，单字精确角色（词/曲/鼓/op/sp）或包含任一角色词，标签长度 ≤ 24。
static BOOL LRCLabelIsCreditRole(NSString *label)
{
    NSMutableString *h = [NSMutableString string];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSUInteger i = 0; i < label.length; i++) {
        unichar c = [label characterAtIndex:i];
        if (![ws characterIsMember:c]) [h appendFormat:@"%C", c];
    }
    NSString *head = h.lowercaseString;
    if (head.length == 0 || head.length > 24) return NO;

    static NSSet *exact = nil;
    static NSArray *roles = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exact = [NSSet setWithObjects:@"词", @"曲", @"鼓", @"op", @"sp", nil];
        roles = @[
            @"作词", @"作曲", @"填词", @"词曲", @"编曲", @"编配", @"编写", @"制作", @"监制", @"出品",
            @"混音", @"缩混", @"母带", @"录音", @"吉他", @"贝斯", @"键盘", @"弦乐", @"钢琴", @"演奏",
            @"和声", @"和音", @"配器", @"发行", @"宣传", @"策划", @"统筹", @"经纪", @"文案", @"助理",
            @"厂牌", @"设计", @"版权",
            @"企划", @"出版", @"工程", @"演唱", @"歌手", @"原唱", @"配唱", @"作者",
            @"lyric", @"compos", @"writer", @"arrang", @"produc", @"mix", @"master", @"record",
            @"engineer", @"publish", @"label", @"guitar", @"bass", @"drum", @"keyboard",
            @"piano", @"string", @"vocal", @"artist"];
    });
    if ([exact containsObject:head]) return YES;
    for (NSString *r in roles)
        if ([head rangeOfString:r].location != NSNotFound) return YES;
    return NO;
}

/// 制作名单行、「歌手 - 歌名」元数据行都不是歌词，混进来就会顶到歌名位上
static BOOL LRCIsCreditLine(NSString *s)
{
    if (s.length == 0) return NO;
    NSString *line = [s stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (line.length == 0) return NO;

    // 版权 / 通知词
    static NSArray *notices = nil;
    static dispatch_once_t onceNotice;
    dispatch_once(&onceNotice, ^{
        notices = @[@"未经许可", @"未经授权", @"未经著作权人", @"著作权", @"版权所有"];
    });
    for (NSString *n in notices)
        if ([line rangeOfString:n].location != NSNotFound) return YES;

    // 英文「Lyrics by / Music by / Words by …」句式
    static NSRegularExpression *byRe = nil;
    static dispatch_once_t onceBy;
    dispatch_once(&onceBy, ^{
        byRe = [NSRegularExpression regularExpressionWithPattern:
            @"^(lyrics?|music|words|composed|written|arranged|produced|mixed|mastered|recorded)\\s+by\\s+\\S"
                options:NSRegularExpressionCaseInsensitive error:NULL];
    });
    if ([byRe firstMatchInString:line options:0 range:NSMakeRange(0, line.length)]) return YES;

    // 元数据行：「李荣浩 - 老街」/「老街 - 李荣浩」，分隔符两侧带空格
    static NSRegularExpression *metaSep = nil;
    static dispatch_once_t onceMeta;
    dispatch_once(&onceMeta, ^{
        metaSep = [NSRegularExpression regularExpressionWithPattern:@"\\s[-–—]\\s" options:0 error:NULL];
    });
    NSArray<NSTextCheckingResult *> *ms = [metaSep matchesInString:line options:0 range:NSMakeRange(0, line.length)];
    if (ms.count) {
        NSMutableArray<NSString *> *bits = [NSMutableArray array];
        NSUInteger loc = 0;
        for (NSTextCheckingResult *m in ms) {
            NSRange pr = NSMakeRange(loc, m.range.location - loc);
            if (pr.length > 0) [bits addObject:[line substringWithRange:pr]];
            loc = m.range.location + m.range.length;
        }
        if (loc < line.length) [bits addObject:[line substringFromIndex:loc]];
        for (NSString *p in bits) {
            NSString *b = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (b.length < 2) continue;
            BOOL titleHit = (gRealTitle.length && ([gRealTitle containsString:b] || [b containsString:gRealTitle]));
            BOOL artistHit = (gRealArtist.length && ([gRealArtist containsString:b] || [b containsString:gRealArtist]));
            if (titleHit || artistHit) return YES;
        }
    }

    // 冒号角色行：取第一个冒号，标签命中角色、冒号后非空才算
    NSRange c1 = [line rangeOfString:@":"];
    NSRange c2 = [line rangeOfString:@"："];
    NSUInteger cut = NSNotFound;
    if (c1.location != NSNotFound) cut = c1.location;
    if (c2.location != NSNotFound) cut = MIN(cut, c2.location);
    if (cut == NSNotFound) return NO;
    NSString *label = [line substringToIndex:cut];
    NSString *body = [[line substringFromIndex:cut + 1]
                      stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (body.length == 0) return NO;
    return LRCLabelIsCreditRole(label);
}

/// 混入的 JSON/YRC 结构残留（{"t":...}）不是歌词，直接丢弃
static BOOL LRCIsJunkLine(NSString *s)
{
    if (s.length == 0) return NO;
    return [s containsString:@"{"] || [s containsString:@"}"] || [s containsString:@"\""];
}

/// 「标签：名字」形态的行，且标签不是演唱声部（男/女/合/众）。用于名单块的连锁识别。
static BOOL LRCIsLabelledLine(NSString *s)
{
    NSString *line = [s stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange c1 = [line rangeOfString:@":"];
    NSRange c2 = [line rangeOfString:@"："];
    NSUInteger cut = NSNotFound;
    if (c1.location != NSNotFound) cut = c1.location;
    if (c2.location != NSNotFound) cut = MIN(cut, c2.location);
    if (cut == NSNotFound) return NO;
    NSString *label = [[line substringToIndex:cut]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *body = [[line substringFromIndex:cut + 1]
                      stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (body.length == 0) return NO;
    if (!((label.length >= 2 && label.length <= 24) || LRCLabelIsCreditRole(label))) return NO;
    static NSSet *duet = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        duet = [NSSet setWithObjects:@"男", @"女", @"合", @"众",
                @"男声", @"女声", @"合唱", @"全体", nil];
    });
    return ![duet containsObject:label];
}

/// 按时间排序 + 合并重复时间点。同一首歌的不同解析器常各取一部分：LRC 正文取到演唱句，
/// YRC/JSON 取到制作名单，因此与已有内存词按时间并集合并，不能后到的覆盖先到的。
static void LRCCommit(NSArray<NSArray *> *pairs, NSString *source)
{
    // 先快照已有词（归属校验已在调用方完成，快照必然属于当前曲目）
    NSArray<NSNumber *> *oldTs;
    NSArray<NSString *> *oldTx;
    NSArray<NSNumber *> *oldKd;
    NSArray<NSString *> *oldTr;
    @synchronized ([NSNull null]) {
        oldTs = [gTimes copy]; oldTx = [gTexts copy]; oldKd = [gKinds copy];
        oldTr = [gTrans copy];
    }

    // 旧翻译按时间建表：本次解析没带翻译时，沿用上一套里同时间行的，
    // 避免宿主 App 重复回推正文（不带翻译字段）把已对齐的翻译冲掉
    NSMutableDictionary<NSNumber *, NSString *> *oldTrMap = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < oldTs.count; i++) {
        oldTrMap[oldTs[i]] = (i < oldTr.count) ? oldTr[i] : @"";
    }
    NSString * (^oldAux)(NSDictionary *, double) = ^(NSDictionary *m, double t) {
        for (NSNumber *k in m) {
            if (fabs(k.doubleValue - t) <= 0.05) { id v = m[k]; return v ? (NSString *)v : @""; }
        }
        return @"";
    };

    NSMutableArray *merged = [NSMutableArray array];   // @[时间, 文本, 类型, 翻译]
    int dropped = 0;
    for (NSArray *p in pairs) {
        double t = [p[0] doubleValue];
        NSString *x = LRCCleanText(p[1]);
        if (x.length == 0) continue;
        if (LRCIsJunkLine(x)) { dropped++; continue; }
        if (gDuration > 5 && t > gDuration + 25) { dropped++; continue; }
        BOOL credit = LRCIsCreditLine(x);
        NSString *tr = (p.count > 3 && [p[3] isKindOfClass:[NSString class]] &&
                        [(NSString *)p[3] length]) ? LRCCleanText(p[3]) : oldAux(oldTrMap, t);
        [merged addObject:@[@(t), x, @(credit ? 1 : 0), tr ?: @""]];
    }
    // 并入快照里未被本次解析器覆盖的行（保留原有名单标记与翻译）
    for (NSUInteger i = 0; i < oldTx.count; i++) {
        double ot = [oldTs[i] doubleValue];
        BOOL covered = NO;
        for (NSArray *m in merged) {
            if (fabs([m[0] doubleValue] - ot) <= 0.05) { covered = YES; break; }
        }
        if (!covered) {
            NSString *otr = (i < oldTr.count) ? oldTr[i] : @"";
            [merged addObject:@[oldTs[i], oldTx[i], oldKd[i], otr ?: @""]];
        }
    }

    NSArray *sorted = [merged sortedArrayUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [a[0] doubleValue] < [b[0] doubleValue] ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSMutableArray<NSNumber *> *ts = [NSMutableArray array];
    NSMutableArray<NSString *> *tx = [NSMutableArray array];
    NSMutableArray<NSNumber *> *kd = [NSMutableArray array];
    NSMutableArray<NSString *> *tr = [NSMutableArray array];
    double last = -1;
    int credits = 0;
    for (NSArray *m in sorted) {
        double t = [m[0] doubleValue];
        NSString *x = m[1];
        NSNumber *kind = m[2];
        NSString *mtr = (m.count > 3 && [m[3] isKindOfClass:[NSString class]]) ? m[3] : @"";
        if (t <= last + 0.001 && tx.count) {
            tx[tx.count - 1] = x; kd[kd.count - 1] = kind;
            tr[tr.count - 1] = mtr ?: @""; continue;
        }
        last = t;
        [ts addObject:@(t)];
        [tx addObject:x];
        [kd addObject:kind];
        [tr addObject:mtr ?: @""];
        if (kind.integerValue == 1) credits++;
    }
    if (tx.count < 2) return;

    // 名单块连锁：识别出的名单行作为种子，5 秒间隔内相邻的「标签：名字」行一并纳入，
    // 覆盖关键词表写不全的角色（如「音乐总监：X」）。对齐宿主 creditIndices。
    const NSTimeInterval kMaxGap = 5.0;
    NSMutableSet<NSNumber *> *drop = [NSMutableSet set];
    for (NSUInteger i = 0; i < kd.count; i++)
        if (kd[i].integerValue == 1) [drop addObject:@(i)];
    for (NSNumber *seedNum in drop.allObjects) {
        NSInteger seed = seedNum.integerValue;
        for (NSInteger step = -1; step <= 1; step += 2) {
            NSInteger prev = seed, next = seed + step;
            while (next >= 0 && next < (NSInteger)ts.count &&
                   fabs(ts[next].doubleValue - ts[prev].doubleValue) <= kMaxGap &&
                   ([drop containsObject:@(next)] || LRCIsLabelledLine(tx[next]))) {
                [drop addObject:@(next)];
                prev = next;
                next += step;
            }
        }
    }
    int chained = 0;
    for (NSNumber *idxNum in drop) {
        NSUInteger i = idxNum.unsignedIntegerValue;
        if (kd[i].integerValue == 0) { kd[i] = @(1); chained++; }
    }
    if (chained) LRC(@"名单块连锁补标 %d 行", chained);

    @synchronized ([NSNull null]) {
        gTimes = ts; gTexts = tx; gKinds = kd; gTrans = tr;
    }
    gTextsOwnerID = gTrackID;   // v1.44：记录这套词归属哪一首，watchdog 用来判串词
    NSString *src = source;
    if (gParsingOwn && gOwnTag.length && ![source hasPrefix:gOwnTag])
        src = [NSString stringWithFormat:@"%@/%@", gOwnTag, source];
    else if (!gParsingOwn && gPassiveSource.length && ![source hasPrefix:gPassiveSource])
        src = [NSString stringWithFormat:@"%@/%@", gPassiveSource, source];
    if (gWinnerOwn) {
        // 已有插件 winner：锁定正文与来源，后到结果（被动/其他源）只并入未覆盖行与缺失翻译，
        // 不替换 winner 身份、来源名与兜底标记。
    } else if (gParsingOwn) {
        gWinnerOwn = 1;
        gLyricSource = src;
    } else {
        gNativeFallback = 0;
        gWinnerOwn = 0;
        // 格式标签/裸正文（lrc/json/plain…）不覆盖已经识别出的真实来源，防止后到的无关正文
        // 把状态行来源降级成「应用内歌词」；仅当现有来源同样不可识别时才采用新标签。
        BOOL srcKnown = LRCOriginBase(src) != nil || [src containsString:@"cache"];
        BOOL oldKnown = LRCOriginBase(gLyricSource) != nil || [gLyricSource containsString:@"cache"];
        if (srcKnown || !oldKnown) gLyricSource = src;
    }
    gPassiveSource = nil;
    LRC(@"lyrics committed source=%@ lines=%lu credits=%d dropped=%d",
        gLyricSource, (unsigned long)tx.count, credits, dropped);
}

#pragma mark - 解析

/// 拆分 TTML 同一 <p> 内的 span：原文 / x-translation 翻译；其余标签忽略
static NSArray<NSString *> *LRCTTMLSplit(NSString *inner)
{
    NSMutableString *orig = [NSMutableString string], *tr = [NSMutableString string];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"<span\\b([^>]*)>(.*?)</span>" options:NSRegularExpressionDotMatchesLineSeparators error:NULL];
    NSRegularExpression *roleRe = [NSRegularExpression regularExpressionWithPattern:
        @"ttm:role=\"([^\"]+)\"" options:0 error:NULL];
    if (!re || !roleRe) {
        return @[LRCCleanText(LRCStripTags(inner)), @""];
    }
    NSArray *ms = [re matchesInString:inner options:0 range:NSMakeRange(0, inner.length)];
    for (NSTextCheckingResult *m in ms) {
        NSString *attrs = [inner substringWithRange:[m rangeAtIndex:1]];
        NSString *body = [inner substringWithRange:[m rangeAtIndex:2]];
        NSString *txt = LRCCleanText(LRCStripTags(body));
        if (txt.length == 0) continue;
        NSTextCheckingResult *rm = [roleRe firstMatchInString:attrs options:0 range:NSMakeRange(0, attrs.length)];
        NSString *role = rm ? [attrs substringWithRange:[rm rangeAtIndex:1]] : nil;
        if ([role isEqualToString:@"x-translation"]) [tr appendString:txt];
        else if (!role) [orig appendString:txt];
    }
    if (!ms.count) [orig appendString:LRCCleanText(LRCStripTags(inner))];
    return @[orig, tr];
}

static void LRCTryParseTTML(NSString *body)
{
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"<p\\b([^>]*)>(.*?)</p>" options:NSRegularExpressionDotMatchesLineSeparators error:NULL];
    if (!re) return;
    NSArray *ms = [re matchesInString:body options:0 range:NSMakeRange(0, body.length)];
    if (ms.count < 2) return;
    NSRegularExpression *reBegin = [NSRegularExpression regularExpressionWithPattern:
        @"begin\\s*=\\s*\"([^\"]+)\"" options:0 error:NULL];
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSTextCheckingResult *m in ms) {
        NSString *attrs = [body substringWithRange:[m rangeAtIndex:1]];
        NSString *inner = [body substringWithRange:[m rangeAtIndex:2]];
        NSTextCheckingResult *bm = [reBegin firstMatchInString:attrs options:0
                                                         range:NSMakeRange(0, attrs.length)];
        if (!bm) continue;
        double t = LRCParseTime([attrs substringWithRange:[bm rangeAtIndex:1]]);
        NSArray<NSString *> *parts = LRCTTMLSplit(inner);
        if (parts[0].length == 0) continue;
        [pairs addObject:@[@(t), parts[0], @(0), parts[1]]];
    }
    LRCCommit(pairs, @"ttml");
}

/// 网易云逐字歌词（yrc）。两种形态都要兼容：
///   文本形态：[24930,4290](24930,350,0)听(25280,970,0)见 …
///   JSON 形态：{"t":24930,"c":[{"tx":"听"},{"tx":"见"}]} …
/// 原版 App 用的是逐字歌词，所以句首时间直接取 yrc，和界面高亮完全同步
static void LRCYRCCollect(NSString *body, NSMutableArray *pairs)
{
    NSRegularExpression *reTxtHead = [NSRegularExpression regularExpressionWithPattern:
        @"^\\[(\\d+),\\d+\\]" options:0 error:NULL];
    NSRegularExpression *reWordTag = [NSRegularExpression regularExpressionWithPattern:
        @"\\(\\d+,\\d+(?:,-?\\d+)?\\)" options:0 error:NULL];
    NSRegularExpression *reJT = [NSRegularExpression regularExpressionWithPattern:
        @"\"t\"\\s*:\\s*(\\d+)" options:0 error:NULL];
    NSRegularExpression *reJTx = [NSRegularExpression regularExpressionWithPattern:
        @"\"tx\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"" options:0 error:NULL];
    if (!reTxtHead || !reWordTag || !reJT || !reJTx) return;

    for (NSString *ln in [body componentsSeparatedByString:@"\n"]) {
        if (ln.length < 8) continue;

        NSTextCheckingResult *hm = [reTxtHead firstMatchInString:ln options:0 range:NSMakeRange(0, ln.length)];
        if (hm) {
            double t = [[ln substringWithRange:[hm rangeAtIndex:1]] doubleValue] / 1000.0;
            NSString *s = [reWordTag stringByReplacingMatchesInString:ln options:0
                                                                range:NSMakeRange(0, ln.length) withTemplate:@""];
            NSRange rb = [s rangeOfString:@"]"];
            if (rb.location != NSNotFound) s = [s substringFromIndex:rb.location + 1];
            NSString *text = LRCStripTags(s);
            if (t < 0 || text.length == 0) continue;
            [pairs addObject:@[@(t), text]];
            continue;
        }

        // JSON 形态：一行可能压了多个 {"t":...} 对象，按每个 t 切段分别取词，避免多句合并
        NSArray<NSTextCheckingResult *> *tms = [reJT matchesInString:ln options:0 range:NSMakeRange(0, ln.length)];
        for (NSUInteger k = 0; k < tms.count; k++) {
            NSTextCheckingResult *tm = tms[k];
            double tt = [[ln substringWithRange:[tm rangeAtIndex:1]] doubleValue] / 1000.0;
            NSRange seg;
            seg.location = tm.range.location;
            NSUInteger next = (k + 1 < tms.count) ? tms[k + 1].range.location : ln.length;
            seg.length = next > seg.location ? next - seg.location : 0;
            NSMutableString *acc = [NSMutableString string];
            for (NSTextCheckingResult *m in [reJTx matchesInString:ln options:0 range:seg]) {
                NSString *piece = [ln substringWithRange:[m rangeAtIndex:1]];
                piece = [piece stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
                piece = [piece stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                if (piece.length) [acc appendString:piece];
            }
            NSString *text = LRCStripTags(acc);
            if (tt < 0 || text.length == 0) continue;
            [pairs addObject:@[@(tt), text]];
        }
    }
}

static void LRCTryParseYRC(NSString *body)
{
    if (body.length < 30) return;
    NSMutableArray *pairs = [NSMutableArray array];
    LRCYRCCollect(body, pairs);
    // 外层 JSON 把 YRC 名单串成转义内嵌串（\"t\":0 …），先解转义再扫一遍，否则前奏名单被丢弃
    NSString *un = [body stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
    un = [un stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    un = [un stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
    if (![un isEqualToString:body]) LRCYRCCollect(un, pairs);
    if ((NSInteger)pairs.count < 2) { LRCTryParsePlain(body); return; }
    LRCCommit(pairs, @"netease-yrc");
}

/// LRC 头部 [offset:+500]：正数表示歌词整体提前 0.5 秒
static double LRCParseOffsetTag(NSString *body)
{
    if (![body isKindOfClass:[NSString class]] || body.length == 0) return 0;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[offset:\\s*([+-]?\\d+)\\]" options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:body options:0 range:NSMakeRange(0, body.length)];
    if (!m) return 0;
    double ms = [[body substringWithRange:[m rangeAtIndex:1]] doubleValue];
    if (fabs(ms) > 20000) return 0;   // 明显异常的值不用
    return ms / 1000.0;
}

static NSString *LRCToSimp(NSString *s);

/// 无时间戳裸文本兜底：接口返回纯歌词行（没有 [mm:ss] 时间轴）时，
/// 按行序号均匀分配单调时间顺序滚动，不强求逐句对齐；名单/信封/JSON 残留行先剔除。
static void LRCTryParsePlain(NSString *body)
{
    if (![body isKindOfClass:[NSString class]] || body.length == 0) return;
    NSRegularExpression *tsRe = [NSRegularExpression regularExpressionWithPattern:
        @"\\[\\d{1,3}:\\d{1,2}" options:0 error:NULL];
    NSRegularExpression *hdrRe = [NSRegularExpression regularExpressionWithPattern:
        @"^\\s*\\[(ti|ar|al|offset|length|by|re|ve|length):"
            options:NSRegularExpressionCaseInsensitive error:NULL];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *raw in [body componentsSeparatedByString:@"\n"]) {
        NSString *ln = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (ln.length == 0) continue;
        if (LRCIsJunkLine(ln)) continue;
        if (LRCIsCreditLine(ln)) continue;
        if (tsRe && [tsRe firstMatchInString:ln options:0 range:NSMakeRange(0, ln.length)]) continue;
        if (hdrRe && [hdrRe firstMatchInString:ln options:0 range:NSMakeRange(0, ln.length)]) continue;
        NSString *txt = LRCToSimp(LRCStripTags(ln));
        if (txt.length == 0) continue;
        [lines addObject:txt];
    }
    if ((NSInteger)lines.count < 2) return;
    NSUInteger n = lines.count;
    double step = 1.5;
    if (gDuration > 8) step = gDuration / (n + 1);
    if (step < 0.8) step = 0.8;
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSUInteger i = 0; i < n; i++) {
        double t = (double)i * step;
        [pairs addObject:@[@(t), lines[i], @(0), @""]];
    }
    LRCCommit(pairs, @"plain");
}

static void LRCTryParseLRC(NSString *body)
{
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[(\\d{1,3}):(\\d{1,2}(?:\\.\\d{1,3})?)\\]([^\\[\\]]*)" options:0 error:NULL];
    if (!re) return;
    NSArray *ms = [re matchesInString:body options:0 range:NSMakeRange(0, body.length)];
    if (ms.count < 2) { LRCTryParsePlain(body); return; }
    double shift = LRCParseOffsetTag(body);
    if (shift != 0) LRC(@"lrc offset tag=%+.2fs", -shift);
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSTextCheckingResult *m in ms) {
        double mm = [[body substringWithRange:[m rangeAtIndex:1]] doubleValue];
        double ss = [[body substringWithRange:[m rangeAtIndex:2]] doubleValue];
        NSString *txt = LRCStripTags([body substringWithRange:[m rangeAtIndex:3]]);
        txt = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        txt = LRCToSimp(txt);   // 部分繁体歌词统一转简体显示
        if (txt.length == 0) continue;
        double t = mm * 60.0 + ss - shift;
        if (t < 0) t = 0;
        [pairs addObject:@[@(t), txt]];
    }
    LRCCommit(pairs, @"lrc");
}

static void LRCTryParseJSON(NSString *body)
{
    // QQ/网易一类接口常把 LRC 塞在 JSON 里（含转义 \n），先解转义再当 LRC 解析
    NSString *un = [body stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    un = [un stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
    if ([un containsString:@"["] && [un rangeOfString:@"\\[\\d{1,3}:\\d{1,2}" options:NSRegularExpressionSearch].location != NSNotFound) {
        LRCTryParseLRC(un);
    }
}

#pragma mark - 翻译（辅助时间轴，按就近时间对齐到原文行）

/// 把辅助正文（翻译 LRC/YRC）解析成 时间 → 文本 的字典
static NSDictionary<NSNumber *, NSString *> *LRCParseAuxBody(NSString *body)
{
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    if (![body isKindOfClass:[NSString class]] || body.length == 0) return dict;
    body = [body stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    body = [body stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[(\\d{1,3}):(\\d{1,2}(?:\\.\\d{1,3})?)\\]([^\\[\\]]*)" options:0 error:NULL];
    if (re) {
        NSArray *ms = [re matchesInString:body options:0 range:NSMakeRange(0, body.length)];
        for (NSTextCheckingResult *m in ms) {
            double mm = [[body substringWithRange:[m rangeAtIndex:1]] doubleValue];
            double ss = [[body substringWithRange:[m rangeAtIndex:2]] doubleValue];
            NSString *txt = LRCCleanText(LRCStripTags([body substringWithRange:[m rangeAtIndex:3]]));
            if (txt.length) dict[@(mm * 60.0 + ss)] = txt;
        }
    }
    // YRC 逐字形态（网易云 ytlrc 可能是 JSON 内嵌串）
    NSMutableArray *pairs = [NSMutableArray array];
    LRCYRCCollect(body, pairs);
    NSString *un = [body stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
    un = [un stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    if (![un isEqualToString:body]) LRCYRCCollect(un, pairs);
    for (NSArray *p in pairs) {
        NSString *txt = LRCCleanText(p[1]);
        if (txt.length) dict[p[0]] = txt;
    }
    return dict;
}

static NSString *LRCNearestAux(NSDictionary<NSNumber *, NSString *> *dict, double t)
{
    if (!dict.count) return nil;
    // 对齐窗口放宽到 0.60s：汽水/QQ 等源正文 KRC 常比翻译 LRC 快 0.15~0.25s，
    // 旧 0.15s 会把大部分翻译整行漏掉；仍取时间差最小的一条，跨段大偏差不会误配。
    double best = 0.60;
    NSString *hit = nil;
    for (NSNumber *k in dict) {
        double d = fabs(k.doubleValue - t);
        if (d <= best) { best = d; hit = dict[k]; }
    }
    return hit.length ? hit : nil;
}

/// 把翻译字典按就近时间对齐进当前内存词行；已有非空翻译保留，不被空字典覆盖
static void LRCMergeAux(NSDictionary *trans)
{
    NSArray<NSNumber *> *ts, *oldTr;
    @synchronized ([NSNull null]) {
        ts = [gTimes copy]; oldTr = [gTrans copy];
    }
    NSMutableArray *tr = [NSMutableArray array];
    for (NSUInteger i = 0; i < ts.count; i++) {
        double t = ts[i].doubleValue;
        NSString *ot = (i < oldTr.count) ? (NSString *)oldTr[i] : @"";
        [tr addObject:(ot.length ? ot : (LRCNearestAux(trans, t) ?: @""))];
    }
    @synchronized ([NSNull null]) { gTrans = tr; }
}

static void LRCSaveAuxCache(NSString *title, NSString *artist);

/// 从拦截到的原始信封（网易云/QQ JSON）里抽出翻译回填到当前词行
static void LRCExtractAuxEnvelope(NSString *body)
{
    if (!body.length) return;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![j isKindOfClass:[NSDictionary class]]) return;
    NSMutableDictionary *auxTr = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"tlyric", @"ytlrc", @"trans"]) {
        id v = j[k];
        NSString *txt = [v isKindOfClass:[NSDictionary class]] ? v[@"lyric"] : ([v isKindOfClass:[NSString class]] ? v : nil);
        [auxTr addEntriesFromDictionary:LRCParseAuxBody(txt)];
    }
    if (auxTr.count == 0) return;
    LRCMergeAux(auxTr);
    LRCSaveAuxCache(gRealTitle, gRealArtist);
    LRCForceRepushNow();
}

/// 判断这段歌词是否属于当前正在播的这首歌（Coda 会并发请求一大票歌，必须过滤）

static NSUInteger LRCLyricScore(NSString *s);
static NSString *LRCNameKey(NSString *t);
static NSString *LRCArtistCore(NSString *s);
static NSString *LRCTitleAlias(NSString *t);
static BOOL LRCIsLyricURL(NSString *u);
static BOOL LRCOfflineLyricIsCurrent(NSString *path);

/// 歌名宽松比对：繁简/去标点后相同，或互为包含
static BOOL LRCLooseTitleMatch(NSString *a, NSString *b)
{
    NSString *ka = LRCNameKey(a), *kb = LRCNameKey(b);
    if (!ka.length || !kb.length) return NO;
    if ([ka isEqualToString:kb]) return YES;
    return [ka containsString:kb] || [kb containsString:ka];
}

/// 歌手宽松比对：去括号/分隔符后相同或互为包含
static BOOL LRCLooseArtistMatch(NSString *x, NSString *y)
{
    NSString *kx = LRCArtistCore(x), *ky = LRCArtistCore(y);
    if (!kx.length || !ky.length) return NO;
    return [kx isEqualToString:ky] || [kx containsString:ky] || [ky containsString:kx];
}

/// 统一候选打分：歌名/歌手/时长三要素。out 返回命中类型与是否应排除；未传 out 可传 NULL。
/// 记分：歌名相等 10、互为包含 7、否则 5；歌手命中 +8；时长差 <2s +10 / <5s +6 / <14s +2。
static double LRCSongMatch(NSString *ourTitle, NSString *ourArtist,
                           NSString *candName, NSString *candArtist,
                           double candDur, double ourDur,
                           BOOL *outNameExact, BOOL *outNameHit,
                           BOOL *outArtistHit, BOOL *outRejected)
{
    NSString *bareKey = LRCNameKey(LRCBareTitle(ourTitle));
    NSString *aliasKey = LRCNameKey(LRCTitleAlias(ourTitle));
    NSString *candKey = LRCNameKey(candName);
    BOOL nameExact = (candKey.length && bareKey.length && [candKey isEqualToString:bareKey])
                  || (candKey.length && aliasKey.length && [candKey isEqualToString:aliasKey]);
    BOOL nameHit = nameExact;
    if (!nameHit && candKey.length) {
        if (bareKey.length >= 2 && ([candKey containsString:bareKey] || [bareKey containsString:candKey])) nameHit = YES;
        else if (aliasKey.length >= 2 && ([candKey containsString:aliasKey] || [aliasKey containsString:candKey])) nameHit = YES;
    }
    NSString *ourAc = LRCArtistCore(ourArtist);
    NSString *candAc = LRCArtistCore(candArtist);
    BOOL artistHit = ourAc.length && candAc.length &&
        ([candAc containsString:ourAc] || [ourAc containsString:candAc]);

    double score = nameExact ? 10 : (nameHit ? 7 : 5);
    if (artistHit) score += 8;
    if (ourDur > 1 && candDur > 1) {
        double dd = fabs(candDur - ourDur);
        if (dd < 2) score += 10; else if (dd < 5) score += 6; else if (dd < 14) score += 2;
    }
    // 歌手对不上时，仅在「歌名命中 + 时长贴近 ≤5s」下放行记宽松候选，其余排除
    BOOL reject = ourAc.length && !artistHit &&
        !(nameHit && ourDur > 5 && candDur > 5 && fabs(candDur - ourDur) <= 5);
    if (outNameExact) *outNameExact = nameExact;
    if (outNameHit) *outNameHit = nameHit;
    if (outArtistHit) *outArtistHit = artistHit;
    if (outRejected) *outRejected = reject;
    return score;
}

/// 抽取 LRC 头标签 [ti:xxx] / [ar:xxx]（离线文件/纯正文 LRC 常把歌名写在头里）
static NSString *LRCLRCHeaderTag(NSString *body, NSString *tag)
{
    if (!body.length) return nil;
    NSString *pat = [NSString stringWithFormat:@"\\[%@\\s*:\\s*([^\\]]{1,40})\\]", tag];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:body options:0 range:NSMakeRange(0, body.length)];
    if (m && m.numberOfRanges >= 2) {
        NSString *v = [[body substringWithRange:[m rangeAtIndex:1]]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (v.length >= 1) return v;
    }
    return nil;
}

/// 从信封头部抽取显式歌名（各镜像接口常把歌名/歌手写在 JSON 头里）
static NSString *LRCEnvelopeField(NSString *body, NSArray<NSString *> *keys)
{
    if (!body.length) return nil;
    NSUInteger headLen = MIN(body.length, 400);
    for (NSString *k in keys) {
        NSString *pat = [NSString stringWithFormat:@"\"%@\"\\s*:\\s*\"([^\"\\\\]{1,40})\"", k];
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:NULL];
        NSTextCheckingResult *m = [re firstMatchInString:body options:0 range:NSMakeRange(0, headLen)];
        if (m && m.numberOfRanges >= 2) {
            NSString *v = [[body substringWithRange:[m rangeAtIndex:1]]
                            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (v.length >= 2) return v;
        }
    }
    return nil;
}

static NSString *LRCEnvelopeSongTitle(NSString *body)
{
    return LRCEnvelopeField(body, @[@"name", @"song_name", @"song_title", @"songName", @"trackName", @"title"]);
}

static NSString *LRCEnvelopeSongArtist(NSString *body)
{
    return LRCEnvelopeField(body, @[@"artistName", @"artist", @"artists", @"singer", @"singerName", @"arName", @"author"]);
}

/// 正文里形如 [mm:ss.xx] 的时间轴行数，用于给身份不明的端点正文设最低行数门槛
static NSUInteger LRCCountTimedLines(NSString *body)
{
    if (!body.length) return 0;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[\\d{1,3}:\\d{1,2}(?:\\.\\d{1,3})?\\]" options:0 error:NULL];
    return [re matchesInString:body options:0 range:NSMakeRange(0, body.length)].count;
}

static BOOL LRCBodyBelongsToCurrent(NSString *body, NSString *url)
{
    // v1.44：归属以「已确认曲目」为准。候选曲目尚未确认时，它的歌词一律拒收，
    // 避免宿主提前拉回来的邻歌词占住内存、等确认被撤销后变成串词。
    NSString *t = gConfTitle.length ? gConfTitle : gRealTitle;
    if (![t isKindOfClass:[NSString class]] || t.length == 0) return YES;

    NSString *a = gConfTitle.length ? (gConfArtist ?: @"") : gRealArtist;

    // 信封头部显式写了歌名：若不是当前曲目，直接反向排除（邻歌 JSON 头最可靠）
    NSString *envTitle = LRCEnvelopeSongTitle(body);
    if (envTitle.length && !LRCLooseTitleMatch(envTitle, t)) return NO;
    // 信封头部显式写了歌手：同样反向排除
    NSString *envArtist = LRCEnvelopeSongArtist(body);
    if (a.length >= 2 && envArtist.length && !LRCLooseArtistMatch(envArtist, a)) return NO;

    // LRC 头标签 [ti:]/[ar:]：离线文件/纯正文常把歌名写在头里，与当前曲目不符即拒绝
    NSString *ti = LRCLRCHeaderTag(body, @"ti");
    if (ti.length && !LRCLooseTitleMatch(ti, t)) return NO;
    if (a.length >= 2) {
        NSString *ar = LRCLRCHeaderTag(body, @"ar");
        if (ar.length && !LRCLooseArtistMatch(ar, a)) return NO;
    }

    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    [keys addObject:t];
    NSString *bare = t;
    NSRange p = [bare rangeOfString:@"("];
    if (p.location != NSNotFound) bare = [bare substringToIndex:p.location];
    p = [bare rangeOfString:@"（"];
    if (p.location != NSNotFound) bare = [bare substringToIndex:p.location];
    bare = [bare stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bare.length && ![bare isEqualToString:t]) [keys addObject:bare];

    BOOL titleHit = NO;
    for (NSString *k in keys) {
        if (!k.length) continue;
        if ([body rangeOfString:k].location != NSNotFound) { titleHit = YES; break; }
        NSString *enc = [k stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet alphanumericCharacterSet]];
        if (enc.length && [url rangeOfString:enc].location != NSNotFound) { titleHit = YES; break; }
    }
    BOOL artistHit = (a.length >= 2 &&
                      ([body rangeOfString:a].location != NSNotFound ||
                       (envArtist.length && LRCLooseArtistMatch(envArtist, a))));
    if (titleHit || artistHit) {
        // 短标题（如「再见」）容易误命中，此时再要求歌手也对得上
        if (t.length < 5 && [a isKindOfClass:[NSString class]] && a.length && !artistHit) return NO;
        return YES;
    }
    // 纯正文 LRC/TTML（信封无歌名）：仅当请求 URL 的检索词携带当前歌名才放行；
    // 不再仅凭时间戳数量无条件放行，避免邻歌纯正文混进来。
    for (NSString *k in keys) {
        if (!k.length) continue;
        NSString *enc = [k stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet alphanumericCharacterSet]];
        if (enc.length && [url rangeOfString:enc].location != NSNotFound) return YES;
    }
    // 原生模式下身份不明的端点正文（QQ/网易云信封常不带歌名歌手）：曲目已稳定停留
    // 一段时间、且正文时间轴行数达标才放行；快速连切/候选抖动期间拉回来的邻歌词
    // 一律拒收。离线歌词文件已在文件层按曲目 ID 精确匹配，这里直接信任。
    BOOL offlineCurrent = ([url rangeOfString:@"Offline/metadata" options:NSCaseInsensitiveSearch].location != NSNotFound &&
                           [url rangeOfString:@"lyrics-" options:NSCaseInsensitiveSearch].location != NSNotFound);
    if (!LRCNativeMode()) return NO;
    if (offlineCurrent) return YES;
    if (!LRCIsLyricURL(url)) return NO;
    BOOL stable = (gTrackSeenAt > 0 && CFAbsoluteTimeGetCurrent() - gTrackSeenAt >= 0.8);
    return stable && LRCCountTimedLines(body) >= 12;
}

/// 按请求 URL 特征推断上游歌词源；无法可靠判断时返回 nil（状态行回退“应用内歌词”）。
static NSString *LRCSourceFromURL(NSString *url)
{
    if (![url isKindOfClass:[NSString class]] || url.length == 0) return nil;
    NSString *l = url.lowercaseString;
    if ([l hasPrefix:@"json-object"]) return nil;
    // 网易云系（官方端点 + 各三方镜像）
    if ([l containsString:@"163.com"] || [l containsString:@"163_music"] ||
        [l containsString:@"wy_song"] || [l containsString:@"netease"] ||
        [l containsString:@"kangqiovo"] || [l containsString:@"bileizhen"] ||
        [l containsString:@"source=netease"]) return @"netease";
    // QQ 音乐系（官方端点 + 三方镜像 / 加密解链端点）
    if ([l containsString:@"qq.com"] || [l containsString:@"qqmusic"] ||
        [l containsString:@"music_open_api"] || [l containsString:@"vkeys"] ||
        [l containsString:@"qmc.php"] || [l containsString:@"qq.music"]) return @"qq";
    // 酷狗音乐系
    if ([l containsString:@"kugou"] || [l containsString:@"kg_song"] ||
        [l hasSuffix:@"/kg"] || [l rangeOfString:@"kg="].location != NSNotFound) return @"kugou";
    // 汽水音乐系（含三方镜像 qishui2.php）
    if ([l containsString:@"qishui"] || [l containsString:@"douyin"]) return @"qishui";
    // 波点/酷我系
    if ([l containsString:@"kuwo"] || [l containsString:@"bodian"]) return @"bodian";
    if ([l containsString:@"lrclib"]) return @"lrclib";
    return nil;
}

/// 按正文信封特征推断上游歌词源；无法可靠判断时返回 nil。
static NSString *LRCSourceFromBody(NSString *body)
{
    if (![body isKindOfClass:[NSString class]] || body.length == 0) return nil;
    NSString *b = body.lowercaseString;
    // 聚合信封显式声明的上游 source 字段（如 {"requested":"automatic","source":"qqMusic",...}）
    if ([b containsString:@"\"source\":\"qqmusic\""]) return @"qq";
    if ([b containsString:@"\"source\":\"netease\""]) return @"netease";
    if ([b containsString:@"\"source\":\"kugou\""]) return @"kugou";
    if ([b containsString:@"\"source\":\"qishui\""]) return @"qishui";
    if ([b containsString:@"\"source\":\"bodian\""]) return @"bodian";
    // QQ 信封：{"main":{"format":"qrc",...}} / 译文字段 contentts
    if ([b containsString:@"\"main\""] && ([b containsString:@"qrc"] || [b containsString:@"contentts"])) return @"qq";
    if ([b containsString:@"contentts"]) return @"qq";
    // 网易云信封：lrc / yrc / tlyric / ytlrc 字段
    if ([b containsString:@"\"lrc\""] || [b containsString:@"\"yrc\""] ||
        [b containsString:@"tlyric"] || [b containsString:@"ytlrc"]) return @"netease";
    return nil;
}

/// 已解码成文本后的统一检查：URL 特征 / 正文特征命中其一，再确认归属本首歌后解析。
static void LRCInspectText(NSString *url, NSString *body)
{
    if (gParsingOwn) return;   // 正在解析我们自己取的词，别重复抓一遍
    if (!body.length) return;
    // 候选曲目尚未确认：宿主提前拉回的邻歌词一律拒收，避免落定被撤销后变成串词
    if (LRCTrackCandidatePending()) return;

    BOOL urlLooks = (url.length &&
                     ([url rangeOfString:@"lyric" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [url rangeOfString:@"ttml"  options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [url rangeOfString:@"lrc"   options:NSCaseInsensitiveSearch].location != NSNotFound));
    BOOL bodyLooks = ([body rangeOfString:@"<tt" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [body rangeOfString:@"\"lyric" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [body rangeOfString:@"[00:"].location != NSNotFound);

    if (!urlLooks && !bodyLooks) return;
    if (!LRCBodyBelongsToCurrent(body, url)) {
        static int rej = 0;
        if (++rej <= 12) {
            NSString *u = url.length > 110 ? [url substringToIndex:110] : url;
            LRC(@"skip 非本首歌歌词 cur=%@ url=%@", gRealTitle, u);
        }
        return;
    }

    NSString *bodyKey = [NSString stringWithFormat:@"%lu|%@",
                         (unsigned long)body.length, [body substringToIndex:MIN(80, body.length)]];
    if ([bodyKey isEqualToString:gLastBodyHash]) return;
    gLastBodyHash = bodyKey;
    gCapturedBodies++;
    LRC(@"hit#%d url=%@ bytes=%lu", gCapturedBodies,
        url.length > 160 ? [url substringToIndex:160] : url, (unsigned long)body.length);
    if (gCapturedBodies <= 6) {
        NSString *head = body.length > 160 ? [body substringToIndex:160] : body;
        LRC(@"body head: %@", [head stringByReplacingOccurrencesOfString:@"\n" withString:@"⏎"]);
    }

    // 被动拦截正文：正文信封自描述优先（{"source":"netease",...}），URL 特征只在正文
    // 沉默时兜底；纯 JSON 回调回退最近歌词端点，用完即清，避免端点泄漏到下一条无关正文。
    // 推断不出则留空，状态行回退“应用内歌词”，不编造来源。
    NSString *bodySrc = LRCSourceFromBody(body);
    NSString *urlSrc = LRCSourceFromURL(url);
    if (!urlSrc && [url.lowercaseString hasPrefix:@"json-object"] &&
        gLastReqURL.length && LRCIsLyricURL(gLastReqURL)) {
        urlSrc = LRCSourceFromURL(gLastReqURL);
    }
    gPassiveSource = bodySrc ?: urlSrc;
    gLastReqURL = nil;

    // 插件自取模式只在空词时解析，避免自取结果被并发拦截的旧体覆盖；原生模式
    // 允许后续通过归属校验的本首词替换早先可能陈旧的内存词（不锁死第一份）。
    BOOL native = LRCNativeMode();
    @try {
        if ([body rangeOfString:@"<tt" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            if (native || gTexts.count < 2) LRCTryParseTTML(body);
        }
        if (native || gTexts.count < 2) LRCTryParseLRC(body);
        if (native || gTexts.count < 2) LRCTryParseJSON(body);
        // 网易云常把制作名单写成 JSON 行（{"t":0,"c":[{"tx":"作词: …"}]}）混在 LRC 正文里，
        // LRC 正则取不到，必须再走 YRC/JSON 解析，否则前奏看不到词曲名单。
        if (native || gTexts.count < 2) LRCTryParseYRC(body);
    } @catch (NSException *e) {
        LRC(@"parse exception: %@", e.reason);
    }
    LRCExtractAuxEnvelope(body);
}

static void LRCInspectBody(NSString *url, NSData *data)
{
    if (gParsingOwn) return;   // 正在解析我们自己取的词，别重复抓一遍
    if (!data.length || data.length > 4 * 1024 * 1024) return;
    NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!body) body = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (!body.length) return;
    LRCInspectText(url, body);
}

/// 宿主内部可信来源（JS 插件返回的最终明文）：调用方已保证是当前曲目的歌词，
/// 跳过 URL/正文特征与归属判断，直接解析。
static void LRCInspectTrustedText(NSString *tag, NSString *body)
{
    if (gParsingOwn || !body.length) return;
    gCapturedBodies++;
    gPassiveSource = tag.length ? tag : gPassiveSource;
    LRC(@"hit#%d trusted=%@ bytes=%lu", gCapturedBodies, tag, (unsigned long)body.length);
    @try {
        if ([body rangeOfString:@"<tt" options:NSCaseInsensitiveSearch].location != NSNotFound)
            LRCTryParseTTML(body);
        if (gTexts.count < 2) LRCTryParseLRC(body);
        if (gTexts.count < 2) LRCTryParseJSON(body);
        if (gTexts.count < 2) LRCTryParseYRC(body);
    } @catch (NSException *e) {
        LRC(@"parse exception: %@", e.reason);
    }
    LRCExtractAuxEnvelope(body);
}

#pragma mark - 网络拦截

typedef NSURLSessionDataTask *(*DataTaskBlockIMP)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));
typedef NSURLSessionDataTask *(*DataTaskURLIMP)(id, SEL, NSURL *, void (^)(NSData *, NSURLResponse *, NSError *));

static DataTaskBlockIMP gOrigReqBlock = NULL;
static DataTaskURLIMP   gOrigURLBlock = NULL;

static NSURLSessionDataTask *LRC_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *req,
                                                     void (^completion)(NSData *, NSURLResponse *, NSError *))
{
    if (!gOrigReqBlock) return nil;
    if (!completion) return gOrigReqBlock(self, _cmd, req, completion);
    @try {
        static int loggedURLs = 0;
        NSString *u = req.URL.absoluteString;
        // 只记录歌词相关端点，歌单/推荐/专辑等无关请求不污染来源反查
        if (u.length && LRCIsLyricURL(u)) gLastReqURL = [u copy];
        if (u.length && loggedURLs < 40) {
            loggedURLs++;
            LRC(@"req#%d %@", loggedURLs, u.length > 150 ? [u substringToIndex:150] : u);
        }
    } @catch (NSException *ex) {}
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *r, NSError *e) {
        @try { if (!e) LRCInspectBody(req.URL.absoluteString ?: @"", d); } @catch (NSException *ex) {}
        completion(d, r, e);
    };
    return gOrigReqBlock(self, _cmd, req, wrapped);
}

static NSURLSessionDataTask *LRC_dataTaskWithURL(id self, SEL _cmd, NSURL *u,
                                                 void (^completion)(NSData *, NSURLResponse *, NSError *))
{
    if (!gOrigURLBlock) return nil;
    if (!completion) return gOrigURLBlock(self, _cmd, u, completion);
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *r, NSError *e) {
        @try { if (!e) LRCInspectBody(u.absoluteString ?: @"", d); } @catch (NSException *ex) {}
        completion(d, r, e);
    };
    return gOrigURLBlock(self, _cmd, u, wrapped);
}

typedef NSURLSessionDownloadTask *(*DownloadTaskBlockIMP)(id, SEL, NSURLRequest *, void (^)(NSURL *, NSURLResponse *, NSError *));
static DownloadTaskBlockIMP gOrigDownBlock = NULL;

static NSURLSessionDownloadTask *LRC_downloadTaskWithRequest(id self, SEL _cmd, NSURLRequest *req,
                                                             void (^completion)(NSURL *, NSURLResponse *, NSError *))
{
    if (!gOrigDownBlock) return nil;
    if (!completion) return gOrigDownBlock(self, _cmd, req, completion);
    void (^wrapped)(NSURL *, NSURLResponse *, NSError *) = ^(NSURL *loc, NSURLResponse *r, NSError *e) {
        @try {
            if (!e && loc) {
                NSData *d = [NSData dataWithContentsOfURL:loc options:0 error:NULL];
                if (d.length && d.length < 4 * 1024 * 1024) LRCInspectBody(req.URL.absoluteString ?: @"", d);
            }
        } @catch (NSException *ex) {}
        completion(loc, r, e);
    };
    return gOrigDownBlock(self, _cmd, req, wrapped);
}

typedef id (*JSONObjectIMP)(id, SEL, NSData *, NSJSONReadingOptions, NSError **);
static JSONObjectIMP gOrigJSONObject = NULL;

static id LRC_JSONObjectWithData(id self, SEL _cmd, NSData *data, NSJSONReadingOptions opt, NSError **err)
{
    @try {
        if (data.length > 64 && data.length < 4 * 1024 * 1024 && !gParsingOwn) {
            NSUInteger headLen = MIN((NSUInteger)256, data.length);
            NSString *head = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, headLen)]
                                                   encoding:NSUTF8StringEncoding];
            static NSArray<NSString *> *markers = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                markers = @[@"lyric", @"ttml", @"lrc", @"yrc", @"krc", @"qrc",
                            @"syncedlyrics", @"plainlyrics", @"[00:"];
            });
            BOOL maybe = NO;
            for (NSString *mk in markers) {
                if (head && [head rangeOfString:mk options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    maybe = YES; break;
                }
            }
            if (maybe) LRCInspectBody(@"json-object", data);
        }
    } @catch (NSException *ex) {}
    if (!gOrigJSONObject) return nil;
    return gOrigJSONObject(self, _cmd, data, opt, err);
}

typedef void (*ResumeIMP)(id, SEL);
static ResumeIMP gOrigResume = NULL;

// 任务启动时把请求 URL 记下来：这是摸清"歌词从哪儿来"的唯一可靠入口
static volatile int gPlayingSeen = 0;

static BOOL LRCIsLyricURL(NSString *u)
{
    static NSArray *kw = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kw = @[@"lyric", @"lrc", @"krc", @"qrc", @"ttml", @"yrc", @"subtitle", @"/sub?"];
    });
    NSString *l = u.lowercaseString;
    for (NSString *k in kw) if ([l rangeOfString:k].location != NSNotFound) return YES;
    return NO;
}

static void LRC_resume(id self, SEL _cmd)
{
    @try {
        NSURLRequest *r = [(NSURLSessionTask *)self originalRequest];
        NSString *u = r.URL.absoluteString;
        BOOL lyricish = (u.length && LRCIsLyricURL(u));
        if (lyricish) gLastReqURL = [u copy];
        if (u.length && (gPlayingSeen || lyricish)) {
            static int n = 0;
            if (n < 200) {
                n++;
                NSString *m = [r HTTPMethod];
                LRC(@"play#%d %@ %@", n, m.length ? m : @"GET",
                    u.length > 300 ? [u substringToIndex:300] : u);
            }
        }
    } @catch (NSException *e) {}
    if (gOrigResume) gOrigResume(self, _cmd);
}

typedef id (*DataInitFileIMP)(id, SEL, NSString *, NSDataReadingOptions, NSError **);
static DataInitFileIMP gOrigDataInitFile = NULL;

typedef NSData *(*ReadToEndIMP)(id, SEL);
static ReadToEndIMP gOrigReadToEnd = NULL;

typedef NSData *(*DataContentsIMP)(id, SEL, NSString *);
static DataContentsIMP gOrigDataContents = NULL;
static DataContentsIMP gOrigFMContents = NULL;

// Swift Data(contentsOf:) 走的是 URL 版初始化，不是 File 版
typedef id (*DataInitURLIMP)(id, SEL, NSURL *, NSDataReadingOptions, NSError **);
static DataInitURLIMP gOrigDataInitURL = NULL;
typedef NSData *(*DataContentsURLIMP)(id, SEL, NSURL *, NSDataReadingOptions, NSError **);
static DataContentsURLIMP gOrigDataContentsURL = NULL;

/// 已知非歌词文件：插件注册表、本地索引等，直接不进解析
static BOOL LRCPathIsNonLyric(NSString *path)
{
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return NO;
    static NSArray *deny = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        deny = @[@"registry.json", @"Plugins/registry", @"plugins/registry",
                 @"Offline/metadata/track-"];
    });
    for (NSString *k in deny)
        if ([path rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

/// 离线歌词文件名形如 lyrics-<trackID>.json；仅当 ID 对应当前曲目才放行，避免预读邻歌文件。
static BOOL LRCOfflineLyricIsCurrent(NSString *path)
{
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return YES;
    if ([path rangeOfString:@"Offline/metadata" options:NSCaseInsensitiveSearch].location == NSNotFound) return YES;
    if ([path rangeOfString:@"lyrics-" options:NSCaseInsensitiveSearch].location == NSNotFound) return NO;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"lyrics-(\\d+)"
                                                                          options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
    if (!m || m.numberOfRanges < 2) return NO;
    unsigned long long idv = [[path substringWithRange:[m rangeAtIndex:1]] longLongValue];
    return gTrackID != 0 && idv == gTrackID;
}

static void LRCInspectFile(NSString *path, NSData *d)
{
    if (!d.length || d.length > 3 * 1024 * 1024) return;
    if (gTexts.count >= 2 && !LRCNativeMode()) return;
    if (LRCPathIsNonLyric(path)) return;
    if (!LRCOfflineLyricIsCurrent(path)) return;
    LRCInspectBody(path ?: @"", d);
}

static NSData *LRC_dataWithContentsOfFile(id self, SEL _cmd, NSString *path)
{
    NSData *d = gOrigDataContents ? gOrigDataContents(self, _cmd, path) : nil;
    @try { LRCInspectFile(path, d); } @catch (NSException *e) {}
    return d;
}

static NSData *LRC_fmContentsAtPath(id self, SEL _cmd, NSString *path)
{
    NSData *d = gOrigFMContents ? gOrigFMContents(self, _cmd, path) : nil;
    @try { LRCInspectFile(path, d); } @catch (NSException *e) {}
    return d;
}

static id LRC_dataInitFile(id self, SEL _cmd, NSString *path, NSDataReadingOptions opt, NSError **err)
{
    id d = gOrigDataInitFile ? gOrigDataInitFile(self, _cmd, path, opt, err) : nil;
    @try { LRCInspectFile(path, d); } @catch (NSException *e) {}
    return d;
}

static id LRC_dataInitURL(id self, SEL _cmd, NSURL *url, NSDataReadingOptions opt, NSError **err)
{
    id d = gOrigDataInitURL ? gOrigDataInitURL(self, _cmd, url, opt, err) : nil;
    @try { LRCInspectFile(url.path, d); } @catch (NSException *e) {}
    return d;
}

static NSData *LRC_dataWithContentsURL(id self, SEL _cmd, NSURL *url, NSDataReadingOptions opt, NSError **err)
{
    NSData *d = gOrigDataContentsURL ? gOrigDataContentsURL(self, _cmd, url, opt, err) : nil;
    @try { LRCInspectFile(url.path, d); } @catch (NSException *e) {}
    return d;
}

static NSData *LRC_readToEnd(id self, SEL _cmd)
{
    NSData *d = gOrigReadToEnd ? gOrigReadToEnd(self, _cmd) : nil;
    @try {
        if (d.length > 64 && d.length < 3 * 1024 * 1024 && gTexts.count < 2)
            LRCInspectBody(@"filehandle", d);
    } @catch (NSException *e) {}
    return d;
}

typedef NSString *(*StrInitDataIMP)(id, SEL, NSData *, NSStringEncoding);
static StrInitDataIMP gOrigStrInitData = NULL;
static volatile int gInStrHook = 0;   // 重入保护，避免检查过程中再次解码形成递归

/// Coda 原生取词走 async URLSession.data(for:)，再用 String(data:encoding:) 转文本，
/// 不经过 completion-handler 钩子。这里在 Data→NSString 的统一入口补抓一次。
static NSString *LRC_strInitWithData(id self, SEL _cmd, NSData *data, NSStringEncoding enc)
{
    NSString *s = gOrigStrInitData ? gOrigStrInitData(self, _cmd, data, enc) : nil;
    @try {
        if (!gInStrHook && !gParsingOwn && data.length >= 80 &&
            data.length < 3 * 1024 * 1024 && s.length >= 40) {
            static NSArray<NSString *> *markers = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                markers = @[@"[00:", @"<tt", @"\"lyric", @"\"lrc", @"\"yrc", @"\"krc",
                            @"\"qrc", @"syncedlyrics", @"plainlyrics", @"begin=", @"[ti:", @"[ar:"];
            });
            BOOL looks = NO;
            for (NSString *mk in markers) {
                if ([s rangeOfString:mk options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    looks = YES; break;
                }
            }
            if (looks) {
                gInStrHook = 1;
                LRCInspectText(@"native-string", s);
                gInStrHook = 0;
            }
        }
    } @catch (NSException *e) {
        gInStrHook = 0;
        LRC(@"str hook exception: %@", e.reason);
    }
    return s;
}

static void LRCHookFile(void)
{
    Class strCls = NSClassFromString(@"NSString");
    SEL strSel = NSSelectorFromString(@"initWithData:encoding:");
    if (strCls && [strCls instancesRespondToSelector:strSel]) {
        Method m = class_getInstanceMethod(strCls, strSel);
        gOrigStrInitData = (StrInitDataIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_strInitWithData);
        LRC(@"hook NSString initWithData:encoding:");
    }
    Class tk = NSClassFromString(@"NSURLSessionTask");
    SEL s0 = NSSelectorFromString(@"resume");
    if (tk && [tk instancesRespondToSelector:s0]) {
        Method m = class_getInstanceMethod(tk, s0);
        gOrigResume = (ResumeIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_resume);
        LRC(@"hook NSURLSessionTask resume:");
    }
    Class dc0 = NSClassFromString(@"NSData");
    SEL s00 = NSSelectorFromString(@"initWithContentsOfFile:options:error:");
    if (dc0 && [dc0 instancesRespondToSelector:s00]) {
        Method m = class_getInstanceMethod(dc0, s00);
        gOrigDataInitFile = (DataInitFileIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_dataInitFile);
        LRC(@"hook NSData initWithContentsOfFile:options:error:");
    }
    // 离线/缓存歌词经 Data(contentsOf:) 读取，必须 hook URL 版
    SEL s00u = NSSelectorFromString(@"initWithContentsOfURL:options:error:");
    if (dc0 && [dc0 instancesRespondToSelector:s00u]) {
        Method m = class_getInstanceMethod(dc0, s00u);
        gOrigDataInitURL = (DataInitURLIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_dataInitURL);
        LRC(@"hook NSData initWithContentsOfURL:options:error:");
    }
    Class fh = NSClassFromString(@"NSFileHandle");
    SEL s01 = NSSelectorFromString(@"readDataToEndOfFile");
    if (fh && [fh instancesRespondToSelector:s01]) {
        Method m = class_getInstanceMethod(fh, s01);
        gOrigReadToEnd = (ReadToEndIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_readToEnd);
        LRC(@"hook NSFileHandle readDataToEndOfFile");
    }
    Class dc = NSClassFromString(@"NSData");
    SEL s1 = NSSelectorFromString(@"dataWithContentsOfFile:");
    if (dc && [dc respondsToSelector:s1]) {
        Method m = class_getClassMethod(dc, s1);
        gOrigDataContents = (DataContentsIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_dataWithContentsOfFile);
        LRC(@"hook NSData dataWithContentsOfFile:");
    }
    SEL s1u = NSSelectorFromString(@"dataWithContentsOfURL:options:error:");
    if (dc && [dc respondsToSelector:s1u]) {
        Method m = class_getClassMethod(dc, s1u);
        gOrigDataContentsURL = (DataContentsURLIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_dataWithContentsURL);
        LRC(@"hook NSData dataWithContentsOfURL:options:error:");
    }
    Class fm = NSClassFromString(@"NSFileManager");
    SEL s2 = NSSelectorFromString(@"contentsAtPath:");
    if (fm && [fm instancesRespondToSelector:s2]) {
        Method m = class_getInstanceMethod(fm, s2);
        gOrigFMContents = (DataContentsIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_fmContentsAtPath);
        LRC(@"hook NSFileManager contentsAtPath:");
    }
}

#pragma mark - JS 插件最终明文（JavaScriptCore）

static NSRegularExpression *LRCLyricStampRE(void)
{
    static NSRegularExpression *re = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
            @"\\[\\d{1,2}:\\d{2}(?:[.:]\\d{1,3})?\\]" options:0 error:NULL];
    });
    return re;
}

/// 评分：TTML 给高分；否则按 LRC 时间戳标记数量
static NSUInteger LRCLyricScore(NSString *s)
{
    if ([s rangeOfString:@"<tt" options:NSCaseInsensitiveSearch].location != NSNotFound)
        return 100000 + s.length;
    NSRegularExpression *re = LRCLyricStampRE();
    return [re numberOfMatchesInString:s options:0
        range:NSMakeRange(0, s.length)];
}

/// 在插件返回的对象树里递归找 LRC/TTML 明文，返回标记数最多的字符串；带深度与节点预算
static NSString *LRCLyricStringFromObject(id obj, NSInteger depth, NSInteger *budget)
{
    if (*budget <= 0 || depth > 6) return nil;
    (*budget)--;
    if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = obj;
        if (s.length < 40) return nil;
        NSUInteger score = LRCLyricScore(s);
        return score >= 2 ? s : nil;
    }
    if (![obj isKindOfClass:[NSDictionary class]] && ![obj isKindOfClass:[NSArray class]])
        return nil;
    NSArray *children = [obj isKindOfClass:[NSDictionary class]]
        ? [obj allValues] : (NSArray *)obj;
    NSString *best = nil;
    NSUInteger bestScore = 0;
    for (id child in children) {
        NSString *cand = LRCLyricStringFromObject(child, depth + 1, budget);
        if (!cand) continue;
        NSUInteger score = LRCLyricScore(cand);
        if (score > bestScore) { bestScore = score; best = cand; }
    }
    return best;
}

typedef id (*JSValueToObjectIMP)(id, SEL);
static JSValueToObjectIMP gOrigJSValueToObject = NULL;
static volatile int gInJSHook = 0;

/// JS 插件结果经 -[JSValue toObject] 转成原生对象。这里在宿主即将展示前，
/// 从结果对象里取出最终 LRC 明文（含 JS 内解密后的），补抓一次。
static id LRC_jsValueToObject(id self, SEL _cmd)
{
    id obj = gOrigJSValueToObject ? gOrigJSValueToObject(self, _cmd) : nil;
    @try {
        if (LRCNativeMode() && !gInJSHook && !gParsingOwn && gTexts.count < 2 &&
            ([obj isKindOfClass:[NSDictionary class]] || [obj isKindOfClass:[NSArray class]])) {
            BOOL maybe = NO;
            if ([obj isKindOfClass:[NSDictionary class]]) {
                for (NSString *k in obj) {
                    if (![k isKindOfClass:[NSString class]]) continue;
                    if ([k rangeOfString:@"lrc" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                        [k rangeOfString:@"lyric" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                        [k isEqualToString:@"main"]) { maybe = YES; break; }
                }
            } else {
                maybe = YES;   // 数组直接进入递归
            }
            if (maybe) {
                NSInteger budget = 400;
                NSString *lrc = LRCLyricStringFromObject(obj, 0, &budget);
                if (lrc.length >= 40) {
                    gInJSHook = 1;
                    LRCInspectTrustedText(@"js-plugin", lrc);
                    gInJSHook = 0;
                }
            }
        }
    } @catch (NSException *e) {
        gInJSHook = 0;
        LRC(@"jsvalue hook exception: %@", e.reason);
    }
    return obj;
}

static void LRCHookJSValue(void)
{
    Class jv = NSClassFromString(@"JSValue");
    SEL sel = NSSelectorFromString(@"toObject");
    if (jv && [jv instancesRespondToSelector:sel]) {
        Method m = class_getInstanceMethod(jv, sel);
        gOrigJSValueToObject = (JSValueToObjectIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_jsValueToObject);
        LRC(@"hook JSValue toObject");
    }
}

static void LRCHookSession(void)
{
    Class cls = NSClassFromString(@"NSURLSession");
    if (!cls) return;
    SEL s1 = NSSelectorFromString(@"dataTaskWithRequest:completionHandler:");
    SEL s2 = NSSelectorFromString(@"dataTaskWithURL:completionHandler:");
    if ([cls instancesRespondToSelector:s1]) {
        Method m = class_getInstanceMethod(cls, s1);
        gOrigReqBlock = (DataTaskBlockIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_dataTaskWithRequest);
        LRC(@"hook dataTaskWithRequest:completionHandler:");
    }
    if ([cls instancesRespondToSelector:s2]) {
        Method m = class_getInstanceMethod(cls, s2);
        gOrigURLBlock = (DataTaskURLIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_dataTaskWithURL);
        LRC(@"hook dataTaskWithURL:completionHandler:");
    }
    SEL s3 = NSSelectorFromString(@"downloadTaskWithRequest:completionHandler:");
    if ([cls instancesRespondToSelector:s3]) {
        Method m = class_getInstanceMethod(cls, s3);
        gOrigDownBlock = (DownloadTaskBlockIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_downloadTaskWithRequest);
        LRC(@"hook downloadTaskWithRequest:completionHandler:");
    }
    Class js = NSClassFromString(@"NSJSONSerialization");
    SEL s4 = NSSelectorFromString(@"JSONObjectWithData:options:error:");
    if (js && [js respondsToSelector:s4]) {
        Method m = class_getClassMethod(js, s4);
        gOrigJSONObject = (JSONObjectIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)LRC_JSONObjectWithData);
        LRC(@"hook NSJSONSerialization JSONObjectWithData:");
    }
}

#pragma mark - 自取歌词（公开 LRC 接口，不依赖 App 的加密通道）

static void LRCTick(void);   // 前向声明：取到词后立刻推一次
static void LRCFetchQQ(NSString *title, NSString *artist, double duration, int attempt);
static void LRCFetchBodian(NSString *title, NSString *artist, double duration, int attempt);
static void LRCFetchLRCLIB(NSString *title, NSString *artist, double duration, int attempt);
static void LRCFetchAMLL(NSString *title, NSString *artist, double duration, int attempt);
static void LRCInstallEntryOn(UIViewController *vc);

static NSTimeInterval gNECoolUntil = 0;   // 网易云 web 接口冷却
static int gNEAlt = 0;                     // 1 = 改用老接口
static BOOL LRCNetEaseCooling(void) { return CFAbsoluteTimeGetCurrent() < gNECoolUntil && !gNEAlt; }
static void LRCNetEaseBlocked(NSString *why)
{
    gFetchNote = @"网易云接口受限";
    if (!gNEAlt) {
        gNEAlt = 1;                       // 先切老接口，不放弃这一路
        LRC(@"网易云 web 接口风控(%@)，切换到老接口", why ?: @"?");
        return;
    }
    gNECoolUntil = CFAbsoluteTimeGetCurrent() + 10 * 60;
    LRC(@"网易云两套接口都被风控(%@)，10 分钟内只走 QQ/酷狗/汽水/波点", why ?: @"?");
}

static NSString *LRCURLEncode(NSString *s)
{
    static NSCharacterSet *ok = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ok = [NSCharacterSet characterSetWithCharactersInString:
              @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:ok] ?: @"";
}

static NSString *LRCLyricsCacheDir(void)
{
    static NSString *dir = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *d = @"/var/mobile/Library/CodaLockLyrics/lyrics";
        [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:NULL];
        if ([fm isWritableFileAtPath:d]) { dir = d; return; }
        // 沙盒不可写时落 Documents，与设置页同一套探测逻辑
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        NSString *alt = [docs stringByAppendingPathComponent:@"lyrics_cache"];
        [fm createDirectoryAtPath:alt withIntermediateDirectories:YES attributes:nil error:NULL];
        dir = [fm isWritableFileAtPath:alt] ? alt : nil;
        LRC(@"缓存目录=%@", dir ?: @"(不可写)");
    });
    return dir;
}

static unsigned long long LRCSeedHash(NSString *s)
{
    unsigned long long h = 1469598103934665603ULL;
    const char *b = s.UTF8String;
    for (size_t i = 0; b && b[i]; i++) { h ^= (unsigned char)b[i]; h *= 1099511628211ULL; }
    return h ? h : 1;
}

static NSString *LRCCachePath(NSString *title, NSString *artist)
{
    NSString *base = LRCLyricsCacheDir();
    if (!base) return nil;
    // 插件自取的每首歌缓存单独放 plugin/ 子目录，与原生拦截到的词不共用文件
    NSString *dir = [base stringByAppendingPathComponent:@"plugin"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *name = [NSString stringWithFormat:@"%016llx.lrc",
                      LRCSeedHash([NSString stringWithFormat:@"%@|%@", title ?: @"", artist ?: @""])];
    return [dir stringByAppendingPathComponent:name];
}

/// 繁体转简体：App 里歌手常写成「齊一」，歌词库都是「齐一」，不转就一个都对不上
static NSString *LRCToSimp(NSString *s)
{
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return s ?: @"";
    NSMutableString *m = [s mutableCopy];
    @try {
        CFStringTransform((__bridge CFMutableStringRef)m, NULL,
                          CFSTR("Traditional-Simplified"), false);
    } @catch (NSException *e) {}
    return m;
}

/// 去掉 (Live)/(伴奏)/ - xxx 这类后缀，便于检索
static NSString *LRCBareTitle(NSString *t)
{
    if (![t isKindOfClass:[NSString class]] || t.length == 0) return @"";
    NSString *s = LRCToSimp(t);
    for (NSString *sep in @[@"（", @"(", @"【", @"[", @" - ", @"－"]) {
        NSRange r = [s rangeOfString:sep];
        if (r.location != NSNotFound && r.location > 0) s = [s substringToIndex:r.location];
    }
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : t;
}

/// 括号里的别名：「劲歌. 金曲2 (情歌王)」→「情歌王」，搜索时当第二关键词
static NSString *LRCTitleAlias(NSString *t)
{
    if (![t isKindOfClass:[NSString class]] || t.length == 0) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"[（(]([^）)]{2,20})[）)]" options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
    if (!m || m.numberOfRanges < 2) return nil;
    NSString *a = LRCToSimp([t substringWithRange:[m rangeAtIndex:1]]);
    a = [a stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return a.length >= 2 ? a : nil;
}

/// 歌名比对的宽松键：繁→简、去空格和常见标点
static NSString *LRCNameKey(NSString *t)
{
    if (![t isKindOfClass:[NSString class]]) return @"";
    NSString *s = LRCToSimp(t);
    NSCharacterSet *drop = [NSCharacterSet characterSetWithCharactersInString:@" .·-－_、，,。!！?？'’\""];
    return [[s componentsSeparatedByCharactersInSet:drop] componentsJoinedByString:@""];
}

/// 歌手名归一：去掉括号补充说明与各种分隔符，便于「庄东茹（豆芽鱼）」对上「庄东茹」
static NSString *LRCArtistCore(NSString *s)
{
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    NSString *t = LRCToSimp(s);
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"[\\(（\\[【][^\\)）\\]】]*[\\)）\\]】]" options:0 error:NULL];
    if (re) t = [re stringByReplacingMatchesInString:t options:0
                                                   range:NSMakeRange(0, t.length) withTemplate:@""];
    static NSArray *seps = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seps = @[@"、", @"/", @"&", @",", @"，", @" ", @"·"]; });
    for (NSString *sp in seps) t = [t stringByReplacingOccurrencesOfString:sp withString:@""];
    return [t lowercaseString];
}

#pragma mark - v1.44 曲目确认 / 提交归属

/// 有候选但还没落定：这段时间冻结出词，避免把上一首的句子顶到新曲目上
static BOOL LRCTrackCandidatePending(void)
{
    return (gCandID != 0 && gCandID != gTrackID);
}

/// 确认切换到某一首：只有确认之后才清词、换代、允许新结果提交
static void LRCAcceptTrack(unsigned long long hid, NSString *title, NSString *artist)
{
    if (hid == 0 || hid == gTrackID) return;
    if (gTexts.count >= 2) LRC(@"换歌，清空旧歌词 new=%@", title ?: @"");
    if (title.length) gRealTitle = title;
    if (artist) gRealArtist = artist;
    LRCResetLyrics();
    gFetching = 0;
    gFetchKey = nil;
    gFetchCount = 0;
    gFetchAt = 0;
    gParsingOwn = 0;
    gWinnerOwn = 0;
    gOwnTag = nil;
    gNativeFallback = 0;
    gLastActive = -1;
    gLastShown = nil;
    gLastBodyHash = nil;
    gTrackID = hid;
    gTrackGen++;
    gTrackSeenAt = CFAbsoluteTimeGetCurrent();
    gLastAcceptAt = gTrackSeenAt;
    gConfTitle = title;
    gConfArtist = artist;
    gCandID = 0; gCandHits = 0; gCandAt = 0; gCandTitle = nil; gCandArtist = nil;
    gTextsOwnerID = 0;
    LRC(@"track id=%llu title=%@ artist=%@ gen=%d", gTrackID, title ?: @"", artist ?: @"", gTrackGen);
}

/// 请求归属校验：代际 + 「已确认曲目」双向比对。
/// 旧版只比 gFetchGen != gTrackGen，一旦换歌后又有新取词发起，gFetchGen 会被刷成新值，
/// 晚到的邻歌结果就能合法通过——这是日志里 16:02:01 那套 68 行词混进海阔天空的直接原因。
static BOOL LRCStaleFor(NSString *title, NSString *artist)
{
    if (gFetchGen != gTrackGen) return YES;
    if (!gConfTitle.length || !title.length) return NO;
    if (![LRCNameKey(title) isEqualToString:LRCNameKey(gConfTitle)]) return YES;
    NSString *a1 = LRCArtistCore(artist ?: @"");    NSString *a2 = LRCArtistCore(gConfArtist ?: @"");
    if (a1.length && a2.length && ![a1 isEqualToString:a2] &&
        ![a1 containsString:a2] && ![a2 containsString:a1]) return YES;
    return NO;
}

static BOOL LRCLoadCache(NSString *title, NSString *artist)
{
    @try {
        NSString *p = LRCCachePath(LRCBareTitle(title), artist);
        if (!p) return NO;
        NSString *txt = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        if (txt.length < 40) return NO;
        // 侧车文件记录缓存歌词的原始来源（qq/netease/kugou/qishui/bodian），便于显示「QQ音乐缓存」
        NSString *side = [[p stringByDeletingPathExtension] stringByAppendingPathExtension:@"src"];
        NSString *origin = [NSString stringWithContentsOfFile:side encoding:NSUTF8StringEncoding error:NULL];
        origin = [origin stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // 显式选定来源时，其他来源的缓存不直接命中，回到选定源重新检索，避免跳源
        if (LRCIsExplicitSource() && origin.length && ![origin isEqualToString:gPrefSource]) {
            LRC(@"显式来源 %@ 跳过他源缓存(origin=%@)，重新检索", gPrefSource, origin);
            return NO;
        }
        LRCResetLyrics();
        gParsingOwn = 1;
        gOwnTag = origin.length ? [origin stringByAppendingString:@"-cache"] : @"cache";
        LRCTryParseLRC(txt);
        LRCTryParseYRC(txt);
        gParsingOwn = 0; gOwnTag = nil;
        if (gTexts.count >= 2) {
            NSString *base = [p stringByDeletingPathExtension];
            NSDictionary *auxTr = LRCParseAuxBody([NSString stringWithContentsOfFile:[base stringByAppendingPathExtension:@"trc"]
                                                                           encoding:NSUTF8StringEncoding error:NULL]);
            LRCMergeAux(auxTr);
            LRC(@"lyrics from cache %@ origin=%@ lines=%lu", p.lastPathComponent, origin.length ? origin : @"unknown", (unsigned long)gTexts.count);
            return YES;
        }
    } @catch (NSException *e) {}
    return NO;
}

static void LRCSaveCache(NSString *title, NSString *artist, NSString *lrc, NSString *origin)
{
    @try {
        NSString *p = LRCCachePath(LRCBareTitle(title), artist);
        if (!p) return;
        if (lrc.length) [lrc writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSString *side = [[p stringByDeletingPathExtension] stringByAppendingPathExtension:@"src"];
        if (origin.length) [origin writeToFile:side atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } @catch (NSException *e) {}
}

/// 翻译随词一并落缓存：.trc 中文翻译 LRC；无内容则删除旧文件
static void LRCSaveAuxCache(NSString *title, NSString *artist)
{
    @try {
        NSString *p = LRCCachePath(LRCBareTitle(title), artist);
        if (!p) return;
        NSArray<NSNumber *> *ts; NSArray<NSString *> *tr;
        @synchronized ([NSNull null]) { ts = [gTimes copy]; tr = [gTrans copy]; }
        NSMutableString *trc = [NSMutableString string];
        for (NSUInteger i = 0; i < ts.count; i++) {
            double t = ts[i].doubleValue;
            NSString *trLine = (i < tr.count) ? tr[i] : @"";
            if (trLine.length) [trc appendFormat:@"[%02d:%05.2f]%@\n", (int)(t / 60), fmod(t, 60), trLine];
        }
        NSString *trcPath = [[p stringByDeletingPathExtension] stringByAppendingPathExtension:@"trc"];
        if (trc.length) [trc writeToFile:trcPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        else [[NSFileManager defaultManager] removeItemAtPath:trcPath error:NULL];
    } @catch (NSException *e) {}
}

static void LRCRemoveCacheFile(NSString *title, NSString *artist)
{
    @try {
        NSString *p = LRCCachePath(LRCBareTitle(title), artist);
        if (!p) return;
        [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];
        NSString *base = [p stringByDeletingPathExtension];
        // rom 为旧版音译侧车，已弃用；清缓存时一并清理历史遗留
        for (NSString *ext in @[@"src", @"trc", @"rom"])
            [[NSFileManager defaultManager] removeItemAtPath:[base stringByAppendingPathExtension:ext] error:NULL];
    } @catch (NSException *e) {}
}

static NSString *const LRCSafariUA = @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_4 like Mac OS X) AppleWebKit/605.1.15 (Gecko) Mobile/15E148";

/// 直接调用原始实现发请求，避免被我们自己的 NSURLSession hook 再包一层
static void LRCRequestH(NSString *urlStr, NSString *referer, NSString *ua,
                       void (^done)(NSData *d, NSInteger code, NSString *err))
{
    @try {
        NSURL *u = [NSURL URLWithString:urlStr];
        if (!u) { done(nil, -1, @"bad url"); return; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
        req.timeoutInterval = 8;
        [req setValue:(referer.length ? referer : @"https://music.163.com/") forHTTPHeaderField:@"Referer"];
        [req setValue:(ua.length ? ua : LRCSafariUA) forHTTPHeaderField:@"User-Agent"];
        // 锁屏/切后台时 App 会被挂起，申请一小段后台时间把请求跑完
        __block id bgTok = nil;
        Class appCls = NSClassFromString(@"UIApplication");
        id app = appCls ? [appCls performSelector:@selector(sharedApplication)] : nil;
        if (app && [app respondsToSelector:@selector(beginBackgroundTaskWithExpirationHandler:)]) {
            void (^exp)(void) = ^{ LRC(@"bg task expired"); };
            SEL bs = NSSelectorFromString(@"beginBackgroundTaskWithExpirationHandler:");
            NSMethodSignature *sig = [app methodSignatureForSelector:bs];
            if (sig) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:app]; [inv setSelector:bs];
                [inv setArgument:&exp atIndex:2]; [inv invoke];
                NSUInteger t = 0; [inv getReturnValue:&t];
                if (t != 0 && t != NSUIntegerMax) bgTok = @(t);
            }
        }
        void (^endBg)(void) = ^{
            if (!bgTok) return;
            SEL es = NSSelectorFromString(@"endBackgroundTask:");
            NSUInteger t = (NSUInteger)[bgTok unsignedLongLongValue];
            NSMethodSignature *sig = [app methodSignatureForSelector:es];
            if (sig) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:app]; [inv setSelector:es];
                [inv setArgument:&t atIndex:2]; [inv invoke];
            }
            bgTok = nil;
        };
        NSURLSession *ss = [NSURLSession sharedSession];
        SEL sel = NSSelectorFromString(@"dataTaskWithRequest:completionHandler:");
        void (^cb)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *r, NSError *e) {
            @try { endBg(); } @catch (NSException *x) {}
            NSInteger code = -1;
            if ([r isKindOfClass:[NSHTTPURLResponse class]]) code = [(NSHTTPURLResponse *)r statusCode];
            @try {
                int prev = gParsingOwn;
                gParsingOwn = 1;           // 自己取的数据，别被自己的抓包 hook 再解析一遍
                done(d, code, e ? e.localizedDescription : nil);
                gParsingOwn = prev;
            } @catch (NSException *ex) {
                LRC(@"request callback exception: %@", ex.reason);
            }
        };
        NSURLSessionDataTask *task = gOrigReqBlock ? gOrigReqBlock(ss, sel, req, cb)
                                                   : [ss dataTaskWithRequest:req completionHandler:cb];
        [task resume];
    } @catch (NSException *e) {
        done(nil, -1, e.reason);
    }
}

static void LRCRequest(NSString *urlStr, void (^done)(NSData *d, NSInteger code, NSString *err))
{
    LRCRequestH(urlStr, @"https://music.163.com/", LRCSafariUA, done);
}

/// 波点/酷我新后端需要带设备头（plat/channel/ver/devid/qimei36…），单独构造请求。
/// devid 进程内固定一个 UUID 即可，服务端只做设备标识，不要求持久化。
static NSString *LRCBodianDevid(void)
{
    static NSString *devid = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ devid = [[NSUUID UUID] UUIDString]; });
    return devid;
}

static void LRCRequestBodian(NSString *urlStr, void (^done)(NSData *d, NSInteger code, NSString *err))
{
    @try {
        NSURL *u = [NSURL URLWithString:urlStr];
        if (!u) { done(nil, -1, @"bad url"); return; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
        req.timeoutInterval = 8;
        [req setValue:@"win" forHTTPHeaderField:@"plat"];
        [req setValue:@"W1" forHTTPHeaderField:@"channel"];
        [req setValue:@"1.1.7" forHTTPHeaderField:@"ver"];
        [req setValue:@"13" forHTTPHeaderField:@"svrver"];
        [req setValue:@"application/json" forHTTPHeaderField:@"api-ver"];
        [req setValue:@"Windows" forHTTPHeaderField:@"brand"];
        [req setValue:@"wifi" forHTTPHeaderField:@"net"];
        [req setValue:LRCBodianDevid() forHTTPHeaderField:@"devid"];
        [req setValue:LRCBodianDevid() forHTTPHeaderField:@"qimei36"];
        [req setValue:@"Dart/3.3 (dart:io)" forHTTPHeaderField:@"User-Agent"];
        NSURLSession *ss = [NSURLSession sharedSession];
        NSURLSessionDataTask *task = [ss dataTaskWithRequest:req completionHandler:
            ^(NSData *d, NSURLResponse *r, NSError *e) {
                NSInteger code = -1;
                if ([r isKindOfClass:[NSHTTPURLResponse class]]) code = [(NSHTTPURLResponse *)r statusCode];
                done(d, code, e ? e.localizedDescription : nil);
            }];
        [task resume];
    } @catch (NSException *e) { done(nil, -1, e.reason); }
}

/// 本路取词放弃：记录原因并释放取词忙标记（自动模式下其他源并行兜底）
static void LRCNoLyric(NSString *note)
{
    gFetchNote = note;
    gFetching = 0;
}

/// 第二来源：QQ 音乐（搜索结果带 interval 时长，歌词是标准 LRC，版权库和网易云互补）
static void LRCQQSmartbox(NSString *q, NSString *bare, NSString *alias,
                          NSString *title, NSString *artist, double duration, int attempt, BOOL allowAlias);

/// 酷狗音乐：公开搜索 → 歌词候选 → KRC 下载解密；正文逐句时间轴，翻译按行对齐
static void LRCFetchKugou(NSString *title, NSString *artist, double duration, int attempt);

/// 清洗 QQ 备用翻译 LRC：去掉头标签、假名注释、占位行与模型署名行
static NSString *LRCQQCleanTransBody(NSString *raw)
{
    NSMutableString *out = [NSMutableString string];
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return out;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"\\[(\\d{1,3}):(\\d{1,2}(?:\\.\\d{1,3})?)\\](.*)" options:0 error:NULL];
    for (NSString *ln in [raw componentsSeparatedByString:@"\n"]) {
        NSString *t = [ln stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length == 0) continue;
        if ([t hasPrefix:@"[ti:"] || [t hasPrefix:@"[ar:"] || [t hasPrefix:@"[al:"] ||
            [t hasPrefix:@"[by:"] || [t hasPrefix:@"[offset:"] || [t hasPrefix:@"[kana:"]) continue;
        NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
        if (!m) continue;
        NSString *txt = [[t substringWithRange:[m rangeAtIndex:3]] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (txt.length == 0 || [txt isEqualToString:@"//"]) continue;
        if ([txt containsString:@"歌词翻译由"] || [txt containsString:@"大模型"] || [txt containsString:@"AI翻译"]) continue;
        [out appendFormat:@"%@\n", t];
    }
    return out;
}

// MARK: - QQ QRC 私有变体 3DES（Brad Conte 手写 DES，标准库不可解，须逐字移植）

typedef unsigned char qdes_byte;
typedef unsigned int  qdes_word;
enum { QDES_ENCRYPT = 1, QDES_DECRYPT = 0 };

#define QDES_BITNUM(a, b, c) (((a[(b) / 32 * 4 + 3 - (b) % 32 / 8] >> (7 - (b % 8))) & 0x01) << (c))
#define QDES_BITNUMINTR(a, b, c) ((((a) >> (31 - (b))) & 0x00000001) << (c))
#define QDES_BITNUMINTL(a, b, c) ((((a) << (b)) & 0x80000000) >> (c))
#define QDES_SBOXBIT(a) (((a)&0x20) | (((a)&0x1f) >> 1) | (((a)&0x01) << 4))

static const qdes_byte qdes_sbox1[64] = {
    14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
    0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
    4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
    15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13};
static const qdes_byte qdes_sbox2[64] = {
    15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
    3, 13, 4, 7, 15, 2, 8, 15, 12, 0, 1, 10, 6, 9, 11, 5,
    0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
    13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9};
static const qdes_byte qdes_sbox3[64] = {
    10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
    13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
    13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
    1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12};
static const qdes_byte qdes_sbox4[64] = {
    7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
    13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
    10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
    3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14};
static const qdes_byte qdes_sbox5[64] = {
    2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
    14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
    4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
    11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3};
static const qdes_byte qdes_sbox6[64] = {
    12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
    10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
    9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
    4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13};
static const qdes_byte qdes_sbox7[64] = {
    4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
    13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
    1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
    6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12};
static const qdes_byte qdes_sbox8[64] = {
    13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
    1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
    7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
    2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11};

static void qdes_IP(qdes_word state[], const qdes_byte in[])
{
    state[0] = QDES_BITNUM(in, 57, 31) | QDES_BITNUM(in, 49, 30) | QDES_BITNUM(in, 41, 29) | QDES_BITNUM(in, 33, 28) |
               QDES_BITNUM(in, 25, 27) | QDES_BITNUM(in, 17, 26) | QDES_BITNUM(in, 9, 25) | QDES_BITNUM(in, 1, 24) |
               QDES_BITNUM(in, 59, 23) | QDES_BITNUM(in, 51, 22) | QDES_BITNUM(in, 43, 21) | QDES_BITNUM(in, 35, 20) |
               QDES_BITNUM(in, 27, 19) | QDES_BITNUM(in, 19, 18) | QDES_BITNUM(in, 11, 17) | QDES_BITNUM(in, 3, 16) |
               QDES_BITNUM(in, 61, 15) | QDES_BITNUM(in, 53, 14) | QDES_BITNUM(in, 45, 13) | QDES_BITNUM(in, 37, 12) |
               QDES_BITNUM(in, 29, 11) | QDES_BITNUM(in, 21, 10) | QDES_BITNUM(in, 13, 9) | QDES_BITNUM(in, 5, 8) |
               QDES_BITNUM(in, 63, 7) | QDES_BITNUM(in, 55, 6) | QDES_BITNUM(in, 47, 5) | QDES_BITNUM(in, 39, 4) |
               QDES_BITNUM(in, 31, 3) | QDES_BITNUM(in, 23, 2) | QDES_BITNUM(in, 15, 1) | QDES_BITNUM(in, 7, 0);
    state[1] = QDES_BITNUM(in, 56, 31) | QDES_BITNUM(in, 48, 30) | QDES_BITNUM(in, 40, 29) | QDES_BITNUM(in, 32, 28) |
               QDES_BITNUM(in, 24, 27) | QDES_BITNUM(in, 16, 26) | QDES_BITNUM(in, 8, 25) | QDES_BITNUM(in, 0, 24) |
               QDES_BITNUM(in, 58, 23) | QDES_BITNUM(in, 50, 22) | QDES_BITNUM(in, 42, 21) | QDES_BITNUM(in, 34, 20) |
               QDES_BITNUM(in, 26, 19) | QDES_BITNUM(in, 18, 18) | QDES_BITNUM(in, 10, 17) | QDES_BITNUM(in, 2, 16) |
               QDES_BITNUM(in, 60, 15) | QDES_BITNUM(in, 52, 14) | QDES_BITNUM(in, 44, 13) | QDES_BITNUM(in, 36, 12) |
               QDES_BITNUM(in, 28, 11) | QDES_BITNUM(in, 20, 10) | QDES_BITNUM(in, 12, 9) | QDES_BITNUM(in, 4, 8) |
               QDES_BITNUM(in, 62, 7) | QDES_BITNUM(in, 54, 6) | QDES_BITNUM(in, 46, 5) | QDES_BITNUM(in, 38, 4) |
               QDES_BITNUM(in, 30, 3) | QDES_BITNUM(in, 22, 2) | QDES_BITNUM(in, 14, 1) | QDES_BITNUM(in, 6, 0);
}

static void qdes_InvIP(qdes_word state[], qdes_byte in[])
{
    in[3] = QDES_BITNUMINTR(state[1], 7, 7) | QDES_BITNUMINTR(state[0], 7, 6) | QDES_BITNUMINTR(state[1], 15, 5) |
            QDES_BITNUMINTR(state[0], 15, 4) | QDES_BITNUMINTR(state[1], 23, 3) | QDES_BITNUMINTR(state[0], 23, 2) |
            QDES_BITNUMINTR(state[1], 31, 1) | QDES_BITNUMINTR(state[0], 31, 0);
    in[2] = QDES_BITNUMINTR(state[1], 6, 7) | QDES_BITNUMINTR(state[0], 6, 6) | QDES_BITNUMINTR(state[1], 14, 5) |
            QDES_BITNUMINTR(state[0], 14, 4) | QDES_BITNUMINTR(state[1], 22, 3) | QDES_BITNUMINTR(state[0], 22, 2) |
            QDES_BITNUMINTR(state[1], 30, 1) | QDES_BITNUMINTR(state[0], 30, 0);
    in[1] = QDES_BITNUMINTR(state[1], 5, 7) | QDES_BITNUMINTR(state[0], 5, 6) | QDES_BITNUMINTR(state[1], 13, 5) |
            QDES_BITNUMINTR(state[0], 13, 4) | QDES_BITNUMINTR(state[1], 21, 3) | QDES_BITNUMINTR(state[0], 21, 2) |
            QDES_BITNUMINTR(state[1], 29, 1) | QDES_BITNUMINTR(state[0], 29, 0);
    in[0] = QDES_BITNUMINTR(state[1], 4, 7) | QDES_BITNUMINTR(state[0], 4, 6) | QDES_BITNUMINTR(state[1], 12, 5) |
            QDES_BITNUMINTR(state[0], 12, 4) | QDES_BITNUMINTR(state[1], 20, 3) | QDES_BITNUMINTR(state[0], 20, 2) |
            QDES_BITNUMINTR(state[1], 28, 1) | QDES_BITNUMINTR(state[0], 28, 0);
    in[7] = QDES_BITNUMINTR(state[1], 3, 7) | QDES_BITNUMINTR(state[0], 3, 6) | QDES_BITNUMINTR(state[1], 11, 5) |
            QDES_BITNUMINTR(state[0], 11, 4) | QDES_BITNUMINTR(state[1], 19, 3) | QDES_BITNUMINTR(state[0], 19, 2) |
            QDES_BITNUMINTR(state[1], 27, 1) | QDES_BITNUMINTR(state[0], 27, 0);
    in[6] = QDES_BITNUMINTR(state[1], 2, 7) | QDES_BITNUMINTR(state[0], 2, 6) | QDES_BITNUMINTR(state[1], 10, 5) |
            QDES_BITNUMINTR(state[0], 10, 4) | QDES_BITNUMINTR(state[1], 18, 3) | QDES_BITNUMINTR(state[0], 18, 2) |
            QDES_BITNUMINTR(state[1], 26, 1) | QDES_BITNUMINTR(state[0], 26, 0);
    in[5] = QDES_BITNUMINTR(state[1], 1, 7) | QDES_BITNUMINTR(state[0], 1, 6) | QDES_BITNUMINTR(state[1], 9, 5) |
            QDES_BITNUMINTR(state[0], 9, 4) | QDES_BITNUMINTR(state[1], 17, 3) | QDES_BITNUMINTR(state[0], 17, 2) |
            QDES_BITNUMINTR(state[1], 25, 1) | QDES_BITNUMINTR(state[0], 25, 0);
    in[4] = QDES_BITNUMINTR(state[1], 0, 7) | QDES_BITNUMINTR(state[0], 0, 6) | QDES_BITNUMINTR(state[1], 8, 5) |
            QDES_BITNUMINTR(state[0], 8, 4) | QDES_BITNUMINTR(state[1], 16, 3) | QDES_BITNUMINTR(state[0], 16, 2) |
            QDES_BITNUMINTR(state[1], 24, 1) | QDES_BITNUMINTR(state[0], 24, 0);
}

static qdes_word qdes_F(qdes_word state, const qdes_byte key[])
{
    qdes_byte lrgstate[6];
    qdes_word t1, t2;
    t1 = QDES_BITNUMINTL(state, 31, 0) | ((state & 0xf0000000) >> 1) | QDES_BITNUMINTL(state, 4, 5) |
         QDES_BITNUMINTL(state, 3, 6) | ((state & 0x0f000000) >> 3) | QDES_BITNUMINTL(state, 8, 11) |
         QDES_BITNUMINTL(state, 7, 12) | ((state & 0x00f00000) >> 5) | QDES_BITNUMINTL(state, 12, 17) |
         QDES_BITNUMINTL(state, 11, 18) | ((state & 0x000f0000) >> 7) | QDES_BITNUMINTL(state, 16, 23);
    t2 = QDES_BITNUMINTL(state, 15, 0) | ((state & 0x0000f000) << 15) | QDES_BITNUMINTL(state, 20, 5) |
         QDES_BITNUMINTL(state, 19, 6) | ((state & 0x00000f00) << 13) | QDES_BITNUMINTL(state, 24, 11) |
         QDES_BITNUMINTL(state, 23, 12) | ((state & 0x000000f0) << 11) | QDES_BITNUMINTL(state, 28, 17) |
         QDES_BITNUMINTL(state, 27, 18) | ((state & 0x0000000f) << 9) | QDES_BITNUMINTL(state, 0, 23);
    lrgstate[0] = (t1 >> 24) & 0xff; lrgstate[1] = (t1 >> 16) & 0xff; lrgstate[2] = (t1 >> 8) & 0xff;
    lrgstate[3] = (t2 >> 24) & 0xff; lrgstate[4] = (t2 >> 16) & 0xff; lrgstate[5] = (t2 >> 8) & 0xff;
    lrgstate[0] ^= key[0]; lrgstate[1] ^= key[1]; lrgstate[2] ^= key[2];
    lrgstate[3] ^= key[3]; lrgstate[4] ^= key[4]; lrgstate[5] ^= key[5];
    state = (qdes_word)((qdes_sbox1[QDES_SBOXBIT(lrgstate[0] >> 2)] << 28) |
             (qdes_sbox2[QDES_SBOXBIT(((lrgstate[0] & 0x03) << 4) | (lrgstate[1] >> 4))] << 24) |
             (qdes_sbox3[QDES_SBOXBIT(((lrgstate[1] & 0x0f) << 2) | (lrgstate[2] >> 6))] << 20) |
             (qdes_sbox4[QDES_SBOXBIT(lrgstate[2] & 0x3f)] << 16) |
             (qdes_sbox5[QDES_SBOXBIT(lrgstate[3] >> 2)] << 12) |
             (qdes_sbox6[QDES_SBOXBIT(((lrgstate[3] & 0x03) << 4) | (lrgstate[4] >> 4))] << 8) |
             (qdes_sbox7[QDES_SBOXBIT(((lrgstate[4] & 0x0f) << 2) | (lrgstate[5] >> 6))] << 4) |
             qdes_sbox8[QDES_SBOXBIT(lrgstate[5] & 0x3f)]);
    state = QDES_BITNUMINTL(state, 15, 0) | QDES_BITNUMINTL(state, 6, 1) | QDES_BITNUMINTL(state, 19, 2) |
            QDES_BITNUMINTL(state, 20, 3) | QDES_BITNUMINTL(state, 28, 4) | QDES_BITNUMINTL(state, 11, 5) |
            QDES_BITNUMINTL(state, 27, 6) | QDES_BITNUMINTL(state, 16, 7) | QDES_BITNUMINTL(state, 0, 8) |
            QDES_BITNUMINTL(state, 14, 9) | QDES_BITNUMINTL(state, 22, 10) | QDES_BITNUMINTL(state, 25, 11) |
            QDES_BITNUMINTL(state, 4, 12) | QDES_BITNUMINTL(state, 17, 13) | QDES_BITNUMINTL(state, 30, 14) |
            QDES_BITNUMINTL(state, 9, 15) | QDES_BITNUMINTL(state, 1, 16) | QDES_BITNUMINTL(state, 7, 17) |
            QDES_BITNUMINTL(state, 23, 18) | QDES_BITNUMINTL(state, 13, 19) | QDES_BITNUMINTL(state, 31, 20) |
            QDES_BITNUMINTL(state, 26, 21) | QDES_BITNUMINTL(state, 2, 22) | QDES_BITNUMINTL(state, 8, 23) |
            QDES_BITNUMINTL(state, 18, 24) | QDES_BITNUMINTL(state, 12, 25) | QDES_BITNUMINTL(state, 29, 26) |
            QDES_BITNUMINTL(state, 5, 27) | QDES_BITNUMINTL(state, 21, 28) | QDES_BITNUMINTL(state, 10, 29) |
            QDES_BITNUMINTL(state, 3, 30) | QDES_BITNUMINTL(state, 24, 31);
    return state;
}

static void qdes_key_setup(const qdes_byte key[], qdes_byte schedule[][6], int mode)
{
    qdes_word i, j, to_gen, C, D;
    const qdes_word krs[16] = {1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1};
    const qdes_word kpc[28] = {56, 48, 40, 32, 24, 16, 8, 0, 57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35};
    const qdes_word kpd[28] = {62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 60, 52, 44, 36, 28, 20, 12, 4, 27, 19, 11, 3};
    const qdes_word kcomp[48] = {13, 16, 10, 23, 0, 4, 2, 27, 14, 5, 20, 9, 22, 18, 11, 3, 25, 7, 15, 6, 26, 19, 12, 1,
        40, 51, 30, 36, 46, 54, 29, 39, 50, 44, 32, 47, 43, 48, 38, 55, 33, 52, 45, 41, 49, 35, 28, 31};
    for (i = 0, j = 31, C = 0; i < 28; ++i, --j) C |= QDES_BITNUM(key, kpc[i], j);
    for (i = 0, j = 31, D = 0; i < 28; ++i, --j) D |= QDES_BITNUM(key, kpd[i], j);
    for (i = 0; i < 16; ++i) {
        C = ((C << krs[i]) | (C >> (28 - krs[i]))) & 0xfffffff0;
        D = ((D << krs[i]) | (D >> (28 - krs[i]))) & 0xfffffff0;
        to_gen = (mode == QDES_DECRYPT) ? 15 - i : i;
        for (j = 0; j < 6; ++j) schedule[to_gen][j] = 0;
        for (j = 0; j < 24; ++j) schedule[to_gen][j / 8] |= QDES_BITNUMINTR(C, kcomp[j], 7 - (j % 8));
        for (; j < 48; ++j) schedule[to_gen][j / 8] |= QDES_BITNUMINTR(D, kcomp[j] - 27, 7 - (j % 8));
    }
}

static void qdes_crypt(const qdes_byte in[], qdes_byte out[], const qdes_byte key[][6])
{
    qdes_word state[2], idx, t;
    qdes_IP(state, in);
    for (idx = 0; idx < 15; ++idx) {
        t = state[1];
        state[1] = qdes_F(state[1], key[idx]) ^ state[0];
        state[0] = t;
    }
    state[0] = qdes_F(state[1], key[15]) ^ state[0];
    qdes_InvIP(state, out);
}

static void qdes_three_key_setup(const qdes_byte key[], qdes_byte schedule[][16][6], int mode)
{
    if (mode == QDES_ENCRYPT) {
        qdes_key_setup(&key[0], schedule[0], mode);
        qdes_key_setup(&key[8], schedule[1], QDES_DECRYPT);
        qdes_key_setup(&key[16], schedule[2], mode);
    } else {
        qdes_key_setup(&key[16], schedule[0], mode);
        qdes_key_setup(&key[8], schedule[1], QDES_ENCRYPT);
        qdes_key_setup(&key[0], schedule[2], mode);
    }
}

static void qdes_three_crypt(const qdes_byte in[], qdes_byte out[], const qdes_byte key[][16][6])
{
    qdes_crypt(in, out, key[0]);
    qdes_crypt(out, out, key[1]);
    qdes_crypt(out, out, key[2]);
}

/// 十六进制串 → 字节
static NSData *LRCQQHexDecode(NSString *hex)
{
    NSString *h = [hex lowercaseString];
    NSUInteger n = h.length / 2;
    if (n == 0) return [NSData data];
    NSMutableData *out = [NSMutableData dataWithLength:n];
    unsigned char *op = out.mutableBytes;
    for (NSUInteger i = 0; i < n; ++i) {
        unichar a = [h characterAtIndex:i * 2], b = [h characterAtIndex:i * 2 + 1];
        int hi = (a >= 'a') ? a - 'a' + 10 : a - '0';
        int lo = (b >= 'a') ? b - 'a' + 10 : b - '0';
        op[i] = (qdes_byte)(hi * 16 + lo);
    }
    return out;
}

/// QRC 私有变体 3DES 解密 + zlib 解压 → UTF-8 明文
static NSString *LRCQQQRCUnwrap(NSString *hex)
{
    if (![hex isKindOfClass:[NSString class]] || hex.length < 16) return nil;
    NSData *ct = LRCQQHexDecode(hex);
    if (ct.length < 8 || ct.length % 8 != 0) return nil;
    static const qdes_byte qqKey[24] = {
        '!', '@', '#', ')', '(', '*', '$', '%', '1', '2', '3', 'Z', 'X', 'C', '!', '@',
        '!', '@', '#', ')', '(', 'N', 'H', 'L'};
    qdes_byte schedule[3][16][6];
    qdes_three_key_setup(qqKey, schedule, QDES_DECRYPT);
    NSMutableData *pt = [NSMutableData dataWithLength:ct.length];
    const unsigned char *cp = ct.bytes;
    unsigned char *pp = pt.mutableBytes;
    for (NSUInteger i = 0; i < ct.length; i += 8) {
        qdes_byte t8[8];
        qdes_three_crypt(cp + i, t8, schedule);
        memcpy(pp + i, t8, 8);
    }
    NSMutableData *out = [NSMutableData dataWithLength:pt.length * 16];
    uLongf outLen = out.length;
    int rc = uncompress(out.mutableBytes, &outLen, pt.bytes, (uLongf)pt.length);
    if (rc != Z_OK) {
        out.length = pt.length * 32; outLen = out.length;
        rc = uncompress(out.mutableBytes, &outLen, pt.bytes, (uLongf)pt.length);
    }
    if (rc != Z_OK) { LRC(@"qq qrc inflate rc=%d", rc); return nil; }
    out.length = outLen;
    return [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
}

/// 从解密后的 QRC XML 抽取逐字正文（LyricContent），剥掉头标签与假名行，保留 [起,止] 行
static NSString *LRCQQQRCBody(NSString *plain)
{
    if (![plain isKindOfClass:[NSString class]] || plain.length < 20) return nil;
    NSRegularExpression *reXml = [NSRegularExpression regularExpressionWithPattern:
        @"LyricContent=\"(.*?)\"" options:NSRegularExpressionDotMatchesLineSeparators error:NULL];
    NSTextCheckingResult *m = [reXml firstMatchInString:plain options:0 range:NSMakeRange(0, plain.length)];
    if (!m) return nil;
    NSString *body = [plain substringWithRange:[m rangeAtIndex:1]];
    body = [body stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    body = [body stringByReplacingOccurrencesOfString:@"&lt;" withString:@"<"];
    body = [body stringByReplacingOccurrencesOfString:@"&gt;" withString:@">"];
    body = [body stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""];
    body = [body stringByReplacingOccurrencesOfString:@"&#39;" withString:@"'"];
    body = [body stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
    body = [body stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    NSRegularExpression *reHead = [NSRegularExpression regularExpressionWithPattern:
        @"^\\[\\d+,\\d+\\]" options:0 error:NULL];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *ln in [body componentsSeparatedByString:@"\n"]) {
        if (![reHead firstMatchInString:ln options:0 range:NSMakeRange(0, ln.length)]) continue;
        [kept addObject:ln];
    }
    return kept.count ? [kept componentsJoinedByString:@"\n"] : nil;
}

/// QQ 备用端点：先由 songmid 解析数字 musicid，再走桌面端 lyric_download 接口；
/// 返回字典 @{ @"aux": 译文字典, @"lyric": 解密后的 QRC 逐字正文(可能为 nil) }。
static void LRCQQFetchBackup(NSString *mid, void(^done)(NSDictionary *backup))
{
    if (!mid.length) { done(@{ @"aux": @{} }); return; }
    NSString *sidUrl = [NSString stringWithFormat:
        @"https://c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg?songmid=%@&tpl=yqq_song_detail&format=jsonp&callback=cb&g_tk=5381&loginUin=0&hostUin=0&outCharset=utf-8&notice=0&platform=yqq&needNewCode=0", mid];
    LRCRequestH(sidUrl, @"https://c.y.qq.com/", LRCSafariUA, ^(NSData *d, NSInteger c, NSString *e) {
        NSString *sid = nil;
        if (d.length) {
            NSString *raw = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            if ([raw hasPrefix:@"cb("] && raw.length >= 4) {
                raw = [raw substringWithRange:NSMakeRange(3, raw.length - 4)];
            }
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[raw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            NSArray *data = j[@"data"];
            if ([data isKindOfClass:[NSArray class]] && data.count > 0) {
                id idv = data[0][@"id"];
                if ([idv isKindOfClass:[NSNumber class]] || [idv isKindOfClass:[NSString class]]) sid = [idv description];
            }
        }
        if (!sid.length) { LRC(@"qq 备用：解析 musicid 失败"); done(@{ @"aux": @{} }); return; }
        NSString *body = [NSString stringWithFormat:@"version=15&miniversion=82&lrctype=4&musicid=%@", sid];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
            [NSURL URLWithString:@"https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg"]];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 8;
        [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        [req setValue:@"https://c.y.qq.com/" forHTTPHeaderField:@"Referer"];
        [req setValue:LRCSafariUA forHTTPHeaderField:@"User-Agent"];
        req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
        LRCQSExec(req, ^(NSData *d2, NSInteger c2, NSString *e2) {
            NSMutableDictionary *auxTr = [NSMutableDictionary dictionary];
            NSString *qrcBody = nil;
            if (d2.length) {
                NSString *xml = [[NSString alloc] initWithData:d2 encoding:NSUTF8StringEncoding];
                NSRegularExpression *reTs = [NSRegularExpression regularExpressionWithPattern:
                    @"<contentts[^>]*><!\\[CDATA\\[(.*?)\\]\\]></contentts>"
                    options:NSRegularExpressionDotMatchesLineSeparators error:NULL];
                NSTextCheckingResult *mt = [reTs firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
                if (mt) {
                    NSString *clean = LRCQQCleanTransBody([xml substringWithRange:[mt rangeAtIndex:1]]);
                    [auxTr addEntriesFromDictionary:LRCParseAuxBody(clean)];
                }
                NSRegularExpression *reCt = [NSRegularExpression regularExpressionWithPattern:
                    @"<content(?![A-Za-z])[^>]*><!\\[CDATA\\[(.*?)\\]\\]></content>"
                    options:NSRegularExpressionDotMatchesLineSeparators error:NULL];
                NSTextCheckingResult *mc = [reCt firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
                if (mc) {
                    NSString *plain = LRCQQQRCUnwrap([xml substringWithRange:[mc rangeAtIndex:1]]);
                    qrcBody = LRCQQQRCBody(plain);
                }
            }
            LRC(@"qq 备用 译文%lu 行 / QRC正文%@", (unsigned long)auxTr.count, qrcBody.length ? @"有" : @"无");
            done(@{ @"aux": auxTr, @"lyric": qrcBody ?: @"" });
        });
    });
}

/// 拿到候选列表后：打分挑最像的一首，再取歌词（smartbox 无时长字段，时长项自动跳过）
static void LRCQQPickAndFetch(NSArray *list, NSString *bare, NSString *alias,
                              NSString *title, NSString *artist, double duration, int attempt)
{
    NSDictionary *best = nil, *bestLoose = nil;
    double bestScore = -1, bestLooseScore = -1;
    int rejected = 0;
    for (NSDictionary *sg in list) {
        if (![sg isKindOfClass:[NSDictionary class]]) continue;
        NSString *nm = sg[@"name"];
        if (![nm isKindOfClass:[NSString class]] || nm.length == 0) continue;
        NSMutableArray *singers = [NSMutableArray array];
        id sa = sg[@"singer"];
        if ([sa isKindOfClass:[NSArray class]]) {
            for (NSDictionary *a in sa)
                if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isKindOfClass:[NSString class]])
                    [singers addObject:a[@"name"]];
        }
        NSString *ar = [singers componentsJoinedByString:@"/"];
        double dur = [sg[@"interval"] doubleValue];
        if (duration > 5 && dur > 5 && fabs(dur - duration) > 14) { rejected++; continue; }
        BOOL nameExact = NO, nameHit = NO, artistHit = NO, reject = NO;
        double sc = LRCSongMatch(title, artist, nm, ar, dur, duration,
                                 &nameExact, &nameHit, &artistHit, &reject);
        if (!nameHit) { rejected++; continue; }
        if (!artistHit && nameExact && duration > 5 && dur > 5 && fabs(dur - duration) <= 5
            && bestLooseScore < 0) {
            bestLoose = sg; bestLooseScore = 12;
            LRC(@"qq 宽松候选 %@/%@ dur=%.0f", nm, ar, dur);
        }
        if (reject) { rejected++; continue; }
        if (sc > bestScore) { bestScore = sc; best = sg; }
    }
    if ((!best || bestScore < 17) && bestLoose) { best = bestLoose; bestScore = bestLooseScore; }
    if (!best || bestScore < 12) {
        LRC(@"qq 匹配不足 score=%.0f rejected=%d", bestScore, rejected);
        LRCNoLyric(@"QQ 版本不匹配");
        return;
    }
    NSString *mid = best[@"mid"];
    LRC(@"fetch#%d qq pick mid=%@ name=%@ score=%.0f", attempt, mid, best[@"name"], bestScore);
    NSString *lu = [NSString stringWithFormat:
        @"https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=%@&format=json&nobase64=1&g_tk=5381", mid];
    LRCRequestH(lu, @"https://y.qq.com/portal/player.html", LRCSafariUA, ^(NSData *d2, NSInteger c2, NSString *e2) {
        if (!d2.length) {
            LRC(@"qq 歌词请求失败 code=%ld", (long)c2);
            LRCNoLyric(@"QQ 歌词接口受限");
            return;
        }
        NSDictionary *j2 = [NSJSONSerialization JSONObjectWithData:d2 options:0 error:NULL];
        NSDictionary *j2d = [j2 isKindOfClass:[NSDictionary class]] ? j2 : nil;
        NSString *txt = j2d[@"lyric"];
        // QQ 翻译字段名随版本可能为 trans/tlyric，逐个兜底合并
        NSMutableDictionary *auxTr = [NSMutableDictionary dictionary];
        for (NSString *k in @[@"trans", @"tlyric"]) {
            id v = j2d[k];
            if ([v isKindOfClass:[NSString class]]) [auxTr addEntriesFromDictionary:LRCParseAuxBody(v)];
        }
        BOOL hasTxt = [txt isKindOfClass:[NSString class]] && txt.length >= 40;

        // 提交一段正文：isQrc=YES 走 YRC 逐字解析，否则走 LRC 解析
        void(^commit)(NSString *body, BOOL isQrc, NSDictionary *aux) = ^(NSString *body, BOOL isQrc, NSDictionary *aux) {
            NSMutableDictionary *at = [aux mutableCopy];
            if (LRCShouldKeepExisting(at)) {
                LRC(@"已有歌词(%lu 句)，忽略 qq 结果", (unsigned long)gTexts.count);
                LRCMergeAux(at);
                LRCSaveAuxCache(title, artist);
                LRCForceRepushNow();
                gFetching = 0;
                return;
            }
            if (gTexts.count >= 2) LRC(@"已有歌词但缺翻译，QQ 带翻译，抢占");
            if (LRCStaleFor(title, artist)) { LRC(@"已换歌/非本曲，丢弃旧取词(qq)"); gFetching = 0; return; }
            NSArray<NSArray *> *snap = LRCSnapshotLyrics();
            LRCSaveCache(title, artist, body, @"qq");
            LRCResetLyrics();
            gParsingOwn = 1; gOwnTag = @"qq";
            if (isQrc) LRCTryParseYRC(body); else LRCTryParseLRC(body);
            gParsingOwn = 0; gOwnTag = nil;
            gFetching = 0;
            if (gTexts.count >= 2) {
                LRCMergeAux(at);
                LRCSaveAuxCache(title, artist);
                LRC(@"qq 歌词已就绪(%d 句，来源=%@)立即推送", (int)gTexts.count, gLyricSource);
                LRCForceRepushNow();
            } else {
                LRCRestoreSnapshot(snap);   // 新源解析失败，回滚保留原有歌词
                LRC(@"qq 解析失败，保留原有歌词");
                LRCNoLyric(@"QQ 歌词解析失败");
            }
        };

        if (hasTxt) {
            if (auxTr.count == 0) {
                // 匿名 JSON 接口不下发译文：走桌面端 lyric_download 备用接口补翻译
                LRCQQFetchBackup(mid, ^(NSDictionary *bk) {
                    NSMutableDictionary *a = [auxTr mutableCopy];
                    [a addEntriesFromDictionary:bk[@"aux"]];
                    commit(txt, NO, a);
                });
            } else {
                commit(txt, NO, auxTr);
            }
            return;
        }

        // JSON 无原文：走备用端点解密 QRC 兜底
        LRC(@"qq JSON 无原文，尝试备用端点 QRC");
        LRCQQFetchBackup(mid, ^(NSDictionary *bk) {
            NSMutableDictionary *a = [auxTr mutableCopy];
            [a addEntriesFromDictionary:bk[@"aux"]];
            NSString *qrc = bk[@"lyric"];
            if (![qrc isKindOfClass:[NSString class]] || qrc.length < 20) {
                LRC(@"qq 备用端点也无原文");
                LRCNoLyric(@"QQ 无此歌歌词");
                return;
            }
            commit(qrc, YES, a);
        });
    });
}

/// smartbox 搜索：无需登录态、真机可用；主关键词没结果时用括号别名再试一次
static void LRCQQSmartbox(NSString *q, NSString *bare, NSString *alias,
                          NSString *title, NSString *artist, double duration, int attempt, BOOL allowAlias)
{
    NSString *u = [NSString stringWithFormat:
        @"https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?key=%@&format=json", LRCURLEncode(q)];
    LRC(@"fetch#%d qq search \"%@\"", attempt, q);
    LRCRequestH(u, @"https://y.qq.com/", LRCSafariUA, ^(NSData *d, NSInteger code, NSString *err) {
        NSArray *items = nil;
        if (d.length) {
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
            items = [j isKindOfClass:[NSDictionary class]] ? j[@"data"][@"song"][@"itemlist"] : nil;
        }
        if (![items isKindOfClass:[NSArray class]] || items.count == 0) {
            if (allowAlias && alias.length) {
                NSString *q2 = artist.length ? [NSString stringWithFormat:@"%@ %@", alias, LRCToSimp(artist)] : alias;
                LRCQQSmartbox(q2, bare, alias, title, artist, duration, attempt, NO);
                return;
            }
            LRC(@"qq 搜索无结果 code=%ld", (long)code);
            LRCNoLyric(d.length ? @"QQ 未收录当前歌曲" : @"QQ 接口受限");
            return;
        }
        NSMutableArray *list = [NSMutableArray array];
        for (NSDictionary *it in items) {
            if (![it isKindOfClass:[NSDictionary class]]) continue;
            NSString *nm = it[@"name"], *sn = it[@"singer"], *mid = it[@"mid"];
            if (![nm isKindOfClass:[NSString class]] || ![mid isKindOfClass:[NSString class]]) continue;
            NSMutableArray *singers = [NSMutableArray array];
            if ([sn isKindOfClass:[NSString class]])
                for (NSString *one in [sn componentsSeparatedByString:@"/"])
                    [singers addObject:@{@"name": one}];
            [list addObject:@{@"name": nm, @"mid": mid, @"interval": @0, @"singer": singers}];
        }
        LRCQQPickAndFetch(list, bare, alias, title, artist, duration, attempt);
    });
}

static void LRCFetchQQ(NSString *title, NSString *artist, double duration, int attempt)
{
    @try {
        NSString *bare = LRCBareTitle(title);
        NSString *alias = LRCTitleAlias(title);
        if ([alias isEqualToString:bare]) alias = nil;
        NSString *q = artist.length ? [NSString stringWithFormat:@"%@ %@", bare, LRCToSimp(artist)] : bare;
        LRCQQSmartbox(q, bare, alias, title, artist, duration, attempt, YES);
    } @catch (NSException *e) {
        LRC(@"qq exception: %@", e.reason);
        LRCNoLyric(@"QQ 取词异常");
    }
}

#pragma mark - 酷狗音乐（公开搜索 / KRC 解密 / 翻译对齐）

static NSData *LRCKugouXor(NSData *b)
{
    static const u_char key[16] = {0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47,
                                   0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69};
    if (!b.length) return [NSData data];
    const u_char *in = b.bytes;
    NSMutableData *o = [NSMutableData dataWithLength:b.length];
    u_char *op = o.mutableBytes;
    for (size_t i = 0; i < b.length; i++) op[i] = in[i] ^ key[i % 16];
    return o;
}

static NSString *LRCKugouInflate(NSData *body)
{
    if (!body.length) return nil;
    uLongf outLen = (uLongf)body.length * 4;
    NSMutableData *out = [NSMutableData dataWithLength:outLen];
    int rc = uncompress(out.mutableBytes, &outLen, body.bytes, (uLongf)body.length);
    if (rc != Z_OK) {
        // 部分词条输出比预估大，扩容再解一次
        outLen = (uLongf)body.length * 16;
        out = [NSMutableData dataWithLength:outLen];
        rc = uncompress(out.mutableBytes, &outLen, body.bytes, (uLongf)body.length);
    }
    if (rc != Z_OK) { LRC(@"kugou inflate rc=%d", rc); return nil; }
    out.length = outLen;
    return [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
}

/// 解密酷狗 KRC：base64 → 去 4 字节 krc1 魔数 → 16 字节密钥循环 XOR → zlib 解压
static NSString *LRCKugouDecryptKRC(NSString *b64)
{
    if (![b64 isKindOfClass:[NSString class]] || b64.length == 0) return nil;
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (raw.length <= 4) return nil;
    NSData *body = [raw subdataWithRange:NSMakeRange(4, raw.length - 4)];
    body = LRCKugouXor(body);
    return LRCKugouInflate(body);
}

/// 解析酷狗内嵌辅助分组：type=1 为翻译，type=0 为音译（已弃用，跳过）；
/// 每组 lyricContent 是逐行片段数组，拼成一行后返回有序行数组。
static NSArray<NSString *> *LRCKugouTransLines(id groups)
{
    NSMutableArray *arr = [NSMutableArray array];
    if (![groups isKindOfClass:[NSArray class]]) return arr;
    id transContent = nil;
    for (id grp in groups) {
        if (![grp isKindOfClass:[NSDictionary class]]) continue;
        id t = grp[@"type"];
        int type = 0;
        if ([t isKindOfClass:[NSNumber class]]) type = [t intValue];
        else if ([t isKindOfClass:[NSString class]]) type = [t intValue];
        if (type == 1) {
            transContent = grp[@"lyricContent"];
            break;
        }
    }
    if (![transContent isKindOfClass:[NSArray class]]) return arr;
    for (id lineFrag in transContent) {
        if (![lineFrag isKindOfClass:[NSArray class]]) continue;
        NSMutableString *line = [NSMutableString string];
        for (id frag in lineFrag) { if ([frag isKindOfClass:[NSString class]]) [line appendString:frag]; }
        [arr addObject:line];
    }
    return arr;
}

/// 把解密后的 KRC 明文转成标准 LRC，并按行对齐翻译(content 中 type=1 分组)辅助时间轴
static NSDictionary *LRCKugouParse(NSString *plain)
{
    NSMutableString *lrc = [NSMutableString string];
    NSMutableArray *times = [NSMutableArray array];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"^\\[(\\d+),(\\d+)\\]" options:0 error:NULL];
    NSString *langB64 = nil;
    for (NSString *ln in [plain componentsSeparatedByString:@"\n"]) {
        if (ln.length == 0) continue;
        NSTextCheckingResult *m = [re firstMatchInString:ln options:0 range:NSMakeRange(0, ln.length)];
        if (!m) {
            if ([ln hasPrefix:@"[language:"] && ln.length > 11) {
                langB64 = [ln substringWithRange:NSMakeRange(11, ln.length - 12)];
            }
            continue;
        }
        long long ms = [[ln substringWithRange:[m rangeAtIndex:1]] longLongValue];
        NSString *rest = [ln substringFromIndex:m.range.length];
        NSString *txt = LRCCleanText(LRCStripTags(rest));
        if (!txt.length) continue;
        double t = ms / 1000.0;
        int mm = (int)(t / 60), ss = (int)fmod(t, 60), cs = (int)round(fmod(t, 1) * 100);
        [lrc appendFormat:@"[%02d:%02d.%02d]%@\n", mm, ss, cs, txt];
        [times addObject:@(t)];
    }
    NSArray<NSString *> *transLines = @[];
    if (langB64.length) {
        NSData *jd = [[NSData alloc] initWithBase64EncodedString:langB64 options:0];
        NSDictionary *j = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL] : nil;
        if ([j isKindOfClass:[NSDictionary class]]) {
            transLines = LRCKugouTransLines(j[@"content"]);
        }
    }
    NSMutableDictionary *auxTr = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < times.count; i++) {
        double t = [times[i] doubleValue];
        if (i < transLines.count && transLines[i].length) auxTr[@(t)] = transLines[i];
    }
    return @{ @"lrc": lrc, @"auxTr": auxTr };
}

static void LRCKugouCommit(NSDictionary *parsed, NSString *title, NSString *artist, double duration)
{
    NSString *lrc = parsed[@"lrc"];
    NSDictionary *auxTr = parsed[@"auxTr"];
    if (![lrc isKindOfClass:[NSString class]] || lrc.length < 40) {
        gFetchNote = @"酷狗 无此歌歌词";
        LRC(@"kugou 正文为空");
        gFetching = 0;
        return;
    }
    if (LRCShouldKeepExisting(auxTr)) {
        LRC(@"已有歌词(%lu 句)，忽略 kugou 结果", (unsigned long)gTexts.count);
        LRCMergeAux(auxTr);
        LRCSaveAuxCache(title, artist);
        LRCForceRepushNow();
        gFetching = 0;
        return;
    }
    if (gTexts.count >= 2) LRC(@"已有歌词但缺翻译，酷狗 带翻译，抢占");
    if (LRCStaleFor(title, artist)) { LRC(@"已换歌/非本曲，丢弃旧取词(kugou)"); gFetching = 0; return; }
    NSArray<NSArray *> *snap = LRCSnapshotLyrics();
    LRCSaveCache(title, artist, lrc, @"kugou");
    LRCResetLyrics();
    gParsingOwn = 1; gOwnTag = @"kugou";
    LRCTryParseLRC(lrc);
    gParsingOwn = 0; gOwnTag = nil;
    gFetching = 0;
    if (gTexts.count >= 2) {
        LRCMergeAux(auxTr);
        LRCSaveAuxCache(title, artist);
        LRC(@"kugou 歌词已就绪(%d 句，来源=%@)立即推送", (int)gTexts.count, gLyricSource);
        LRCForceRepushNow();
    } else {
        LRCRestoreSnapshot(snap);   // 新源解析失败，回滚保留原有歌词
        gFetchNote = @"酷狗 歌词解析失败";
        LRC(@"kugou 解析失败，保留原有歌词");
    }
}

static void LRCKugouDownload(NSString *cid, NSString *accesskey, NSString *title,
                              NSString *artist, double duration)
{
    NSString *du = [NSString stringWithFormat:
        @"https://lyrics.kugou.com/download?accesskey=%@&charset=utf8&client=pc&fmt=krc&id=%@&ver=1",
        accesskey, cid];
    LRCRequest(du, ^(NSData *d, NSInteger code, NSString *err) {
        if (!d.length) { gFetchNote = @"酷狗 歌词接口受限"; LRC(@"kugou 下载失败 code=%ld", (long)code); gFetching = 0; return; }
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        NSString *b64 = [j isKindOfClass:[NSDictionary class]] ? j[@"content"] : nil;
        NSString *plain = LRCKugouDecryptKRC(b64);
        if (!plain.length) { gFetchNote = @"酷狗 歌词解密失败"; LRC(@"kugou 解密为空"); gFetching = 0; return; }
        LRCKugouCommit(LRCKugouParse(plain), title, artist, duration);
    });
}

static void LRCKugouCandidate(NSArray *list, NSString *title, NSString *artist, double duration)
{
    NSDictionary *pick = nil;
    for (NSDictionary *it in list) {
        if (![it isKindOfClass:[NSDictionary class]]) continue;
        NSString *song = it[@"song"] ?: it[@"SongName"];
        NSString *singer = it[@"singer"] ?: it[@"SingerName"];
        double dd = [it[@"duration"] doubleValue] / 1000.0;
        BOOL nameExact = NO, nameHit = NO, artistHit = NO, reject = NO;
        LRCSongMatch(title, artist, song, singer, dd, duration,
                     &nameExact, &nameHit, &artistHit, &reject);
        if (!(nameHit || artistHit) || reject) continue;
        if (dd > 1 && fabs(dd - duration) > 8) continue;
        pick = it; break;
    }
    if (!pick) pick = list.firstObject;
    if (!pick) { gFetchNote = @"酷狗 未收录当前歌曲"; gFetching = 0; return; }
    NSString *cid = pick[@"id"], *key = pick[@"accesskey"];
    if (![cid isKindOfClass:[NSString class]] || cid.length == 0 || ![key isKindOfClass:[NSString class]] || key.length == 0) {
        gFetchNote = @"酷狗 歌词候选无效"; gFetching = 0; return;
    }
    LRCKugouDownload(cid, key, title, artist, duration);
}

static void LRCFetchKugou(NSString *title, NSString *artist, double duration, int attempt)
{
    @try {
        NSString *u = [NSString stringWithFormat:
            @"https://songsearch.kugou.com/song_search_v2?keyword=%@&page=1&pagesize=10&userid=-1&client=pc&format=json",
            LRCURLEncode([NSString stringWithFormat:@"%@ %@", LRCBareTitle(title), artist ?: @""])];
        LRC(@"fetch#%d kugou search \"%@ - %@\"", attempt, title, artist);
        LRCRequest(u, ^(NSData *d, NSInteger code, NSString *err) {
            gFetching = 0;
            NSDictionary *j = (code == 200 && d.length) ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
            NSDictionary *data = [j isKindOfClass:[NSDictionary class]] ? j[@"data"] : nil;
            NSArray *lists = [data isKindOfClass:[NSDictionary class]] ? data[@"lists"] : nil;
            if (![lists isKindOfClass:[NSArray class]] || lists.count == 0) {
                gFetchNote = @"酷狗 未收录当前歌曲";
                LRC(@"kugou 搜索为空 code=%ld", (long)code);
                return;
            }
            // 候选列表打分：歌名命中 + 歌手命中 + 时长接近，挑最像的一首
            NSDictionary *best = nil;
            double bestScore = -1;
            for (NSDictionary *sg in lists) {
                if (![sg isKindOfClass:[NSDictionary class]]) continue;
                NSString *nm = sg[@"SongName"], *ar = sg[@"SingerName"];
                double dur = [sg[@"Duration"] doubleValue];
                BOOL nameExact = NO, nameHit = NO, artistHit = NO, reject = NO;
                double sc = LRCSongMatch(title, artist, nm, ar, dur, duration,
                                         &nameExact, &nameHit, &artistHit, &reject);
                if (reject) continue;
                if (sc > bestScore) { bestScore = sc; best = sg; }
            }
            if (!best) { gFetchNote = @"酷狗 版本不匹配"; LRC(@"kugou 匹配不足 score=%.0f", bestScore); gFetching = 0; return; }
            NSString *hash = best[@"FileHash"];
            long long ms = (long long)round(duration * 1000.0);
            NSString *cu = [NSString stringWithFormat:
                @"https://lyrics.kugou.com/search?client=pc&duration=%lld&hash=%@&man=yes&ver=1", ms, hash ?: @""];
            LRCRequest(cu, ^(NSData *d2, NSInteger c2, NSString *e2) {
                if (!d2.length) { gFetchNote = @"酷狗 歌词接口受限"; LRC(@"kugou 候选失败 code=%ld", (long)c2); gFetching = 0; return; }
                NSDictionary *j2 = [NSJSONSerialization JSONObjectWithData:d2 options:0 error:NULL];
                NSArray *cand = [j2 isKindOfClass:[NSDictionary class]] ? j2[@"candidates"] : nil;
                // 候选也可能嵌套在 data.candidates 下（部分响应）
                if (![cand isKindOfClass:[NSArray class]] && [j2[@"data"] isKindOfClass:[NSDictionary class]])
                    cand = j2[@"data"][@"candidates"];
                if (![cand isKindOfClass:[NSArray class]] || cand.count == 0) {
                    gFetchNote = @"酷狗 无逐句歌词"; LRC(@"kugou candidates 为空"); gFetching = 0; return;
                }
                LRCKugouCandidate(cand, title, artist, duration);
            });
        });
    } @catch (NSException *e) { LRC(@"kugou exception: %@", e.reason); gFetching = 0; }
}

#pragma mark - 波点音乐（酷我后端：公开搜索 r.s → mlyric lrcx 逐字歌词）

/// 从 r.s 单条记录里取字段（响应是 JS 对象字面量，非严格 JSON，按正则抽取）
/// 解析新后端 bd-api /api/search/music/list 的 data.resultList[]：
/// 每条含 id(rid)、name(歌名)、artist(歌手)、duration(秒)。
static NSArray *LRCBodianParseSearch(NSString *body)
{
    NSMutableArray *out = [NSMutableArray array];
    if (!body.length) return out;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding]
                                                       options:0 error:NULL];
    if (![j isKindOfClass:[NSDictionary class]]) return out;
    NSDictionary *data = [j[@"data"] isKindOfClass:[NSDictionary class]] ? j[@"data"] : nil;
    NSArray *list = [data[@"resultList"] isKindOfClass:[NSArray class]] ? data[@"resultList"] : nil;
    for (NSDictionary *it in list) {
        if (![it isKindOfClass:[NSDictionary class]]) continue;
        NSString *rid = [it[@"id"] description];
        if (!rid.length || [rid isEqualToString:@"<null>"]) continue;
        NSString *nm = it[@"name"] ?: it[@"songName"];
        NSString *ar = it[@"artist"];
        double dur = [it[@"duration"] doubleValue];
        [out addObject:@{ @"rid": rid, @"name": nm ?: @"", @"artist": ar ?: @"", @"duration": @(dur) }];
    }
    return out;
}

static void LRCBodianCommit(NSString *lrc, NSString *title, NSString *artist, double duration)
{
    if (![lrc isKindOfClass:[NSString class]] || lrc.length < 40) {
        gFetchNote = @"波点 无此歌歌词";
        LRC(@"bodian 正文为空");
        gFetching = 0;
        return;
    }
    NSDictionary *auxTr = @{};
    if (LRCShouldKeepExisting(auxTr)) {
        LRC(@"已有歌词(%lu 句)，忽略 bodian 结果", (unsigned long)gTexts.count);
        LRCMergeAux(auxTr);
        LRCSaveAuxCache(title, artist);
        gFetching = 0;
        return;
    }
    if (LRCStaleFor(title, artist)) { LRC(@"已换歌/非本曲，丢弃旧取词(bodian)"); gFetching = 0; return; }
    NSArray<NSArray *> *snap = LRCSnapshotLyrics();
    LRCSaveCache(title, artist, lrc, @"bodian");
    LRCResetLyrics();
    gParsingOwn = 1; gOwnTag = @"bodian";
    LRCTryParseLRC(lrc);
    gParsingOwn = 0; gOwnTag = nil;
    gFetching = 0;
    if (gTexts.count >= 2) {
        LRCMergeAux(auxTr);
        LRCSaveAuxCache(title, artist);
        LRC(@"bodian 歌词已就绪(%d 句，来源=%@)立即推送", (int)gTexts.count, gLyricSource);
        LRCForceRepushNow();
    } else {
        LRCRestoreSnapshot(snap);   // 新源解析失败，回滚保留原有歌词
        gFetchNote = @"波点 歌词解析失败";
        LRC(@"bodian 解析失败，保留原有歌词");
    }
}

static void LRCFetchBodian(NSString *title, NSString *artist, double duration, int attempt)
{
    @try {
        NSString *kw = [NSString stringWithFormat:@"%@ %@", LRCBareTitle(title), artist ?: @""];
        // 新后端 bd-api（旧 search.kuwo.cn/r.s 对日韩/外文曲库命中很弱，几乎全部拒配）
        NSString *u = [NSString stringWithFormat:
            @"https://bd-api.kuwo.cn/api/search/music/list?keyword=%@&correct=1&pn=1&rn=20&uid=-1&token=",
            LRCURLEncode(kw)];
        LRC(@"fetch#%d bodian search \"%@ - %@\"", attempt, title, artist);
        LRCRequestBodian(u, ^(NSData *d, NSInteger code, NSString *err) {
            gFetching = 0;
            if (!d.length) { gFetchNote = @"波点 未收录当前歌曲"; LRC(@"bodian 搜索为空 code=%ld", (long)code); return; }
            NSString *body = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            NSArray *cands = LRCBodianParseSearch(body);
            NSDictionary *best = nil;
            double bestScore = -1;
            for (NSDictionary *sg in cands) {
                NSString *nm = sg[@"name"], *ar = sg[@"artist"];
                double dur = [sg[@"duration"] doubleValue];
                BOOL nameExact = NO, nameHit = NO, artistHit = NO, reject = NO;
                double sc = LRCSongMatch(title, artist, nm, ar, dur, duration,
                                         &nameExact, &nameHit, &artistHit, &reject);
                if (reject) continue;
                if (sc > bestScore) { bestScore = sc; best = sg; }
            }
            if (!best) { gFetchNote = @"波点 版本不匹配"; LRC(@"bodian 匹配不足 score=%.0f", bestScore); return; }
            NSString *rid = best[@"rid"];
            NSString *q = [NSString stringWithFormat:
                @"type=lyric&req=2&lrcx=1&rid=%@&songname=&artist=&corp=kuwo&fromchannel=bodian", rid];
            NSString *q64 = [[q dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
            NSString *lu = [NSString stringWithFormat:@"https://mlyric.kuwo.cn/mobi.s?f=bodian&q=%@", q64];
            LRCRequestH(lu, @"https://mlyric.kuwo.cn/", @"Dart/3.3 (dart:io)", ^(NSData *d2, NSInteger c2, NSString *e2) {
                if (!d2.length) { gFetchNote = @"波点 歌词接口受限"; LRC(@"bodian 歌词失败 code=%ld", (long)c2); gFetching = 0; return; }
                NSDictionary *j2 = [NSJSONSerialization JSONObjectWithData:d2 options:0 error:NULL];
                NSDictionary *data = [j2 isKindOfClass:[NSDictionary class]] ? j2[@"data"] : nil;
                NSString *b64 = [data isKindOfClass:[NSDictionary class]] ? data[@"content"] : nil;
                if (![b64 isKindOfClass:[NSString class]] || b64.length < 10) {
                    gFetchNote = @"波点 无此歌歌词";
                    LRC(@"bodian content 为空");
                    gFetching = 0;
                    return;
                }
                NSData *raw = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
                NSString *lrc = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
                LRCBodianCommit(lrc, title, artist, duration);
            });
        });
    } @catch (NSException *e) { LRC(@"bodian exception: %@", e.reason); gFetching = 0; }
}

#pragma mark - LRCLIB（开放歌词库，逐句时间轴兜底）

static void LRCFetchLRCLIBQuery(NSString *query, NSString *title, NSString *artist,
                                double duration, int attempt, BOOL allowAlias);

static void LRCFetchLRCLIB(NSString *title, NSString *artist, double duration, int attempt)
{
    if (artist.length == 0 || duration < 5) { gFetching = 0; return; }
    LRCFetchLRCLIBQuery(LRCBareTitle(title), title, artist, duration, attempt, YES);
}

static void LRCFetchLRCLIBQuery(NSString *query, NSString *title, NSString *artist,
                                double duration, int attempt, BOOL allowAlias)
{
    @try {
        NSString *u = [NSString stringWithFormat:
            @"https://lrclib.net/api/search?track_name=%@&artist_name=%@",
            LRCURLEncode(query), LRCURLEncode(LRCArtistCore(artist))];
        LRC(@"fetch#%d lrclib search \"%@ - %@\"", attempt, query, artist);
        LRCRequest(u, ^(NSData *d, NSInteger code, NSString *err) {
            gFetching = 0;
            id arr = (code == 200 && d.length) ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
            if (![arr isKindOfClass:[NSArray class]] || [(NSArray *)arr count] == 0) {
                NSString *alias = LRCTitleAlias(title);
                if (allowAlias && alias.length && ![alias isEqualToString:query]) {
                    gFetching = 1;
                    LRCFetchLRCLIBQuery(alias, title, artist, duration, attempt, NO);
                    return;
                }
                gFetchNote = @"LRCLIB 未收录当前歌曲";
                LRC(@"lrclib 搜索为空 code=%ld", (long)code);
                return;
            }
            NSString *bareKey = LRCNameKey(LRCBareTitle(title));
            NSString *aliasKey = LRCNameKey(LRCTitleAlias(title));
            NSDictionary *best = nil;
            double bestDiff = 1e9;
            NSUInteger bestLines = 0;
            int n = 0;
            BOOL sawPlain = NO;
            for (NSDictionary *it in (NSArray *)arr) {
                if (![it isKindOfClass:[NSDictionary class]]) continue;
                NSString *syn = it[@"syncedLyrics"];
                if (![syn isKindOfClass:[NSString class]] || syn.length < 40) {
                    NSString *pl = it[@"plainLyrics"];
                    NSString *tk = LRCNameKey(it[@"trackName"]);
                    if ([pl isKindOfClass:[NSString class]] && pl.length > 40 && tk.length &&
                        ((bareKey.length && ([tk containsString:bareKey] || [bareKey containsString:tk])) ||
                         (aliasKey.length >= 2 && [tk containsString:aliasKey]))) sawPlain = YES;
                    continue;
                }
                double dd = [it[@"duration"] doubleValue];
                if (dd > 1 && fabs(dd - duration) > 8) continue;
                NSString *tnKey = LRCNameKey(it[@"trackName"]);
                if (tnKey.length) {
                    BOOL hit = (bareKey.length && ([tnKey isEqualToString:bareKey] ||
                                [tnKey containsString:bareKey] || [bareKey containsString:tnKey])) ||
                               (aliasKey.length >= 2 && ([tnKey containsString:aliasKey] ||
                                [aliasKey containsString:tnKey]));
                    if (!hit) continue;
                }
                // 逐句行数：优先选覆盖完整的词条，避免只取到前半首的残句
                NSUInteger lines = 0;
                for (NSString *l in [syn componentsSeparatedByString:@"\n"]) {
                    if ([l stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length) lines++;
                }
                double diff = (dd > 1) ? fabs(dd - duration) : 99;
                BOOL better = NO;
                if (!best) {
                    better = YES;
                } else if (lines > bestLines + 2) {
                    better = YES;                                   // 明显更完整
                } else if (lines >= bestLines - 2 && diff < bestDiff) {
                    better = YES;                                   // 覆盖接近时比时长
                }
                if (better) { best = it; bestDiff = diff; bestLines = lines; }
                n++;
            }
            if (!best) {
                gFetchNote = sawPlain ? @"LRCLIB 无逐句时间轴" : @"LRCLIB 版本不匹配";
                LRC(@"lrclib 候选都不合适(合格 %d 条)", n);
                return;
            }
            NSString *syn = best[@"syncedLyrics"];
            if (gTexts.count >= 2 && gWinnerOwn) { LRC(@"已有歌词，忽略 lrclib 结果"); return; }
            if (LRCStaleFor(title, artist)) { LRC(@"已换歌，丢弃旧取词(lrclib)"); return; }
            LRCSaveCache(title, artist, syn, @"lrclib");
            LRCResetLyrics();
            gParsingOwn = 1; gOwnTag = @"lrclib";
            LRCTryParseLRC(syn);
            gParsingOwn = 0; gOwnTag = nil;
            if (gTexts.count >= 2) {
                LRC(@"lrclib 歌词已就绪(%d 句，%@@%.0fs)，立即推送",
                    (int)gTexts.count, best[@"trackName"], [best[@"duration"] doubleValue]);
                LRCForceRepushNow();
            } else {
                gFetchNote = @"LRCLIB 歌词解析失败";
                LRC(@"lrclib 解析失败");
            }
        });
    } @catch (NSException *e) { LRC(@"lrclib exception: %@", e.reason); gFetching = 0; }
}

#pragma mark - AMLL TTML（与 Coda 的 AMLL 源同一个公开库）

static NSString *LRCAMLLIndexPath(void)
{
    return [LRCLyricsCacheDir() stringByAppendingPathComponent:@"amll_index.jsonl"];
}

static void LRCAMLLIndex(void (^done)(NSData *d))
{
    NSString *p = LRCAMLLIndexPath();
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (d.length > 10000) { done(d); return; }
    LRC(@"amll 首次使用，下载索引(约1.7MB)…");
    LRCRequest(@"https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/metadata/raw-lyrics-index.jsonl",
               ^(NSData *dd, NSInteger code, NSString *err) {
        if (code == 200 && dd.length > 10000) {
            [dd writeToFile:p atomically:YES];
            done(dd);
        } else {
            gFetchNote = @"AMLL 索引下载失败";
            LRC(@"amll 索引失败 code=%ld", (long)code);
            done(nil);
        }
    });
}

static double LRCTTMLTime(NSString *s)
{
    double v = 0;
    for (NSString *c in [s componentsSeparatedByString:@":"]) v = v * 60 + [c doubleValue];
    return v;
}

static NSArray *LRCTTMLPairs(NSString *xml)
{
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"<p\\b[^>]*\\bbegin=\"([^\"]+)\"[^>]*>(.*?)</p>"
        options:NSRegularExpressionDotMatchesLineSeparators error:NULL];
    if (!re) return @[];
    NSArray *ms = [re matchesInString:xml options:0 range:NSMakeRange(0, xml.length)];
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSTextCheckingResult *m in ms) {
        NSString *beg = [xml substringWithRange:[m rangeAtIndex:1]];
        NSString *inner = [xml substringWithRange:[m rangeAtIndex:2]];
        NSArray<NSString *> *parts = LRCTTMLSplit(inner);
        if (parts[0].length == 0) continue;
        double t = LRCTTMLTime(beg);
        if (t < 0) continue;
        [pairs addObject:@[@(t), parts[0], @(0), parts[1]]];
    }
    return pairs;
}

static void LRCFetchAMLL(NSString *title, NSString *artist, double duration, int attempt)
{
    LRCAMLLIndex(^(NSData *d) {
        gFetching = 0;
        if (!d) return;
        NSString *bareKey = LRCNameKey(LRCBareTitle(title));
        NSString *aliasKey = LRCNameKey(LRCTitleAlias(title));
        NSString *artistKey = LRCNameKey(LRCArtistCore(artist));
        NSString *text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        NSString *bestFile = nil;
        int bestScore = 0;
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if (line.length < 10) continue;
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding]
                                                              options:0 error:NULL];
            if (![j isKindOfClass:[NSDictionary class]]) continue;
            NSArray *meta = j[@"metadata"];
            NSString *file = j[@"rawLyricFile"];
            if (![meta isKindOfClass:[NSArray class]] || ![file isKindOfClass:[NSString class]]) continue;
            NSMutableArray *names = [NSMutableArray array], *arts = [NSMutableArray array];
            for (NSArray *pair in meta) {
                if (![pair isKindOfClass:[NSArray class]] || pair.count < 2) continue;
                NSArray *vals = [pair[1] isKindOfClass:[NSArray class]] ? pair[1] : @[];
                if ([pair[0] isEqual:@"musicName"]) [names addObjectsFromArray:vals];
                if ([pair[0] isEqual:@"artists"]) [arts addObjectsFromArray:vals];
            }
            int score = 0;
            for (NSString *n in names) {
                NSString *nk = LRCNameKey(n);
                if (!nk.length) continue;
                if ([nk isEqualToString:bareKey] || (aliasKey.length >= 2 && [nk isEqualToString:aliasKey])) { score = 3; break; }
                if ((bareKey.length && ([nk containsString:bareKey] || [bareKey containsString:nk])) ||
                    (aliasKey.length >= 2 && ([nk containsString:aliasKey] || [aliasKey containsString:nk])))
                    score = MAX(score, 2);
            }
            if (!score) continue;
            if (artistKey.length) {
                BOOL ahit = NO;
                for (NSString *a in arts) {
                    NSString *ak = LRCNameKey(a);
                    if (ak.length && ([ak containsString:artistKey] || [artistKey containsString:ak])) { ahit = YES; break; }
                }
                if (!ahit) continue;
                score += 1;
            }
            if (score > bestScore) { bestScore = score; bestFile = file; }
        }
        if (!bestFile) {
            gFetchNote = @"AMLL 未收录当前歌曲";
            LRC(@"amll 索引无匹配");
            return;
        }
        LRC(@"fetch#%d amll ttml %@ (score=%d)", attempt, bestFile, bestScore);
        NSString *u = [@"https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/raw-lyrics/"
                       stringByAppendingString:bestFile];
        gFetching = 1;
        LRCRequest(u, ^(NSData *td, NSInteger code, NSString *err) {
            gFetching = 0;
            if (code != 200 || td.length < 40) {
                gFetchNote = @"AMLL 歌词下载失败";
                LRC(@"amll ttml 下载失败 code=%ld", (long)code);
                return;
            }
            if (gTexts.count >= 2 && gWinnerOwn) { LRC(@"已有歌词，忽略 amll 结果"); return; }
            if (LRCStaleFor(title, artist)) { LRC(@"已换歌，丢弃旧取词(amll)"); return; }
            NSString *xml = [[NSString alloc] initWithData:td encoding:NSUTF8StringEncoding];
            NSArray *pairs = LRCTTMLPairs(xml);
            if (pairs.count < 2) {
                gFetchNote = @"AMLL 歌词解析失败";
                LRC(@"amll ttml 解析失败");
                return;
            }
            // 缓存统一存 LRC 格式，下次播放直接读缓存
            NSMutableString *lrc = [NSMutableString string];
            for (NSArray *pr in pairs) {
                double t = [pr[0] doubleValue];
                [lrc appendFormat:@"[%02d:%05.2f]%@\n", (int)(t / 60), fmod(t, 60), pr[1]];
            }
            LRCSaveCache(title, artist, lrc, @"amll");
            LRCResetLyrics();
            gParsingOwn = 1; gOwnTag = @"amll";
            LRCCommit(pairs, @"ttml");
            gParsingOwn = 0; gOwnTag = nil;
            if (gTexts.count >= 2) {
                LRC(@"amll 歌词已就绪(%d 句，来源=amll/ttml)，立即推送", (int)gTexts.count);
                LRCForceRepushNow();
            }
        });
    });
}

#pragma mark - 汽水音乐（公开签名器换取 X-Helios/X-Medusa，SEO 取词 + 翻译对齐）

static NSString *const LRCQS_PC = @"https://api.qishui.com";
static NSString *const LRCQS_APP = @"https://beta-luna.douyin.com";
static NSString *const LRCQS_SIGNER = @"http://103.236.75.83:8899/sign";
static NSString *const LRCQS_TOKEN = @"b356ad402bc31ee9e5a99cfdbf41eaa39961a562251c3359";
static NSString *const LRCQS_UA = @"LunaPC/3.3.0(359450208)";
static NSString *const LRCQS_BROWSER_UA = @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";

static void LRCFetchQishui(NSString *title, NSString *artist, double duration, int attempt);

static void LRCQSExec(NSMutableURLRequest *req, void (^done)(NSData *d, NSInteger code, NSString *err))
{
    @try {
        __block id bgTok = nil;
        Class appCls = NSClassFromString(@"UIApplication");
        id app = appCls ? [appCls performSelector:@selector(sharedApplication)] : nil;
        if (app && [app respondsToSelector:@selector(beginBackgroundTaskWithExpirationHandler:)]) {
            void (^exp)(void) = ^{};
            SEL bs = NSSelectorFromString(@"beginBackgroundTaskWithExpirationHandler:");
            NSMethodSignature *sig = [appCls instanceMethodSignatureForSelector:bs];
            if (sig) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:app]; [inv setSelector:bs]; [inv setArgument:&exp atIndex:2]; [inv invoke];
                NSUInteger t = 0; [inv getReturnValue:&t];
                if (t != 0 && t != NSUIntegerMax) bgTok = @(t);
            }
        }
        void (^endBg)(void) = ^{
            if (!bgTok) return;
            SEL es = NSSelectorFromString(@"endBackgroundTask:");
            NSUInteger t = (NSUInteger)[bgTok unsignedLongLongValue];
            NSMethodSignature *sig = [appCls instanceMethodSignatureForSelector:es];
            if (sig) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:app]; [inv setSelector:es]; [inv setArgument:&t atIndex:2]; [inv invoke];
            }
            bgTok = nil;
        };
        NSURLSession *ss = [NSURLSession sharedSession];
        SEL sel = NSSelectorFromString(@"dataTaskWithRequest:completionHandler:");
        void (^cb)(NSData *, NSURLResponse *, NSError *) = ^(NSData *d, NSURLResponse *r, NSError *e) {
            @try { endBg(); } @catch (NSException *x) {}
            NSInteger code = -1;
            if ([r isKindOfClass:[NSHTTPURLResponse class]]) code = [(NSHTTPURLResponse *)r statusCode];
            @try {
                int prev = gParsingOwn; gParsingOwn = 1;
                done(d, code, e ? e.localizedDescription : nil);
                gParsingOwn = prev;
            } @catch (NSException *ex) { LRC(@"qs exec exception: %@", ex.reason); }
        };
        NSURLSessionDataTask *task = gOrigReqBlock ? gOrigReqBlock(ss, sel, req, cb)
                                                   : [ss dataTaskWithRequest:req completionHandler:cb];
        [task resume];
    } @catch (NSException *e) { done(nil, -1, e.reason); }
}

static NSString *LRCQSQuery(NSDictionary *params)
{
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *k in params) {
        [parts addObject:[NSString stringWithFormat:@"%@=%@", LRCURLEncode(k),
                          LRCURLEncode([params[k] description])]];
    }
    return [parts componentsJoinedByString:@"&"];
}

/// 调公开签名器：返回要附加到汽水请求的签名头（X-Helios / X-Medusa，以及可能的 msToken/a_bogus）
static void LRCQSSign(NSString *url, NSString *method, NSString *body, NSDictionary *headers,
                      void (^done)(NSDictionary *signedHeaders))
{
    @try {
        long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
        NSDictionary *payload = @{ @"url": url, @"method": method, @"body": body ?: @"",
                                   @"headers": headers ?: @{}, @"ts_ms": @(ts) };
        NSData *bodyData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:LRCQS_SIGNER]];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 10;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [req setValue:[@"Bearer " stringByAppendingString:LRCQS_TOKEN] forHTTPHeaderField:@"Authorization"];
        req.HTTPBody = bodyData;
        LRCQSExec(req, ^(NSData *d, NSInteger code, NSString *err) {
            NSMutableDictionary *out = [NSMutableDictionary dictionary];
            NSDictionary *sig = (code == 200 && d.length) ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
            if ([sig isKindOfClass:[NSDictionary class]] && sig[@"ok"]) {
                NSDictionary *hd = [sig[@"headers"] isKindOfClass:[NSDictionary class]] ? sig[@"headers"] : nil;
                if (hd) [out addEntriesFromDictionary:hd];
                for (NSString *k in @[@"ms_token", @"a_bogus"]) {
                    id v = sig[k];
                    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) out[k] = v;
                }
            }
            done(out);
        });
    } @catch (NSException *e) { done(@{}); }
}

static NSDictionary *LRCQSTrack(NSDictionary *resource)
{
    NSDictionary *entity = [resource[@"entity"] isKindOfClass:[NSDictionary class]] ? resource[@"entity"] : resource;
    NSDictionary *tw = [entity[@"track_wrapper"] isKindOfClass:[NSDictionary class]] ? entity[@"track_wrapper"] : nil;
    if (tw && [tw[@"track"] isKindOfClass:[NSDictionary class]]) return tw[@"track"];
    if ([entity[@"track"] isKindOfClass:[NSDictionary class]]) return entity[@"track"];
    return entity;
}

/// 汽水 KRC 逐字词转标准 LRC；正文本身已是 LRC 时原样返回
static NSString *LRCQSConvertKRC(NSString *content)
{
    if (![content isKindOfClass:[NSString class]] || content.length == 0) return @"";
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"^\\[(\\d+),(\\d+)\\]" options:0 error:NULL];
    NSMutableString *lrc = [NSMutableString string];
    BOOL krc = NO;
    for (NSString *ln in [content componentsSeparatedByString:@"\n"]) {
        NSTextCheckingResult *m = [re firstMatchInString:ln options:0 range:NSMakeRange(0, ln.length)];
        if (!m) continue;
        krc = YES;
        long long ms = [[ln substringWithRange:[m rangeAtIndex:1]] longLongValue];
        NSString *rest = [ln substringFromIndex:m.range.length];
        NSString *txt = LRCCleanText(LRCStripTags(rest));
        if (!txt.length) continue;
        double t = ms / 1000.0;
        int mm = (int)(t / 60), ss = (int)fmod(t, 60), cs = (int)round(fmod(t, 1) * 100);
        [lrc appendFormat:@"[%02d:%02d.%02d]%@\n", mm, ss, cs, txt];
    }
    return krc ? lrc : content;
}

static void LRCQSCommit(NSString *main, NSDictionary *auxTr,
                         NSString *title, NSString *artist)
{
    if (![main isKindOfClass:[NSString class]] || main.length < 40) {
        gFetchNote = @"汽水 无此歌歌词";
        LRC(@"qishui 正文为空"); gFetching = 0; return;
    }
    if (LRCShouldKeepExisting(auxTr)) {
        LRC(@"已有歌词(%lu 句)，忽略 qishui 结果", (unsigned long)gTexts.count);
        LRCMergeAux(auxTr);
        LRCSaveAuxCache(title, artist);
        LRCForceRepushNow();
        gFetching = 0; return;
    }
    if (gTexts.count >= 2) LRC(@"已有歌词但缺翻译，汽水 带翻译，抢占");
    if (LRCStaleFor(title, artist)) { LRC(@"已换歌/非本曲，丢弃旧取词(qishui)"); gFetching = 0; return; }
    NSArray<NSArray *> *snap = LRCSnapshotLyrics();
    LRCSaveCache(title, artist, main, @"qishui");
    LRCResetLyrics();
    gParsingOwn = 1; gOwnTag = @"qishui";
    LRCTryParseLRC(main);
    gParsingOwn = 0; gOwnTag = nil;
    gFetching = 0;
    if (gTexts.count >= 2) {
        LRCMergeAux(auxTr);
        LRCSaveAuxCache(title, artist);
        LRC(@"qishui 歌词已就绪(%d 句，来源=%@)立即推送", (int)gTexts.count, gLyricSource);
        LRCForceRepushNow();
    } else {
        LRCRestoreSnapshot(snap);   // 新源解析失败，回滚保留原有歌词
        gFetchNote = @"汽水 歌词解析失败";
        LRC(@"qishui 解析失败，保留原有歌词");
    }
}

static void LRCQSFetchLyric(NSString *tid, NSString *title, NSString *artist, double duration)
{
    NSString *u = [NSString stringWithFormat:@"%@/luna/h5/seo_track?track_id=%@&device_platform=web",
                   LRCQS_APP, tid];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
    req.timeoutInterval = 12;
    [req setValue:LRCQS_BROWSER_UA forHTTPHeaderField:@"User-Agent"];
    [req setValue:LRCQS_APP forHTTPHeaderField:@"Referer"];
    LRCQSExec(req, ^(NSData *d, NSInteger code, NSString *err) {
        if (!d.length) { gFetchNote = @"汽水 歌词接口受限"; LRC(@"qishui seo 失败 code=%ld", (long)code); gFetching = 0; return; }
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        NSDictionary *ly = [j isKindOfClass:[NSDictionary class]] ? j[@"lyric"] : nil;
        if (![ly isKindOfClass:[NSDictionary class]]) { gFetchNote = @"汽水 无逐句歌词"; LRC(@"qishui lyric 为空"); gFetching = 0; return; }
        NSString *content = [ly[@"content"] isKindOfClass:[NSString class]] ? ly[@"content"] : nil;
        NSDictionary *tr = [ly[@"translations"] isKindOfClass:[NSDictionary class]] ? ly[@"translations"] : nil;
        NSString *cn = [tr[@"cn"] isKindOfClass:[NSString class]] ? tr[@"cn"] : nil;
        // 备选翻译通道：lang_translations.CHINESE.content（部分歌只挂在这条上）
        if (!cn.length) {
            NSDictionary *lt = [ly[@"lang_translations"] isKindOfClass:[NSDictionary class]] ? ly[@"lang_translations"] : nil;
            NSDictionary *zh = [lt[@"CHINESE"] isKindOfClass:[NSDictionary class]] ? lt[@"CHINESE"] : nil;
            cn = [zh[@"content"] isKindOfClass:[NSString class]] ? zh[@"content"] : nil;
        }
        NSDictionary *auxTr = LRCParseAuxBody(cn);
        NSString *main = LRCQSConvertKRC(content);
        LRCQSCommit(main, auxTr, title, artist);
    });
}

static void LRCFetchQishui(NSString *title, NSString *artist, double duration, int attempt)
{
    @try {
        NSString *keyword = [NSString stringWithFormat:@"%@ %@", LRCBareTitle(title), artist ?: @""];
        NSMutableDictionary *q = [NSMutableDictionary dictionaryWithDictionary:@{
            @"aid": @"386088", @"app_name": @"luna_pc", @"region": @"cn", @"geo_region": @"cn",
            @"os_region": @"cn", @"sim_region": @"", @"version_name": @"3.3.0", @"version_code": @"30030000",
            @"channel": @"official", @"build_mode": @"master", @"network_carrier": @"", @"ac": @"wifi",
            @"tz_name": @"Asia/Shanghai", @"resolution": @"", @"device_platform": @"windows",
            @"device_type": @"Windows", @"os_version": @"Windows 11",
            @"q": keyword, @"cursor": @"0", @"count": @"20" }];
        long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
        q[@"device_id"] = [NSString stringWithFormat:@"%lld", ts];
        q[@"iid"] = [NSString stringWithFormat:@"%lld", ts + 1];
        q[@"cdid"] = @"";
        q[@"fp"] = [NSString stringWithFormat:@"%lld", ts];
        NSString *url = [LRCQS_PC stringByAppendingFormat:@"/luna/pc/search/track?%@", LRCQSQuery(q)];
        NSDictionary *headers = @{ @"User-Agent": LRCQS_UA, @"x-luna-background-type": @"foreground",
                                   @"x-luna-is-background-req": @"0", @"x-luna-is-local-user": @"1" };
        LRC(@"fetch#%d qishui search \"%@ - %@\"", attempt, title, artist);
        LRCQSSign(url, @"GET", @"", headers, ^(NSDictionary *signedHeaders) {
            NSMutableString *finalUrl = [NSMutableString stringWithString:url];
            NSMutableDictionary *hdrs = [NSMutableDictionary dictionaryWithDictionary:headers];
            for (NSString *k in signedHeaders) {
                NSString *lk = k.lowercaseString;
                if ([lk isEqualToString:@"ms_token"] || [lk isEqualToString:@"a_bogus"]) continue;
                hdrs[k] = signedHeaders[k];
            }
            for (NSString *k in @[@"ms_token", @"a_bogus"]) {
                NSString *v = signedHeaders[k];
                if (v.length) [finalUrl appendFormat:@"&%@=%@", LRCURLEncode(k), LRCURLEncode(v)];
            }
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:finalUrl]];
            req.timeoutInterval = 12;
            for (NSString *k in hdrs) [req setValue:hdrs[k] forHTTPHeaderField:k];
            LRCQSExec(req, ^(NSData *d, NSInteger code, NSString *err) {
                if (!d.length) { gFetchNote = @"汽水 搜索接口受限"; LRC(@"qishui 搜索失败 code=%ld", (long)code); gFetching = 0; return; }
                NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
                NSArray *groups = [j isKindOfClass:[NSDictionary class]] ? j[@"result_groups"] : nil;
                if (![groups isKindOfClass:[NSArray class]] || groups.count == 0) {
                    gFetchNote = @"汽水 未收录当前歌曲"; LRC(@"qishui 搜索为空"); gFetching = 0; return;
                }
                // 候选打分：歌名命中 + 歌手命中 + 时长接近（统一走 LRCSongMatch）
                NSDictionary *best = nil; double bestScore = -1;
                for (NSDictionary *g in groups) {
                    if (![g isKindOfClass:[NSDictionary class]]) continue;
                    for (NSDictionary *res in [g[@"data"] isKindOfClass:[NSArray class]] ? g[@"data"] : @[]) {
                        if (![res isKindOfClass:[NSDictionary class]]) continue;
                        NSDictionary *tr = LRCQSTrack(res);
                        NSString *nm = [tr[@"name"] isKindOfClass:[NSString class]] ? tr[@"name"] : @"";
                        double dur = [tr[@"duration"] doubleValue] / 1000.0;
                        NSArray *arts = [tr[@"artists"] isKindOfClass:[NSArray class]] ? tr[@"artists"] : @[];
                        NSString *ar = @"";
                        for (NSDictionary *a in arts) {
                            if ([a[@"name"] isKindOfClass:[NSString class]]) { ar = [ar stringByAppendingFormat:@"%@%@", ar.length ? @" " : @"", a[@"name"]]; }
                        }
                        BOOL nameExact = NO, nameHit = NO, artistHit = NO, reject = NO;
                        double sc = LRCSongMatch(title, artist, nm, ar, dur, duration,
                                                 &nameExact, &nameHit, &artistHit, &reject);
                        if (reject) continue;
                        if (sc > bestScore) { bestScore = sc; best = tr; }
                    }
                }
                if (!best) { gFetchNote = @"汽水 版本不匹配"; LRC(@"qishui 匹配不足 score=%.0f", bestScore); gFetching = 0; return; }
                NSString *tid = [best[@"id"] isKindOfClass:[NSString class]] ? best[@"id"] : [best[@"id"] description];
                LRC(@"qishui pick id=%@ name=%@ score=%.0f", tid, best[@"name"], bestScore);
                LRCQSFetchLyric(tid, title, artist, duration);
            });
        });
    } @catch (NSException *e) { LRC(@"qishui exception: %@", e.reason); gFetching = 0; }
}

static void LRCFetchLyric(NSString *title, NSString *artist, int attempt);

static void LRCFetchRetry(NSString *title, NSString *artist, int attempt, NSString *why)
{
    gFetching = 0;
    double wait = MIN(6.0 * pow(1.6, MAX(0, attempt - 1)), 60.0);
    LRC(@"fetch#%d 失败(%@)，%.0f 秒后重试", attempt, why ?: @"?", wait);
    if (attempt >= 12) { LRC(@"fetch 本轮放弃：已试 %d 次", attempt); gNativeFallback = 0; return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_global_queue(0, 0), ^{
        if (gTexts.count >= 2 || LRCStaleFor(title, artist)) return;
        gFetching = 1;
        LRCFetchLyric(title, artist, attempt + 1);
    });
}

static void LRCFetchSearch(NSString *title, NSString *artist, double duration, int attempt)
{
    NSString *bare = LRCBareTitle(title);
    NSString *q = artist.length ? [NSString stringWithFormat:@"%@ %@", bare, LRCToSimp(artist)] : bare;
    NSString *u = gNEAlt
        ? [NSString stringWithFormat:
           @"https://music.163.com/api/search/get?s=%@&type=1&offset=0&limit=30", LRCURLEncode(q)]
        : [NSString stringWithFormat:
           @"https://music.163.com/api/search/get/web?s=%@&type=1&offset=0&total=true&limit=30", LRCURLEncode(q)];
    LRC(@"fetch#%d search \"%@\"%@", attempt, q, gNEAlt ? @"（老接口）" : @"");

    LRCRequest(u, ^(NSData *d, NSInteger code, NSString *err) {
        if (!d.length) { LRCFetchRetry(title, artist, attempt, [NSString stringWithFormat:@"code=%ld %@", (long)code, err ?: @""]); return; }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if ([json isKindOfClass:[NSDictionary class]]) {
            id vfy = json[@"verifyUrl"];
            NSInteger c = [json[@"code"] integerValue];
            if (([vfy isKindOfClass:[NSString class]] && [vfy length]) || (c < 0)) {
                LRCNetEaseBlocked([NSString stringWithFormat:@"code=%ld", (long)c]);
                return;
            }
        }
        NSArray *songs = [json isKindOfClass:[NSDictionary class]] ? json[@"result"][@"songs"] : nil;
        if (![songs isKindOfClass:[NSArray class]] || songs.count == 0) {
            LRC(@"fetch#%d 网易云搜索无结果，等其他源兜底", attempt);
            return;
        }
        NSDictionary *best = nil, *bestLoose = nil;
        double bestScore = -1, bestLooseScore = -1;
        int rejected = 0;
        NSMutableArray *dbg = [NSMutableArray array];
        for (NSDictionary *s in songs) {
            if (![s isKindOfClass:[NSDictionary class]]) continue;
            NSString *nm = s[@"name"];
            if (![nm isKindOfClass:[NSString class]] || nm.length == 0) continue;
            NSMutableArray *arts = [NSMutableArray array];
            id al = s[@"artists"];
            if ([al isKindOfClass:[NSArray class]]) {
                for (NSDictionary *a in al)
                    if ([a isKindOfClass:[NSDictionary class]] && [a[@"name"] isKindOfClass:[NSString class]])
                        [arts addObject:a[@"name"]];
            }
            NSString *ar = [arts componentsJoinedByString:@"/"];
            double dur = [s[@"duration"] doubleValue] / 1000.0;
            if (dbg.count < 3) [dbg addObject:[NSString stringWithFormat:@"%@|%.0f|%@", nm, dur, ar]];
            // 时长差太多的版本直接排除：现场版/伴奏/串烧最常见就是靠时长露馅
            if (duration > 5 && fabs(dur - duration) > 14) { rejected++; continue; }
            BOOL nameExact = NO, nameHit = NO, artistHit = NO, reject = NO;
            double sc = LRCSongMatch(title, artist, nm, ar, dur, duration,
                                     &nameExact, &nameHit, &artistHit, &reject);
            if (!nameHit) { rejected++; continue; }
            // 歌手写法对不上（简称/合唱/繁简差异）但歌名精确 + 时长贴近 → 记作宽松候选
            if (!artistHit && nameExact && duration > 5 && fabs(dur - duration) <= 5) {
                if (bestLooseScore < 0) {
                    bestLoose = s; bestLooseScore = 12;
                    LRC(@"fetch#%d 宽松候选 %@/%@ dur=%.0f", attempt, nm, ar, dur);
                }
            }
            if (reject) { rejected++; continue; }
            if (sc > bestScore) { bestScore = sc; best = s; }
        }
        if ((!best || bestScore < 17) && bestLoose) { best = bestLoose; bestScore = bestLooseScore; }
        if (!best || bestScore < 12) {
            LRC(@"fetch#%d 候选匹配度不足 score=%.0f rejected=%d 样本=%@，改走 QQ 音乐",
                attempt, bestScore, rejected, [dbg componentsJoinedByString:@" , "]);
            LRCFetchQQ(title, artist, duration, attempt);
            return;
        }
        NSString *sid = [best[@"id"] description];
        NSString *nm = best[@"name"];
        LRC(@"fetch#%d pick id=%@ name=%@ dur=%.0f score=%.0f", attempt, sid, nm,
            [best[@"duration"] doubleValue] / 1000.0, bestScore);
        if (sid.length == 0) { gFetching = 0; return; }

        NSString *lu = gNEAlt
            ? [NSString stringWithFormat:
               @"https://music.163.com/api/song/lyric?id=%@&lv=-1&kv=-1&tv=-1", sid]
            : [NSString stringWithFormat:
               @"https://music.163.com/api/song/lyric/v1?id=%@&cp=false&lv=-1&kv=-1&tv=-1&yv=-1&ytv=-1&yrv=-1", sid];
        LRCRequest(lu, ^(NSData *d2, NSInteger code2, NSString *err2) {
            if (!d2.length) { LRCFetchRetry(title, artist, attempt, [NSString stringWithFormat:@"lyric code=%ld %@", (long)code2, err2 ?: @""]); return; }
            NSDictionary *j2 = [NSJSONSerialization JSONObjectWithData:d2 options:0 error:NULL];
            NSDictionary *yrc = [j2 isKindOfClass:[NSDictionary class]] ? j2[@"yrc"] : nil;
            NSString *ytxt = [yrc isKindOfClass:[NSDictionary class]] ? yrc[@"lyric"] : nil;
            NSDictionary *lrc = [j2 isKindOfClass:[NSDictionary class]] ? j2[@"lrc"] : nil;
            NSString *txt = [lrc isKindOfClass:[NSDictionary class]] ? lrc[@"lyric"] : nil;
            // 翻译：tlyric 普通 LRC 翻译 / ytlrc 逐字翻译
            NSDictionary *tl = [j2 isKindOfClass:[NSDictionary class]] ? j2[@"tlyric"] : nil;
            NSDictionary *yt = [j2 isKindOfClass:[NSDictionary class]] ? j2[@"ytlrc"] : nil;
            NSString *tlTxt = [tl isKindOfClass:[NSDictionary class]] ? tl[@"lyric"] : nil;
            NSString *ytTxt = [yt isKindOfClass:[NSDictionary class]] ? yt[@"lyric"] : nil;
            NSMutableDictionary *auxTr = [NSMutableDictionary dictionary];
            [auxTr addEntriesFromDictionary:LRCParseAuxBody(tlTxt)];
            [auxTr addEntriesFromDictionary:LRCParseAuxBody(ytTxt)];
            BOOL hasYRC = ([ytxt isKindOfClass:[NSString class]] && ytxt.length >= 30);
            LRC(@"fetch#%d resp keys=%@ yrc=%lu lrc=%lu", attempt,
                [[j2 allKeys] componentsJoinedByString:@","],
                (unsigned long)([ytxt isKindOfClass:[NSString class]] ? ytxt.length : 0),
                (unsigned long)([txt isKindOfClass:[NSString class]] ? txt.length : 0));
            if (!hasYRC && (![txt isKindOfClass:[NSString class]] || txt.length < 40)) {
                LRC(@"fetch#%d 网易云无歌词(yrc=%lu lrc=%lu)，改走 QQ 音乐",
                    attempt,
                    (unsigned long)([ytxt isKindOfClass:[NSString class]] ? ytxt.length : 0),
                    (unsigned long)([txt isKindOfClass:[NSString class]] ? txt.length : 0));
                LRCFetchQQ(title, artist, duration, attempt);
                return;
            }
            // App 自己的歌词（同源、版本必然对）已经在内存里，就别用我们外部检索的覆盖它
            if (LRCShouldKeepExisting(auxTr)) {
                LRC(@"已有歌词(%lu 句)，忽略网易云结果", (unsigned long)gTexts.count);
                LRCMergeAux(auxTr);
                LRCSaveAuxCache(title, artist);
                LRCForceRepushNow();
                gFetching = 0;
                return;
            }
            if (gTexts.count >= 2) LRC(@"已有歌词但缺翻译，网易云带翻译，抢占");
            if (LRCStaleFor(title, artist)) { LRC(@"已换歌/非本曲，丢弃旧取词"); gFetching = 0; return; }
            NSArray<NSArray *> *snap = LRCSnapshotLyrics();
            LRCSaveCache(title, artist, hasYRC ? ytxt : txt, @"netease");
            LRCResetLyrics();
            gParsingOwn = 1; gOwnTag = @"netease";
            if (hasYRC) LRCTryParseYRC(ytxt);
            if (gTexts.count < 2) LRCTryParseLRC(txt);
            // v1.58：网易云 v1 接口的 lrc.lyric 可能是 {"t":..,"c":[{"tx":..}]} 内嵌 JSON 信封，
            // 标准 LRC 正则抓不到，再走 YRC/JSON 收集器兜底，否则正文只剩寥寥数行、翻译时间轴对不齐。
            if (gTexts.count < 2) LRCTryParseYRC(txt);
            // v1.71：lrc 可能是无时间戳裸文本（JSON 信封剥掉后只剩纯歌词行），按行序号兜底
            if (gTexts.count < 2) LRCTryParsePlain(txt);
            gParsingOwn = 0; gOwnTag = nil;
            gFetching = 0;
            if (gTexts.count >= 2) {
                LRCMergeAux(auxTr);
                LRCSaveAuxCache(title, artist);
                LRC(@"歌词已就绪(%d 句，来源=%@)立即推送", (int)gTexts.count, gLyricSource);
                LRCForceRepushNow();
            } else if (hasYRC) {
                LRC(@"yrc 解析失败，退回 lrc");
                gParsingOwn = 1; gOwnTag = @"netease"; LRCResetLyrics(); LRCTryParseLRC(txt); if (gTexts.count < 2) LRCTryParseYRC(txt); gParsingOwn = 0; gOwnTag = nil;
                if (gTexts.count >= 2) {
                    LRCMergeAux(auxTr);
                    LRCSaveAuxCache(title, artist);
                    LRC(@"歌词已就绪(%d 句)", (int)gTexts.count); LRCForceRepushNow();
                } else {
                    LRCRestoreSnapshot(snap);   // 新源解析失败，回滚保留原有歌词
                    LRC(@"网易云 yrc/lrc 均解析失败，保留原有歌词");
                }
            } else {
                LRCRestoreSnapshot(snap);       // 新源解析失败，回滚保留原有歌词
                LRC(@"fetch#%d 解析失败 len=%lu，改走 QQ 音乐", attempt, (unsigned long)txt.length);
                LRCFetchQQ(title, artist, duration, attempt);
            }
        });
    });
}

/// 自动优选：多路并行发起，谁先给合格结果用谁，单源被风控也不会卡死；
/// skip 为需要跳过的来源（显式源回退时排除已试过的选中源，避免重复打请求）。
static void LRCFetchAuto(NSString *title, NSString *artist, double duration, int attempt,
                         NSArray<NSString *> *skip)
{
    BOOL skipN = [skip containsObject:@"netease"];
    BOOL skipQ = [skip containsObject:@"qq"];
    BOOL skipK = [skip containsObject:@"kugou"];
    BOOL skipS = [skip containsObject:@"qishui"];
    BOOL skipB = [skip containsObject:@"bodian"];
    BOOL skipL = [skip containsObject:@"lrclib"];
    BOOL skipA = [skip containsObject:@"amll"];
    if (!skipN) {
        if (LRCNetEaseCooling()) LRC(@"网易云冷却中，本次只走 QQ/酷狗/汽水/波点/LRCLIB/AMLL");
        else LRCFetchSearch(title, artist, duration, attempt);
    }
    if (!skipQ) LRCFetchQQ(title, artist, duration, attempt);
    if (!skipK) LRCFetchKugou(title, artist, duration, attempt);
    if (!skipS) LRCFetchQishui(title, artist, duration, attempt);
    if (!skipB) LRCFetchBodian(title, artist, duration, attempt);
    if (!skipL) LRCFetchLRCLIB(title, artist, duration, attempt);
    if (!skipA) LRCFetchAMLL(title, artist, duration, attempt);
}

/// 显式选定来源：只跑选中的那一个源（网易冷却时临时借 QQ）。
static void LRCFetchChosen(NSString *src, NSString *title, NSString *artist, double duration, int attempt)
{
    if ([src isEqualToString:@"qq"]) { LRCFetchQQ(title, artist, duration, attempt); return; }
    if ([src isEqualToString:@"kugou"]) { LRCFetchKugou(title, artist, duration, attempt); return; }
    if ([src isEqualToString:@"qishui"]) { LRCFetchQishui(title, artist, duration, attempt); return; }
    if ([src isEqualToString:@"bodian"]) { LRCFetchBodian(title, artist, duration, attempt); return; }
    if ([src isEqualToString:@"lrclib"]) { LRCFetchLRCLIB(title, artist, duration, attempt); return; }
    if ([src isEqualToString:@"amll"]) { LRCFetchAMLL(title, artist, duration, attempt); return; }
    if ([src isEqualToString:@"netease"]) {
        if (LRCNetEaseCooling()) {   // 被风控时临时借 QQ，避免干等冷却
            LRC(@"网易云冷却中，本次临时走 QQ");
            LRCFetchQQ(title, artist, duration, attempt);
        } else LRCFetchSearch(title, artist, duration, attempt);
        return;
    }
}

static void LRCFetchLyric(NSString *title, NSString *artist, int attempt)
{
    @try {
        gFetchGen = gTrackGen;   // 本次请求归属当前这首歌
        NSString *src = LRCSettings()[@"Source"];
        src = [src isKindOfClass:[NSString class]] ? [src lowercaseString] : @"auto";
        gPrefSource = [src isEqualToString:@"auto"] ? nil : src;   // 显式来源记录给优先级闸门
        if ([src isEqualToString:@"auto"]) {
            LRCFetchAuto(title, artist, gDuration, attempt, nil);
            return;
        }
        // 显式选源：本轮先只跑选中源。
        // 换歌场景：选中源没出词，下次进入再回退其余来源自动优选；
        // 播放中手动切源：本轮代次内不回退，只重试选中源，没取到也保持空词，等下首歌再按选中源优先。
        // 与「原文/翻译」切换互不影响——显式源命中后，翻译辅助词按闸门规则不抢占选中源。
        if (gExplicitFallbackGen == gTrackGen) {
            if (gManualSwitchGen == gTrackGen) {
                LRC(@"显式来源 %@ 重试（手动切源不回退其他源）", src);
                LRCFetchChosen(src, title, artist, gDuration, attempt);
            } else {
                LRC(@"显式来源 %@ 未出词，回退优选其他源", src);
                LRCFetchAuto(title, artist, gDuration, attempt, @[src]);
            }
            return;
        }
        gExplicitFallbackGen = gTrackGen;
        LRCFetchChosen(src, title, artist, gDuration, attempt);
    }
    @catch (NSException *e) { LRC(@"fetch exception: %@", e.reason); gFetching = 0; }
}

/// 每 0.3 秒被 ticker 调用：没有歌词就去取，有歌词什么都不做
static void LRCFetchMaybe(void)
{
    @try {
        if (!gHookOK) return;
        if (LRCTrackCandidatePending()) return;   // 候选未确认，先不打取词请求
        BOOL native = LRCNativeMode();
        if (gTexts.count >= 2) return;
        if (gFetching) return;
        NSString *t = gRealTitle;
        if (![t isKindOfClass:[NSString class]] || t.length == 0) return;
        if (gDuration <= 5) return;
        double now = CFAbsoluteTimeGetCurrent();
        double el = gElapsed + (now - gElapsedAt) * gRate;
        // Coda 原生模式：优先跟随 App 内歌词。宿主在线取词走 async URLSession.data(for:)，
        // 绕过 completion-handler 钩子，被动拦截抓不到；宽限期过后仍空词才兜底走插件自取，
        // 避免锁屏/插件区一直空白。App 自己的词稍后若被拦截到，原生允许替换。
        if (native && el < 8.0) return;
        // 先给 App 自己 3 秒窗口：它下发的歌词版本一定对，比外部检索可靠
        // 缓存命中永远最快，直接先查；没缓存再等 App 自己的 1.2 秒窗口
        if (gTrackSeenAt > 0 && now - gTrackSeenAt < 0.6) return;
        if (native) gNativeFallback = 1;  // 进入兜底流程（缓存或联网）都标记，便于来源名显示真实接口
        if (LRCLoadCache(t, gRealArtist)) return;
        if (gTrackSeenAt > 0 && now - gTrackSeenAt < 1.2) return;

        NSString *key = [NSString stringWithFormat:@"%@|%@", LRCBareTitle(t), gRealArtist ?: @""];
        BOOL same = [key isEqualToString:gFetchKey];
        double gap = MIN(6.0 * pow(1.6, MAX(0, gFetchCount - 1)), 60.0);
        if (same && (gFetchCount >= 12 || now - gFetchAt < gap)) return;
        if (!same) { gFetchKey = key; gFetchCount = 0; }

        gFetchCount++;
        gFetchAt = now;
        gFetching = 1;
        if (native) {
            gNativeFallback = 1;
            LRC(@"native 兜底自取：%.0fs 仍空词，走插件补取", el);
        }
        LRC(@"issue: title=%@ artist=%@ dur=%.0f", t, gRealArtist ?: @"", gDuration);
        LRCFetchLyric(t, gRealArtist, gFetchCount);
    } @catch (NSException *e) {}
}

#pragma mark - 取当前行

static double LRCOffset(void);
static void LRCSettingsReload(void);

/// intro = credit(前奏显示词曲名单) / song(保持歌名) / first(提前显示第一句)
static NSString *LRCIntroMode(void)
{
    id v = LRCSettings()[@"IntroMode"];
    return [v isKindOfClass:[NSString class]] ? [v lowercaseString] : @"credit";
}

static NSInteger LRCActiveIndex(void)
{
    NSArray<NSNumber *> *ts;
    NSArray<NSNumber *> *kd;
    @synchronized ([NSNull null]) { ts = [gTimes copy]; kd = [gKinds copy]; }
    if (ts.count < 2) return -1;
    double elapsed = gElapsed + (CFAbsoluteTimeGetCurrent() - gElapsedAt) * gRate + LRCOffset();
    if (elapsed < 0) elapsed = 0;
    NSString *intro = LRCIntroMode();
    if (elapsed + 0.20 < ts[0].doubleValue) {
        if (![intro isEqualToString:@"first"]) return -1;   // 前奏，先不抢歌名位
        for (NSInteger i = 0; i < (NSInteger)ts.count; i++)
            if (i >= (NSInteger)kd.count || kd[i].integerValue == 0) return i;
        return 0;
    }
    NSInteger idx = 0;
    for (NSInteger i = 0; i < (NSInteger)ts.count; i++) {
        if (ts[i].doubleValue <= elapsed + 0.20) idx = i; else break;
    }
    BOOL isCredit = (idx < (NSInteger)kd.count && kd[idx].integerValue != 0);
    if (isCredit) {
        if ([intro isEqualToString:@"song"]) return -1;
        if ([intro isEqualToString:@"first"]) {
            for (NSInteger i = idx; i < (NSInteger)ts.count; i++)
                if (i >= (NSInteger)kd.count || kd[i].integerValue == 0) return i;
            return -1;
        }
    }
    return idx;
}

static NSString *LRCLineAt(NSInteger idx)
{
    NSArray<NSString *> *tx;
    @synchronized ([NSNull null]) { tx = [gTexts copy]; }
    if (idx < 0 || idx >= (NSInteger)tx.count) return nil;
    return tx[idx];
}

/// 歌词显示语言：original 原文 / trans 中文翻译
static NSString *LRCTextMode(void)
{
    id v = LRCSettings()[@"TextMode"];
    return [v isKindOfClass:[NSString class]] ? [v lowercaseString] : @"original";
}

/// 按当前语言模式取当前句；缺译直接回退原文；原生模式始终原文
static NSString *LRCDisplayLineAt(NSInteger idx)
{
    NSArray<NSString *> *tx, *tr;
    @synchronized ([NSNull null]) { tx = [gTexts copy]; tr = [gTrans copy]; }
    if (idx < 0 || idx >= (NSInteger)tx.count) return nil;
    NSString *orig = tx[idx];
    if (LRCNativeMode()) return orig;
    if ([LRCTextMode() isEqualToString:@"trans"]) {
        NSString *pick = (idx < (NSInteger)tr.count) ? tr[idx] : @"";
        if (pick.length) return pick;
    }
    return orig;
}

/// 当前模式所需辅助词：trans=翻译 / nil=原文（或原生模式）
static NSString *LRCNeededAuxKind(void)
{
    if (LRCNativeMode()) return nil;
    return [LRCTextMode() isEqualToString:@"trans"] ? @"trans" : nil;
}

/// 现有内存歌词中，翻译已填充的句数
static NSInteger LRCWinnerAuxCount(void)
{
    if (!LRCNeededAuxKind()) return 0;
    NSArray<NSString *> *a;
    @synchronized ([NSNull null]) { a = [gTrans copy]; }
    NSInteger n = 0;
    for (NSString *x in a) if (x.length) n++;
    return n;
}

/// 是否显式选定了具体歌词来源（非 auto）。显式选择优先级最高：
/// 不让「外语歌词显示」所需辅助词把选定的来源换成别的源；辅助词偏好只在自动优选时参与选源。
static BOOL LRCIsExplicitSource(void)
{
    return gPrefSource.length && ![gPrefSource isEqualToString:@"auto"];
}

/// 现有内存词是否应当保留：
/// - 已有合格插件词（winner 为插件自取）后锁定正文与来源，后到的其他源只回填缺失翻译，
///   不再替换正文、不换来源名（播放中不跳源；切歌后才按选源重新优选）；
/// - 现有词是被动拦截的宿主词时，允许插件自取结果替换上来。
static BOOL LRCShouldKeepExisting(NSDictionary *auxTr)
{
    (void)auxTr;
    if (gTexts.count < 2) return NO;
    return gWinnerOwn ? YES : NO;
}

#pragma mark - 设置（文件式，改完即时生效）

static NSString *LRCSettingsFilePath(void) { return LRCSettingsStorePath(); }
static NSDictionary *gSettingsCache = nil;
static NSTimeInterval gSettingsAt = 0;
static NSString *gLastSubtitle = nil;

static void LRCSettingsReload(void) { gSettingsAt = 0; }

static NSDictionary *LRCSettings(void)
{
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (gSettingsCache && now - gSettingsAt < 5.0) return gSettingsCache;
    gSettingsAt = now;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:LRCSettingsFilePath()];
    gSettingsCache = [d isKindOfClass:[NSDictionary class]] ? d : @{};
    return gSettingsCache;
}

/// songartist = 歌名歌手（默认）/ song = 歌名 / artist = 歌手
static NSString *LRCSubtitleMode(void)
{
    id v = LRCSettings()[@"SubtitleMode"];
    return [v isKindOfClass:[NSString class]] ? [v lowercaseString] : @"songartist";
}

/// 时间偏移（秒），歌词整体偏早填正数、偏晚填负数
static double LRCOffset(void)
{
    id v = LRCSettings()[@"Offset"];
    return v ? [v doubleValue] : 0.0;
}

/// 归一歌手位：Coda 偶尔把「歌名 · 歌手」整串或歌名填进歌手字段，拆出真正的歌手；
/// 歌手位被填成歌名时不覆盖已记录的歌手
static NSString *LRCNormalizeArtist(NSString *artist, NSString *title, NSString *fallback)
{
    if (![artist isKindOfClass:[NSString class]] || artist.length == 0) return fallback ?: @"";
    NSString *a = [artist stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *seps = @[@" · ", @" - ", @" – ", @"—"];
    for (NSString *sp in seps) {
        NSRange r = [a rangeOfString:sp];
        if (r.location == NSNotFound) continue;
        NSString *l = [[a substringToIndex:r.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *rt = [[a substringFromIndex:r.location + r.length] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (title.length && [l isEqualToString:title]) { a = rt; }
        else if (title.length && [rt isEqualToString:title]) { a = l; }
        else { a = rt.length ? rt : l; }
        break;
    }
    if (title.length && [a isEqualToString:title]) return fallback ?: @"";
    return a;
}

static NSString *LRCSubtitleText(NSInteger active)
{
    NSString *mode = LRCSubtitleMode();
    if ([mode isEqualToString:@"artist"]) return gRealArtist ?: @"";
    if ([mode isEqualToString:@"next"]) {
        NSString *n = LRCDisplayLineAt(active + 1);
        if (n.length) return n;
        return gRealTitle ?: @"";
    }
    if ([mode isEqualToString:@"song"]) return gRealTitle ?: @"";
    if (gRealTitle.length && gRealArtist.length)
        return [NSString stringWithFormat:@"%@ · %@", gRealTitle, gRealArtist];
    return gRealTitle.length ? gRealTitle : (gRealArtist ?: @"");
}

#pragma mark - 改写系统播放信息

static void LRCSetNowPlaying(id self, SEL _cmd, NSDictionary *info)
{
    if (!gOrigSetNowPlaying) return;
    NSDictionary *out = info;
    if (!LRCEngineEnabled()) {
        ((void (*)(id, SEL, NSDictionary *))gOrigSetNowPlaying)(self, _cmd, info);
        return;
    }

    if (info) {
        @try {
            if (!gPlayingSeen) { gPlayingSeen = 1; LRC(@"playback seen，开始记录所有网络请求"); }
            id el = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
            id rt = info[MPNowPlayingInfoPropertyPlaybackRate];
            id du = info[MPMediaItemPropertyPlaybackDuration];
            // 记录上一帧时间轴，用来识别「真的切歌」（elapsed 回退）与「滞后回写」（elapsed 稳定）
            double prevElapsed = gElapsed;
            BOOL hasEl = [el respondsToSelector:@selector(doubleValue)];
            if (hasEl) gElapsed = [el doubleValue];
            if ([rt respondsToSelector:@selector(doubleValue)]) gRate = [rt doubleValue];
            if ([du respondsToSelector:@selector(doubleValue)]) gDuration = [du doubleValue];
            gElapsedAt = CFAbsoluteTimeGetCurrent();

            NSString *inTitle = info[MPMediaItemPropertyTitle];
            if (![inTitle isKindOfClass:[NSString class]]) inTitle = @"";
            NSString *artist = info[MPMediaItemPropertyArtist];
            if (![artist isKindOfClass:[NSString class]]) artist = @"";
            // 副标题可能是上一轮我们自己写的「歌名 · 歌手」，不能拿它当歌手
            if (gLastSubtitle.length && [artist isEqualToString:gLastSubtitle]) artist = gRealArtist ?: @"";

            // v1.71：名单行（作曲 : ARUKON）或已在当前歌词里的句子被误写成标题时，
            // 不当作曲目标题，不据此切歌、不生成新候选。
            BOOL titleIsCredit = LRCIsCreditLine(inTitle);
            BOOL titleIsLyric = NO;
            if (!titleIsCredit) {
                NSArray<NSString *> *tx;
                @synchronized ([NSNull null]) { tx = [gTexts copy]; }
                for (NSString *x in tx)
                    if (x.length && [x isEqualToString:inTitle]) { titleIsLyric = YES; break; }
            }
            if (titleIsCredit || titleIsLyric) inTitle = gRealTitle ?: @"";

            gRealArtist = LRCNormalizeArtist(artist, inTitle, gRealArtist);
            // 若这条标题就是我们自己回写的歌词行，保持已确认的真歌名，不据此判换歌
            if (!(gLastShown.length && [inTitle isEqualToString:gLastShown] && gRealTitle))
                gRealTitle = inTitle;

            // 稳定曲目身份：用归一化后的歌名/歌手做种子。原始元数据与我们回写的副标题
            // 两条记录会先后到，归一化后身份一致，避免哈希来回抖动误判换歌、作废在途取词。
            NSString *artRaw = gRealArtist ?: @"";
            NSString *trackTitleKey = LRCNameKey(gRealTitle);
            NSString *trackArtistKey = [artRaw stringByTrimmingCharactersInSet:
                                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSString *idKey = [trackTitleKey stringByAppendingFormat:@"|%@", trackArtistKey];
            unsigned long long h = LRCSeedHash(idKey);
            if (h == 0) h = 1;

            double nowT = CFAbsoluteTimeGetCurrent();
            // 时间轴回退是「真的换了一首」的强证据：切歌后 elapsed 一定从接近 0 重新开始
            BOOL elapsedBack = (hasEl && prevElapsed - gElapsed > 4.0);

            if (h != gTrackID) {
                if (h == gCandID && !elapsedBack) {
                    gCandHits++;                 // 同一候选再次被观测到
                } else {
                    gCandID = h;
                    gCandTitle = gRealTitle;
                    gCandArtist = gRealArtist;
                    gCandHits = 1;
                    gCandAt = nowT;
                    LRC(@"候选曲目 %@ (id=%llu)", gCandTitle ?: @"", h);
                }
                // 确认条件：时间轴回退 → 立刻确认；同一候选连续两次观测 → 确认；
                // 稳定停留 0.45s（App 只写一次 nowPlayingInfo 时的兜底）→ 确认。
                // 刚确认过 0.3s 内的写入一律先挂起，避免播放器滞后回写把曲子改回去。
                BOOL confirm = elapsedBack || (gCandHits >= 2 && nowT - gCandAt <= 1.0) ||
                               (nowT - gCandAt >= 0.45);
                if (confirm && nowT - gLastAcceptAt >= 0.30) {
                    LRCAcceptTrack(gCandID, gCandTitle, gCandArtist);
                } else if (confirm) {
                    LRC(@"换歌待稳定：%@ 距上次确认 %.2fs，暂缓", gCandTitle ?: @"", nowT - gLastAcceptAt);
                }
            } else {
                // 回到已确认曲目：候选作废，不清词、不换代、不作废在途取词
                if (gCandID) LRC(@"撤销候选 %@，回到已确认曲目", gCandTitle ?: @"");
                gCandID = 0; gCandHits = 0; gCandAt = 0; gCandTitle = nil; gCandArtist = nil;
            }

            // 换歌候选还没确认：这一帧只保持真歌名，不把上一首的句子顶到新曲目上
            NSInteger active = LRCTrackCandidatePending() ? -3 : LRCActiveIndex();
            NSString *cur = (active >= 0) ? LRCDisplayLineAt(active) : nil;
            if (cur.length) {
                NSMutableDictionary *m = [info mutableCopy];
                m[MPMediaItemPropertyTitle] = cur;
                // 歌手位改写成 歌名 · 歌手（模式可在 settings.plist 里改）
                NSString *sub = LRCSubtitleText(active);
                if (sub.length) { m[MPMediaItemPropertyArtist] = sub; gLastSubtitle = sub; }
                m[MPMediaItemPropertyPersistentID] = @(gTrackID);
                m[MPNowPlayingInfoPropertyExternalContentIdentifier] =
                    [NSString stringWithFormat:@"coda-lrc-%llu", gTrackID];
                out = m;
                gLastShown = cur;
                if (active != gLastActive) {
                    gLastActive = active;
                    gPushCount++;
                    if (gPushCount <= 15 || gPushCount % 40 == 0)
                        LRC(@"push#%d line=%ld \"%@\"", gPushCount, (long)active, cur);
                }
            } else if (gRealTitle.length) {
                // 前奏 / 暂无歌词：歌名位还原成真歌名，副标题照旧给「歌名 · 歌手」
                NSMutableDictionary *m = [info mutableCopy];
                m[MPMediaItemPropertyTitle] = gRealTitle;
                NSString *sub = LRCSubtitleText(-1);
                if (sub.length) { m[MPMediaItemPropertyArtist] = sub; gLastSubtitle = sub; }
                m[MPMediaItemPropertyPersistentID] = @(gTrackID);
                m[MPNowPlayingInfoPropertyExternalContentIdentifier] =
                    [NSString stringWithFormat:@"coda-lrc-%llu", gTrackID];
                out = m;
                gLastShown = gRealTitle;
                if (active != gLastActive) {
                    gLastActive = active;
                    if (active < 0) LRC(@"intro/无词：歌名位保持 \"%@\"", gRealTitle);
                }
            }
        } @catch (NSException *e) {
            LRC(@"setNowPlaying exception: %@", e.reason);
        }
    }

    ((void (*)(id, SEL, NSDictionary *))gOrigSetNowPlaying)(self, _cmd, out);
}

/// 换句时自己推一次，不依赖 Coda 刷新频率
static void LRCTick(void)
{
    @try {
        if (!gHookOK) return;
        // 0.3s 心跳上做候选落定：App 只写一次 nowPlayingInfo 时也能在 0.45s 内确认
        if (LRCTrackCandidatePending() && gCandAt > 0) {
            double now = CFAbsoluteTimeGetCurrent();
            if (now - gCandAt >= 0.45 && now - gLastAcceptAt >= 0.30)
                LRCAcceptTrack(gCandID, gCandTitle, gCandArtist);
        }
        // 换歌候选未确认 / 内存词不属于当前曲目：一律不出词，避免串歌
        if (LRCTrackCandidatePending()) return;
        if (gTextsOwnerID != 0 && gTextsOwnerID != gTrackID) return;
        NSInteger active = LRCActiveIndex();
        if (active < 0 || active == gLastActive) return;
        MPNowPlayingInfoCenter *c = [MPNowPlayingInfoCenter defaultCenter];
        NSDictionary *np = c.nowPlayingInfo;
        if (!np) return;
        NSMutableDictionary *m = [np mutableCopy];
        if (gDuration > 0) {
            double el = gElapsed + (CFAbsoluteTimeGetCurrent() - gElapsedAt) * gRate;
            if (el < 0) el = 0;
            if (el > gDuration) el = gDuration;
            m[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(el);
        }
        LRCSetNowPlaying(c, NSSelectorFromString(@"setNowPlayingInfo:"), m);
    } @catch (NSException *e) {}
}

/// 提交新词 / 合并翻译后，强制把当前句按最新数据重推一次：
/// 清掉「当前句已推过」的标记，绕过 LRCTick 的同句守卫，让后到的翻译立刻上屏，
/// 不必手动切换来源才出现翻译。
static void LRCForceRepushNow(void)
{
    gLastActive = -2;
    gLastShown = nil;
    LRCTick();
}

/// 自动体检：卡住/被覆盖/长时间没词，全都自己修，用户不用管
static void LRCWatchdog(void)
{
    @try {
        if (!gHookOK) return;
        double el = gElapsed + (CFAbsoluteTimeGetCurrent() - gElapsedAt) * gRate;
        if (el < 0) el = 0;
        BOOL playing = (gRate > 0.05) || (CFAbsoluteTimeGetCurrent() - gElapsedAt < 2.0);
        NSArray<NSNumber *> *ts;
        NSArray<NSString *> *tx;
        @synchronized ([NSNull null]) { ts = [gTimes copy]; tx = [gTexts copy]; }
        static NSTimeInterval lastFix = 0;
        double now = CFAbsoluteTimeGetCurrent();

        // 0) 候选落定：App 只写一次 nowPlayingInfo 时，靠 ticker 在 0.45s 后把候选确认掉
        if (gCandID && gCandID != gTrackID && gCandAt > 0 &&
            now - gCandAt >= 0.45 && now - gLastAcceptAt >= 0.30) {
            LRCAcceptTrack(gCandID, gCandTitle, gCandArtist);
            return;
        }

        // 0.5) 串词自愈：内存里的词不属于当前曲目（快速连切最常见的就是这个脏状态）
        if (tx.count >= 2 && gTextsOwnerID != 0 && gTextsOwnerID != gTrackID) {
            LRC(@"watchdog 串词自愈：词属 %llu，当前 %llu，清空重取", gTextsOwnerID, gTrackID);
            LRCResetLyrics();
            gLastActive = -1;
            gLastShown = nil;
            gFetchKey = nil;
            gFetchAt = 0;
            gFetching = 0;
            gFetchCount = 0;
            return;
        }

        // 1) 有词但画面卡住：下一句早就该出来了，还在显示上一句
        if (tx.count >= 2 && gLastActive >= 0 && playing) {
            NSInteger nxt = MIN(gLastActive + 1, (NSInteger)ts.count - 1);
            double nt = ts[nxt].doubleValue + LRCOffset();
            if (nxt > gLastActive && el > nt + 3.0 && now - lastFix > 4.0) {
                LRC(@"watchdog 卡行：line=%ld 应过 %.1fs 未切，强制重推", (long)gLastActive, el - nt);
                lastFix = now;
                gLastActive = -2;
                LRCTick();
            }
        }

        // 2) 有词但显示被系统/App 改回去了
        if (tx.count >= 2 && gLastActive >= 0 && gLastActive < (NSInteger)tx.count &&
            gLastShown.length && now - lastFix > 5.0) {
            // v1.58：按当前语言模式取应显示的那一行（翻译），不再拿原文去比对，
            // 否则翻译模式下会误判「被覆盖」并反复重推。
            NSString *want = LRCDisplayLineAt(gLastActive);
            if (want.length && ![gLastShown isEqualToString:want]) {
                LRC(@"watchdog 被覆盖：显示=%@ 期望=%@，重推", gLastShown, want);
                lastFix = now;
                gLastActive = -2;
                LRCTick();
            }
        }

        // 3) 长时间没词：把重试计数重置，再打一轮（换源/换接口都要试到）
        if (tx.count < 2 && gRealTitle.length && gDuration > 5 && el > 5.0) {
            static NSTimeInterval lastKick = 0;
            // 兜底：上一次取词的回调若一直没回来，gFetching 会把后续自取永久
            // 卡死；超过 15 秒就释放，让下一轮 tick 能重新发起。
            if (gFetching && gFetchAt > 0 && now - gFetchAt > 15.0) {
                gFetching = 0;
                LRC(@"watchdog 自愈：gFetching 卡死 %.0fs，已释放", now - gFetchAt);
            }
            if (!gFetching && now - lastKick > 45.0) {
                lastKick = now;
                if (gFetchCount >= 12) gFetchCount = 0;
                gFetchKey = nil;      // 让 FetchMaybe 立刻重新发起
                gFetchAt = 0;
                LRC(@"watchdog 补取：%.0fs 还没词，重置重试", el);
            }
        }
    } @catch (NSException *e) {}
}

#pragma mark - 可视化设置界面（悬浮球 + 设置面板）

static UIWindow *gBallWin = nil;
static UIWindow *gPanelWin = nil;
static void LRCWriteDefaultSettings(void);

static NSString *LRCUIPath(void) { return LRCSettingsStorePath(); }

static NSMutableDictionary *LRCUISnapshot(void)
{
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:LRCUIPath()];
    NSMutableDictionary *m = [d isKindOfClass:[NSDictionary class]] ? [d mutableCopy] : [NSMutableDictionary dictionary];
    if (!m[@"SubtitleMode"]) m[@"SubtitleMode"] = @"songartist";
    if (!m[@"LyricMode"]) m[@"LyricMode"] = @"plugin";
    if (!m[@"Source"]) m[@"Source"] = @"auto";
    if (!m[@"IntroMode"]) m[@"IntroMode"] = @"credit";
    if (!m[@"TextMode"]) m[@"TextMode"] = @"original";
    if (!m[@"Offset"]) m[@"Offset"] = @0;
    if (!m[@"Enabled"]) m[@"Enabled"] = @YES;
    return m;
}

static void LRCUISave(NSString *key, id value)
{
    @try {
        NSString *p = LRCUIPath();
        [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                                 withIntermediateDirectories:YES attributes:nil error:NULL];
        NSMutableDictionary *m = LRCUISnapshot();
        if (value) m[key] = value; else [m removeObjectForKey:key];
        [m writeToFile:p atomically:YES];
        LRCSettingsReload();
        LRC(@"ui 设置 %@ = %@", key, value);
    } @catch (NSException *e) { LRC(@"ui 保存失败 %@", e.reason); }
}

/// 面板里点「重新获取」：清掉这首歌现存歌词与所有上限，立刻重打一轮
static void LRCUIRenewLyrics(void)
{
    @try {
        NSString *key = [NSString stringWithFormat:@"%@|%@", gRealTitle ?: @"", gRealArtist ?: @""];
        LRCResetLyrics();
        gFetchCount = 0;
        gFetchAt = 0;
        gFetchKey = nil;
        gNativeFallback = 0;
        gLastActive = -2;
        LRC(@"手动重新取词 %@", key);
        LRCTick();
    } @catch (NSException *e) { LRC(@"重新取词失败 %@", e.reason); }
}

/// 切到「翻译」后的后台重取：保留内存已有原文作为兜底，**不清空已有歌词**。
/// 只重置取词重试状态后重新检索，让带翻译的源按抢占规则替换上来；
/// 若新源都不合格，已有歌词原样保留，避免「先前有词、换个模式就变空」。
static void LRCUIRefetchAuxOnly(void)
{
    @try {
        gFetchCount = 0;
        gFetchAt = 0;
        gFetchKey = nil;
        gFetching = 1;
        gNativeFallback = 0;
        LRC(@"切换外语模式，后台检索带辅助词的歌词源（保留现有歌词兜底）");
        LRCFetchLyric(gRealTitle, gRealArtist, 1);
    } @catch (NSException *e) { gFetching = 0; LRC(@"后台重取失败 %@", e.reason); }
}

/// 设置改动后立刻生效：不依赖 Coda 下一次刷新，也不用等下一句
static UIWindow *LRCKeyWindow(void)
{
    UIWindow *best = nil;
    CGFloat bestArea = 0;
    @try {
        // 优先 keyWindow（弹层/新窗口在前时，key 会跟着换）
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.isKeyWindow && !w.hidden && fabs(w.windowLevel - UIWindowLevelNormal) < 0.01) { best = w; break; }
        }
        if (best) return best;
        NSArray *wins = nil;
        if (@available(iOS 15.0, *)) {
            for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                if (![sc isKindOfClass:[UIWindowScene class]]) continue;
                UIWindowScene *ws = (UIWindowScene *)sc;
                if (ws.activationState != UISceneActivationStateForegroundActive &&
                    ws.activationState != UISceneActivationStateForegroundInactive) continue;
                for (UIWindow *w in ws.windows) {
                    if (w.hidden || w.alpha < 0.01) continue;
                    if (fabs(w.windowLevel - UIWindowLevelNormal) > 0.01) continue;
                    CGFloat a = w.bounds.size.width * w.bounds.size.height;
                    if (a > bestArea) { bestArea = a; best = w; }
                }
            }
        }
        if (!best) wins = [UIApplication sharedApplication].windows;
        for (UIWindow *w in wins) {
            if (w.hidden || w.alpha < 0.01) continue;
            if (fabs(w.windowLevel - UIWindowLevelNormal) > 0.01) continue;
            CGFloat a = w.bounds.size.width * w.bounds.size.height;
            if (a > bestArea) { bestArea = a; best = w; }
        }
        if (!best) {   // 最后兜底：无视 isKeyWindow/层级，取面积最大的可见窗口
            NSMutableArray *all = [NSMutableArray array];
            for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                if ([sc isKindOfClass:[UIWindowScene class]]) [all addObjectsFromArray:((UIWindowScene *)sc).windows];
            }
            [all addObjectsFromArray:[UIApplication sharedApplication].windows];
            for (UIWindow *w in all) {
                if (w.hidden || w.alpha < 0.01) continue;
                CGFloat a = w.bounds.size.width * w.bounds.size.height;
                if (a > bestArea) { bestArea = a; best = w; }
            }
        }
    } @catch (NSException *e) {}
    return best;
}

static void LRCApplyNow(void)
{
    @try {
        if (!gHookOK) return;
        MPNowPlayingInfoCenter *c = [MPNowPlayingInfoCenter defaultCenter];
        NSDictionary *np = c.nowPlayingInfo;
        SEL sel = NSSelectorFromString(@"setNowPlayingInfo:");
        if (!LRCEngineEnabled()) {
            // 关掉插件：马上把歌名/歌手还原成 Coda 自己的，而不是等下次换句
            NSMutableDictionary *m = [np mutableCopy];
            if (!m) m = [NSMutableDictionary dictionary];
            if (gRealTitle.length) m[MPMediaItemPropertyTitle] = gRealTitle;
            if (gRealArtist.length) m[MPMediaItemPropertyArtist] = gRealArtist;
            ((void (*)(id, SEL, NSDictionary *))gOrigSetNowPlaying)(c, sel, m);
            gLastShown = nil;
            gLastSubtitle = nil;
            gLastActive = -3;
            LRC(@"已关闭：歌名/歌手已还原 %@ - %@", gRealTitle ?: @"", gRealArtist ?: @"");
            return;
        }
        // 中心暂无信息时，用已知歌名/歌手先拼一条最小信息，保证重推不被空字典挡掉
        if (!np) {
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            if (gRealTitle.length) m[MPMediaItemPropertyTitle] = gRealTitle;
            if (gRealArtist.length) m[MPMediaItemPropertyArtist] = gRealArtist;
            if (gDuration > 0) m[MPMediaItemPropertyPlaybackDuration] = @(gDuration);
            ((void (*)(id, SEL, NSDictionary *))gOrigSetNowPlaying)(c, sel, m);
        }
        gLastActive = -2;      // 强制重算当前句并重推
        gLastSubtitle = nil;
        LRCTick();
        NSInteger active = LRCActiveIndex();
        LRC(@"设置已即时应用 子标题=%@ 前奏=%@ 偏移=%.1f 当前句=%@",
            LRCSubtitleMode(), LRCIntroMode(), LRCOffset(), LRCDisplayLineAt(active) ?: @"-");
    } @catch (NSException *e) { LRC(@"即时应用失败 %@", e.reason); }
}

static NSString *LRCOriginBase(NSString *s)
{
    if ([s containsString:@"netease"]) return @"网易云";
    if ([s containsString:@"qishui"]) return @"汽水音乐";
    if ([s containsString:@"kugou"]) return @"酷狗音乐";
    if ([s containsString:@"bodian"]) return @"波点音乐";
    if ([s containsString:@"qq"]) return @"QQ音乐";
    if ([s containsString:@"lrclib"]) return @"LRCLIB";
    if ([s containsString:@"amll"]) return @"AMLL";
    if ([s containsString:@"app"] || [s containsString:@"hijack"] ||
        [s containsString:@"js-plugin"]) return @"App 内歌词";
    return nil;
}

static NSString *LRCSourceName(NSString *s)
{
    if (!s.length) return @"未取到";
    if ([s isEqualToString:@"none"]) return @"应用内歌词";
    BOOL isCache = [s containsString:@"cache"];
    NSString *base = LRCOriginBase(s);
    if (base) {
        return isCache ? [base stringByAppendingString:@"缓存"] : base;
    }
    // 无可识别来源：裸格式标签（lrc/ttml/json/plain…）或占位符，统一归为应用内歌词
    return @"应用内歌词";
}

/// 「正在显示」这一行的实时内容
static void LRCStatusText(NSString **titleOut, NSString **detailOut)
{
    NSInteger n = (NSInteger)gTexts.count;
    NSInteger idx = LRCActiveIndex();
    NSString *line = LRCDisplayLineAt(idx);
    if (!gRealTitle.length) {
        if (titleOut) *titleOut = @"等待播放";
        if (detailOut) *detailOut = @"播放歌曲后自动开始显示";
        return;
    }
    if (!LRCEngineEnabled()) {
        if (titleOut) *titleOut = @"已关闭";
        if (detailOut) *detailOut = @"打开开关恢复歌词显示";
        return;
    }
    if (n < 2) {
        if (LRCNativeMode()) {
            if (gNativeFallback) {
                if (titleOut) *titleOut = @"正在兜底取词…";
                if (detailOut) *detailOut = @"原生取词失败，插件兜底补取中";
            } else {
                // 原生模式优先跟随应用内歌词，状态不能显示成「正在取词/已尝试 N 次」
                if (titleOut) *titleOut = @"等待 Coda 原生歌词";
                if (detailOut) *detailOut = @"跟随应用内歌词，暂未取到";
            }
        } else {
            if (titleOut) *titleOut = @"正在取词…";
            if (detailOut) *detailOut = gFetchNote.length
                ? [NSString stringWithFormat:@"已尝试 %d 次 · %@", gFetchCount, gFetchNote]
                : [NSString stringWithFormat:@"已尝试 %d 次", gFetchCount];
        }
        return;
    }
    if (titleOut) *titleOut = line.length ? line : @"前奏中";
    NSUInteger cur = (idx >= 0) ? (NSUInteger)(idx + 1) : 0;
    BOOL nativeFallback = LRCNativeMode() && gNativeFallback;
    NSString *srcName;
    if (nativeFallback) {
        srcName = [NSString stringWithFormat:@"原生取词失败使用%@", LRCSourceName(gLyricSource)];
    } else if (!LRCNativeMode() || gNativeFallback) {
        srcName = LRCSourceName(gLyricSource);
    } else {
        srcName = @"Coda原生";
    }
    // 来源诊断：解析出的来源标签发生变化时落一条日志，便于核对状态行是否被降级成「应用内歌词」
    static NSString *gLastSourceDiag = nil;
    NSString *diag = [NSString stringWithFormat:@"mode=%d fb=%d src=%@",
                      (int)LRCNativeMode(), (int)gNativeFallback, gLyricSource ?: @""];
    if (diag.length && ![diag isEqualToString:gLastSourceDiag]) {
        gLastSourceDiag = diag;
        LRC(@"来源诊断 %@ resolved=%@", diag, srcName);
    }
    // 翻译可用状态（仅插件源；原文模式不标注，原生模式不显示辅助词）
    NSString *auxInfo = @"";
    if (!LRCNativeMode()) {
        NSArray<NSString *> *tr;
        @synchronized ([NSNull null]) { tr = [gTrans copy]; }
        NSUInteger trN = 0;
        for (NSString *x in tr) if (x.length) trN++;
        if ([LRCTextMode() isEqualToString:@"trans"]) auxInfo = trN > 0 ? @" · 翻译" : @" · 无翻译";
        // original：不显示辅词标注
    }
    if (detailOut) *detailOut = [NSString stringWithFormat:@"第 %lu/%ld 句 · %@%@%@",
                                 (unsigned long)cur, (long)n, srcName, auxInfo,
                                 gRate > 0.05 ? @"" : @" · 已暂停"];
}

#pragma mark - v10.9 照参考插件：设置页里加入口 + 分组表格设置页

@interface LRCSetEntryTarget : NSObject
- (void)fire;
@end
static LRCSetEntryTarget *LRCSetEntryShared(void);
static void LRCSettingsShow(void);

static char kAssocSeg;

/// Coda 品牌红（真机「完成」取色 237,73,74）
static UIColor *LRCCodaRed(void)
{
    return [UIColor colorWithRed:237.0/255.0 green:73.0/255.0 blue:74.0/255.0 alpha:1.0];
}

static NSArray *LRCSegTitles(NSString *key)
{
    if ([key isEqualToString:@"SubtitleMode"]) return @[@"歌名歌手", @"歌名", @"歌手"];
    if ([key isEqualToString:@"IntroMode"])    return @[@"词曲名单", @"歌名", @"首句"];
    if ([key isEqualToString:@"TextMode"])     return @[@"原文", @"翻译"];
    return @[@"自动", @"网易", @"QQ", @"酷狗", @"汽水", @"波点", @"LR", @"AM"];
}
static NSArray *LRCSegValues(NSString *key)
{
    if ([key isEqualToString:@"SubtitleMode"]) return @[@"songartist", @"song", @"artist"];
    if ([key isEqualToString:@"IntroMode"])    return @[@"credit", @"song", @"first"];
    if ([key isEqualToString:@"TextMode"])     return @[@"original", @"trans"];
    return @[@"auto", @"netease", @"qq", @"kugou", @"qishui", @"bodian", @"lrclib", @"amll"];
}

/// 读取最近 400 行日志，并在顶部加一行环境信息
static NSString *LRCRecentLogText(void)
{
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"=== CodaLyrics %@ | iOS %@ | %@ ===\n",
        kSetVer, [[UIDevice currentDevice] systemVersion], [[UIDevice currentDevice] model]];
    [out appendFormat:@"曲目: %@ - %@ | 句数: %lu | 最后推送: %@\n---\n",
        gRealTitle ?: @"(空)", gRealArtist ?: @"(空)",
        (unsigned long)gTexts.count, gLastShown ?: @"(空)"];

    NSArray *cands = @[@"/var/mobile/Library/CodaLockLyrics/diag.log"];
    NSString *docPath = nil;
    @try {
        NSString *home = NSHomeDirectory();
        docPath = [home stringByAppendingPathComponent:@"Documents/diag.txt"];
    } @catch (NSException *e) {}
    NSMutableArray *list = [NSMutableArray arrayWithArray:cands];
    if (docPath) [list addObject:docPath];

    NSString *all = nil;
    for (NSString *p in list) {
        NSString *c = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
        if (c.length) { all = c; break; }
    }
    if (!all.length) {
        [out appendString:@"(没有日志文件：插件可能没加载，或已被崩溃保护停用)\n"];
        return out;
    }
    NSArray *lines = [all componentsSeparatedByString:@"\n"];
    NSUInteger n = lines.count;
    NSUInteger from = n > 400 ? n - 400 : 0;
    [out appendString:[[lines subarrayWithRange:NSMakeRange(from, n - from)] componentsJoinedByString:@"\n"]];
    return out;
}

@class LRCPluginSettingsVC;
// 更新状态跨 VC 实例共享：避免设置页被反复拉起时重复发请求、重复整表刷新
static BOOL gUpdateBusy = NO;
static NSString *gUpdateLatest = nil;
static NSString *gUpdateNote = nil;
static NSTimeInterval gUpdateCheckedAt = 0;
// 设置页单实例复用：反复拉起直接复用已存活的 VC，避免叠多份表格/定时器造成抖动
static __weak LRCPluginSettingsVC *gSettingsVC = nil;

@interface LRCPluginSettingsVC : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tv;
@property (nonatomic, strong) NSTimer *liveTimer;
@property (nonatomic, weak) UILabel *liveTitle;
@property (nonatomic, weak) UILabel *liveDetail;
@property (nonatomic, weak) UILabel *offsetValue;
@property (nonatomic, weak) UISwitch *enabledSwitch;
@end

@implementation LRCPluginSettingsVC

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"歌词设置";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    UITableView *tv = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = UITableViewAutomaticDimension;
    tv.estimatedRowHeight = 50;
    tv.separatorInset = UIEdgeInsetsMake(0, 16, 0, 16);
    [self.view addSubview:tv];
    self.tv = tv;
    self.view.tintColor = LRCCodaRed();

    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                             style:UIBarButtonItemStylePlain
                                                            target:self action:@selector(close)];
    done.tintColor = LRCCodaRed();
    // Coda 原生「完成」是 17pt semibold，这里保持同字体同颜色
    NSDictionary *doneAttr = @{NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold],
                               NSForegroundColorAttributeName: LRCCodaRed()};
    [done setTitleTextAttributes:doneAttr forState:UIControlStateNormal];
    [done setTitleTextAttributes:doneAttr forState:UIControlStateHighlighted];
    self.navigationItem.rightBarButtonItem = done;

    // 滚动时别让单元格透到导航栏后面
    UINavigationBarAppearance *ap = [[UINavigationBarAppearance alloc] init];
    [ap configureWithOpaqueBackground];
    ap.backgroundColor = [UIColor systemGroupedBackgroundColor];
    ap.shadowColor = [UIColor clearColor];
    self.navigationItem.standardAppearance = ap;
    self.navigationItem.scrollEdgeAppearance = ap;
    self.navigationItem.compactAppearance = ap;
    LRC(@"设置页已打开");
}

- (void)close {
    if (gSettingsVC == self) gSettingsVC = nil;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    gSettingsVC = self;
    // 「正在显示」要跟着播放走：页面出现就每 0.5 秒刷新一次，不整表重载
    [self.liveTimer invalidate];
    self.liveTimer = [NSTimer timerWithTimeInterval:0.5
                                               target:self
                                             selector:@selector(refreshLive)
                                             userInfo:nil repeats:YES];
    // common modes：滚动（tracking mode）期间也照常刷新
    [[NSRunLoop mainRunLoop] addTimer:self.liveTimer forMode:NSRunLoopCommonModes];
    [self refreshLive];
    LRC(@"设置页状态行已开始实时刷新");

    // 打开设置页静默比对一次远端版本：60 秒内已查过不重复请求，检查中不并发；结果写在检查更新行副标题
    if (!gUpdateBusy && CFAbsoluteTimeGetCurrent() - gUpdateCheckedAt > 60) {
        gUpdateCheckedAt = CFAbsoluteTimeGetCurrent();
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!gUpdateBusy && weakSelf) [weakSelf checkUpdate];
        });
    }
    if (getenv("LRC_TEST_SCROLL")) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.tv layoutIfNeeded];
            if (self.tv.numberOfSections > 5)
                [self.tv scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:5]
                              atScrollPosition:UITableViewScrollPositionBottom animated:NO];
            CGFloat bottom = MAX(0, self.tv.contentSize.height - self.tv.bounds.size.height);
            [self.tv setContentOffset:CGPointMake(0, bottom) animated:NO];
        });
    }
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [self.liveTimer invalidate];
    self.liveTimer = nil;
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    if (gSettingsVC == self) gSettingsVC = nil;
}

- (void)dealloc { [_liveTimer invalidate]; }

- (void)refreshLive
{
    NSString *t = nil, *d = nil;
    LRCStatusText(&t, &d);
    if (![self.liveTitle.text isEqualToString:t]) self.liveTitle.text = t;
    if (![self.liveDetail.text isEqualToString:d]) self.liveDetail.text = d;
}

// 逻辑分节：0 播放器歌词 / 1 来源模式 / 2 动作(仅插件) / 3 显示样式 / 4 诊断 / 5 关于
- (NSInteger)lrcLogicalSection:(NSInteger)visible
{
    if (LRCNativeMode()) {
        if (visible == 0) return 0;
        if (visible == 1) return 1;
        if (visible == 2) return 3;
        if (visible == 3) return 4;
        return 5;
    }
    return visible;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv
{
    return LRCNativeMode() ? 5 : 6;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec
{
    NSInteger s = [self lrcLogicalSection:sec];
    if (s == 0) return @"播放器歌词";
    if (s == 1) return @"歌词来源模式";
    if (s == 2) return @"当前歌曲";
    if (s == 3) return @"显示样式";
    if (s == 5) return @"关于";
    return @"诊断";
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec
{
    NSInteger s = [self lrcLogicalSection:sec];
    if (s == 0) return nil;
    if (s == 1) return @"Coda原生歌词：跟随App内歌词。\n插件歌词源：插件自行联网取词。\n注：因dylib注入权限有限，未取到原生歌词时会自动使用插件歌词源取词。";
    if (s == 2) return @"换源会清掉当前歌曲的缓存，立刻用新来源重新检索。";
    if (s == 3) return @"改完立刻生效，不用切歌。偏移负值提前、正值延后。";
    if (s == 4) return @"日志记录取词与推送过程，用于排查显示问题。";
    return nil;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec
{
    NSInteger s = [self lrcLogicalSection:sec];
    if (s == 0) return 2;   // 开关 + 正在显示
    if (s == 1) return 1;   // 来源模式分段
    if (s == 2) return 4;   // 来源分段 / 外语显示 / 重新取词 / 清缓存
    if (s == 3) return 3;   // 歌手位置 / 前奏 / 偏移
    if (s == 5) return 2;   // 关于 + 检查更新
    return 1;               // 复制日志
}

- (UITableViewCell *)statusCell:(UITableView *)tv
{
    static NSString *cid = @"st2";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) {
        c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        UILabel *t = [UILabel new];
        t.font = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        t.textColor = [UIColor labelColor];
        t.numberOfLines = 1;
        t.lineBreakMode = NSLineBreakByTruncatingTail;
        t.tag = 901;
        UILabel *d = [UILabel new];
        d.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
        d.textColor = [UIColor secondaryLabelColor];
        d.numberOfLines = 1;
        d.lineBreakMode = NSLineBreakByTruncatingTail;
        d.tag = 902;
        t.translatesAutoresizingMaskIntoConstraints = NO;
        d.translatesAutoresizingMaskIntoConstraints = NO;
        [c.contentView addSubview:t];
        [c.contentView addSubview:d];
        [NSLayoutConstraint activateConstraints:@[
            [t.topAnchor constraintEqualToAnchor:c.contentView.topAnchor constant:11],
            [t.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
            // 与开关行同列：左右都用系统文本边距，整列等宽
            [t.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
            [d.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:3],
            [d.leadingAnchor constraintEqualToAnchor:t.leadingAnchor],
            [d.trailingAnchor constraintEqualToAnchor:t.trailingAnchor],
            [d.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor constant:-11],
            // 单行高锁定：与开关副标题行等高，内容切换不撑行高
            [d.heightAnchor constraintEqualToConstant:ceil(d.font.lineHeight)],
        ]];
    }
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    self.liveTitle = (UILabel *)[c.contentView viewWithTag:901];
    self.liveDetail = (UILabel *)[c.contentView viewWithTag:902];
    [self refreshLive];
    return c;
}

- (UISwitch *)makeSwitch:(BOOL)on action:(SEL)sel
{
    UISwitch *sw = [[UISwitch alloc] init];
    sw.onTintColor = LRCCodaRed();
    sw.on = on;
    [sw addTarget:self action:sel forControlEvents:UIControlEventValueChanged];
    return sw;
}

- (UITableViewCell *)segCell:(UITableView *)tv key:(NSString *)key
{
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    if ([key isEqualToString:@"SubtitleMode"]) c.textLabel.text = @"歌手栏位显示";
    else if ([key isEqualToString:@"IntroMode"]) c.textLabel.text = @"前奏期间显示";
    else if ([key isEqualToString:@"TextMode"]) c.textLabel.text = @"外语歌词显示";
    else c.textLabel.text = @"";
    c.textLabel.font = [UIFont systemFontOfSize:17];

    NSArray *titles = LRCSegTitles(key), *vals = LRCSegValues(key);
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:titles];
    NSString *cur = LRCUISnapshot()[key];
    NSInteger idx = cur ? [vals indexOfObject:cur] : 0;
    seg.selectedSegmentIndex = (idx == NSNotFound) ? 0 : idx;
    seg.apportionsSegmentWidthsByContent = YES;
    seg.selectedSegmentTintColor = LRCCodaRed();
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(segChanged:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(seg, &kAssocSeg, key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    [c.contentView addSubview:seg];
    // 标题不许顶进分段控件：空间不够时标题截断
    [NSLayoutConstraint activateConstraints:@[
        [c.textLabel.trailingAnchor constraintLessThanOrEqualToAnchor:seg.leadingAnchor constant:-8],
    ]];
    [NSLayoutConstraint activateConstraints:@[
        [seg.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
        [seg.centerYAnchor constraintEqualToAnchor:c.contentView.centerYAnchor],
        [seg.heightAnchor constraintEqualToConstant:32],
        [seg.widthAnchor constraintEqualToConstant:232],
    ]];
    return c;
}

/// 歌词来源分段控件（按 auto / 网易 / QQ / 酷狗 / 汽水 / 波点 既定顺序排列，标题两字、等宽均分）
- (UITableViewCell *)sourceCell:(UITableView *)tv
{
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    UILabel *t = [[UILabel alloc] init];
    t.text = @"歌词来源";
    t.font = [UIFont systemFontOfSize:17];
    [c.contentView addSubview:t];

    NSArray *titles = LRCSegTitles(@"Source"), *vals = LRCSegValues(@"Source");
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:titles];
    // 标题统一两字、各段等宽均分，避免按内容自适应导致段宽参差
    seg.apportionsSegmentWidthsByContent = NO;
    NSString *cur = LRCUISnapshot()[@"Source"];
    NSInteger idx = cur ? [vals indexOfObject:cur] : 0;
    seg.selectedSegmentIndex = (idx == NSNotFound) ? 0 : idx;
    seg.selectedSegmentTintColor = LRCCodaRed();
    [seg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13],
                                  NSForegroundColorAttributeName: [UIColor darkTextColor]}
                       forState:UIControlStateNormal];
    [seg setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13],
                                  NSForegroundColorAttributeName: [UIColor whiteColor]}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(segChanged:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(seg, &kAssocSeg, @"Source", OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [c.contentView addSubview:seg];

    for (UIView *x in @[t, seg]) x.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
        [t.topAnchor constraintEqualToAnchor:c.contentView.topAnchor constant:10],
        [seg.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
        [seg.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
        [seg.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:8],
        [seg.heightAnchor constraintEqualToConstant:32],
        [seg.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor constant:-12],
    ]];
    return c;
}

- (UITableViewCell *)modeCell:(UITableView *)tv
{
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    UILabel *t = [[UILabel alloc] init];
    t.text = @"选择歌词来源";
    t.font = [UIFont systemFontOfSize:17];
    [c.contentView addSubview:t];

    NSArray *titles = @[@"Coda 原生歌词", @"插件歌词源"];
    NSArray *vals = @[@"native", @"plugin"];
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:titles];
    NSString *cur = LRCUISnapshot()[@"LyricMode"];
    NSInteger idx = [vals indexOfObject:cur];
    seg.selectedSegmentIndex = (idx == NSNotFound) ? 1 : idx;   // 默认插件源
    seg.selectedSegmentTintColor = LRCCodaRed();
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]}
                       forState:UIControlStateSelected];
    [seg addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
    [c.contentView addSubview:seg];

    for (UIView *x in @[t, seg]) x.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
        [t.topAnchor constraintEqualToAnchor:c.contentView.topAnchor constant:10],
        [seg.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
        [seg.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
        [seg.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:8],
        [seg.heightAnchor constraintEqualToConstant:32],
        [seg.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor constant:-12],
    ]];
    return c;
}

- (UITableViewCell *)offsetCell:(UITableView *)tv
{
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    UILabel *t = [[UILabel alloc] init];
    t.text = @"歌词时间偏移";
    t.font = [UIFont systemFontOfSize:17];
    [c.contentView addSubview:t];

    UILabel *v = [[UILabel alloc] init];
    v.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    v.textColor = LRCCodaRed();
    v.textAlignment = NSTextAlignmentRight;
    [c.contentView addSubview:v];
    self.offsetValue = v;

    UISlider *sl = [[UISlider alloc] init];
    sl.minimumValue = -5.0;
    sl.maximumValue = 5.0;
    sl.value = [LRCUISnapshot()[@"Offset"] floatValue];
    sl.minimumTrackTintColor = LRCCodaRed();
    sl.maximumTrackTintColor = [UIColor systemFillColor];
    [sl addTarget:self action:@selector(offsetChanged:) forControlEvents:UIControlEventValueChanged];
    [sl addTarget:self action:@selector(offsetDone:) forControlEvents:UIControlEventTouchUpInside];
    [c.contentView addSubview:sl];

    for (UIView *x in @[t, v, sl]) x.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
        [t.topAnchor constraintEqualToAnchor:c.contentView.topAnchor constant:10],
        [v.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
        [v.firstBaselineAnchor constraintEqualToAnchor:t.firstBaselineAnchor],
        [v.leadingAnchor constraintGreaterThanOrEqualToAnchor:t.trailingAnchor constant:8],
        [sl.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
        [sl.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
        [sl.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:6],
        [sl.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor constant:-10],
    ]];
    [self updateOffsetLabel];
    return c;
}

- (UITableViewCell *)linkCell:(UITableView *)tv title:(NSString *)title sub:(NSString *)sub red:(BOOL)red
{
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    c.textLabel.text = title;
    c.textLabel.font = [UIFont systemFontOfSize:17];
    if (red) c.textLabel.textColor = LRCCodaRed();
    c.detailTextLabel.text = sub;
    c.detailTextLabel.font = [UIFont systemFontOfSize:12];
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip
{
    NSInteger sec = [self lrcLogicalSection:ip.section];
    if (sec == 0) {
        if (ip.row == 0) {
            UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            c.textLabel.text = @"启用播放器歌词";
            c.textLabel.font = [UIFont systemFontOfSize:17];
            c.detailTextLabel.text = @"关闭后恢复原生歌名与歌手";
            c.detailTextLabel.font = [UIFont systemFontOfSize:12];
            c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            UISwitch *sw = [self makeSwitch:[LRCUISnapshot()[@"Enabled"] boolValue] action:@selector(enabledChanged:)];
            c.accessoryView = sw;
            self.enabledSwitch = sw;
            return c;
        }
        return [self statusCell:tv];
    }
    if (sec == 1) return [self modeCell:tv];
    if (sec == 2) {
        if (ip.row == 0) return [self sourceCell:tv];
        if (ip.row == 1) return [self segCell:tv key:@"TextMode"];
        if (ip.row == 2) return [self linkCell:tv title:@"重新获取歌词" sub:@"立即重新联网检索并更新" red:NO];
        return [self linkCell:tv title:@"清除歌词缓存" sub:@"下次播放重新联网取词" red:YES];
    }
    if (sec == 3) {
        if (ip.row == 0) return [self segCell:tv key:@"SubtitleMode"];
        if (ip.row == 1) return [self segCell:tv key:@"IntroMode"];
        return [self offsetCell:tv];
    }
    if (sec == 5) {
        if (ip.row == 0) return [self aboutCell:tv];
        return [self updateCell:tv];
    }
    return [self linkCell:tv title:@"复制最近日志" sub:@"复制最近 400 行运行日志到剪贴板" red:NO];
}

- (UITableViewCell *)aboutCell:(UITableView *)tv
{
    static NSString *cid = @"about";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) {
        c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        UITextView *b = [UITextView new];
        b.editable = NO;
        b.scrollEnabled = NO;
        b.selectable = YES;
        b.dataDetectorTypes = UIDataDetectorTypeLink;
        b.backgroundColor = UIColor.clearColor;
        b.textContainerInset = UIEdgeInsetsZero;
        b.textContainer.lineFragmentPadding = 0;
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [c.contentView addSubview:b];

        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
        ps.lineSpacing = 2;
        NSDictionary *body = @{NSFontAttributeName: [UIFont systemFontOfSize:12],
                               NSForegroundColorAttributeName: [UIColor secondaryLabelColor],
                               NSParagraphStyleAttributeName: ps};
        NSMutableAttributedString *attr = [NSMutableAttributedString new];
        [attr appendAttributedString:[[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@%@\n\n", kProductName, kSetVer]
            attributes:body]];
        [attr appendAttributedString:[[NSAttributedString alloc]
            initWithString:@"by: 锅小洋   由AI 制作\n\n"
            attributes:body]];
        [attr appendAttributedString:[[NSAttributedString alloc]
            initWithString:@"歌词来自 Coda 原生歌词或网易云音乐、QQ 音乐、酷狗音乐、汽水音乐、波点音乐等公开歌词库，仅本地显示，不存储、不转传音频；词曲版权归原作者及唱片公司所有。\n\n" attributes:body]];
        [attr appendAttributedString:[[NSAttributedString alloc]
            initWithString:@"仅供个人学习研究，不保证歌词准确、完整或持续可用，风险自担。源码公开仅供学习交流。\n\n" attributes:body]];
        [attr appendAttributedString:[[NSAttributedString alloc]
            initWithString:@"GitHub仓库："
            attributes:body]];
        [attr appendAttributedString:[[NSAttributedString alloc]
            initWithString:kGitHubURL
            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:12],
                         NSForegroundColorAttributeName: LRCCodaRed(),
                         NSParagraphStyleAttributeName: ps,
                         NSLinkAttributeName: kGitHubURL}]];
        b.attributedText = attr;

        [NSLayoutConstraint activateConstraints:@[
            [b.topAnchor constraintEqualToAnchor:c.contentView.topAnchor constant:11],
            [b.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
            [b.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
            [b.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor constant:-11],
        ]];
    }
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}

- (BOOL)updateHasNewer
{
    if (!gUpdateLatest.length) return NO;
    return LRCVersionGreaterThan(LRCVersionParts(gUpdateLatest),
                                 LRCVersionParts([kSetVer substringFromIndex:1]));
}

// 关于节：原生模式物理第 4 节，插件模式物理第 5 节
- (NSInteger)lrcAboutSection
{
    return LRCNativeMode() ? 4 : 5;
}

// 直接配置一枚更新行单元格，不触发 reload/replace，避免闪黑/跳动
- (void)configureUpdateCell:(UITableViewCell *)c
{
    c.backgroundColor = [UIColor systemBackgroundColor];
    c.contentView.backgroundColor = [UIColor systemBackgroundColor];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.textLabel.text = @"检查更新";
    c.textLabel.font = [UIFont systemFontOfSize:17];
    c.detailTextLabel.text = gUpdateNote.length ? gUpdateNote : @"点击检查 GitHub 上的最新版本";
    c.detailTextLabel.font = [UIFont systemFontOfSize:12];
    c.detailTextLabel.textColor = [self updateHasNewer] ? LRCCodaRed() : [UIColor secondaryLabelColor];
    c.accessoryType = [self updateHasNewer] ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
}

// 只更新屏幕上已可见的那枚更新行；不可见则跳过，等下次出队时按全局状态重建
- (void)refreshUpdateRow
{
    if (!self.isViewLoaded || !self.tv) return;
    NSInteger sec = [self lrcAboutSection];
    if (sec >= self.tv.numberOfSections) return;
    if ([self.tv numberOfRowsInSection:sec] < 2) return;
    NSIndexPath *ip = [NSIndexPath indexPathForRow:1 inSection:sec];
    UITableViewCell *c = [self.tv cellForRowAtIndexPath:ip];
    if (c) [self configureUpdateCell:c];
}

- (UITableViewCell *)updateCell:(UITableView *)tv
{
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    [self configureUpdateCell:c];
    return c;
}

- (void)checkUpdate
{
    if (gUpdateBusy) return;
    // 60 秒节流在函数内再兜一道：即便上层重复触发也不会重复发请求
    if (CFAbsoluteTimeGetCurrent() - gUpdateCheckedAt < 60) return;
    gUpdateCheckedAt = CFAbsoluteTimeGetCurrent();
    gUpdateBusy = YES;
    gUpdateNote = @"正在检查…";
    [self refreshUpdateRow];

    NSString *api = @"https://api.github.com/repos/GJY1026/coda-lyrics/releases/latest";
    NSString *tagsApi = @"https://api.github.com/repos/GJY1026/coda-lyrics/tags";

    __weak typeof(self) weakSelf = self;
    void (^finish)(NSString *, NSString *) = ^(NSString *latest, NSString *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gUpdateBusy = NO;
            if (err) {
                gUpdateLatest = nil;
                gUpdateNote = [NSString stringWithFormat:@"检查失败：%@", err];
                LRC(@"检查更新失败：%@", err);
            } else if (latest.length) {
                gUpdateLatest = latest;
                if ([self updateHasNewer]) {
                    gUpdateNote = [NSString stringWithFormat:@"发现新版本 %@，点击前往下载", latest];
                } else {
                    gUpdateNote = [NSString stringWithFormat:@"当前已是最新（%@）", kSetVer];
                }
                LRC(@"检查更新：远程 %@，本地 %@", latest, kSetVer);
            } else {
                gUpdateLatest = nil;
                gUpdateNote = @"未读取到远端版本号";
            }
            // VC 已销毁（页面已关闭）就不再触碰 table；存活则只刷新更新行
            if (weakSelf) [weakSelf refreshUpdateRow];
        });
    };

    LRCRequestH(api, nil, LRCSafariUA, ^(NSData *d, NSInteger code, NSString *err) {
        // latest 未标记成 Release，或接口限流：回退 tags 列表取首个标签
        if (code == 404 || code == 403) {
            LRCRequestH(tagsApi, nil, LRCSafariUA, ^(NSData *d2, NSInteger code2, NSString *err2) {
                finish(LRCFirstTagName(d2), err2 ?: (code2 == 200 ? nil : @"网络异常"));
            });
            return;
        }
        if (err || code != 200) {
            finish(nil, err ?: [NSString stringWithFormat:@"网络异常（%ld）", (long)code]);
            return;
        }
        finish(LRCFirstTagName(d), nil);
    });
}

#pragma mark - 交互

- (void)enabledChanged:(UISwitch *)sw
{
    LRCUISave(@"Enabled", @(sw.on));
    LRCApplyNow();
    [self refreshLive];
    LRC(@"开关 启用播放器歌词 = %d", sw.on);
}

- (void)segChanged:(UISegmentedControl *)seg
{
    NSString *key = objc_getAssociatedObject(seg, &kAssocSeg);
    NSArray *vals = LRCSegValues(key);
    if (!key.length || seg.selectedSegmentIndex < 0 ||
        seg.selectedSegmentIndex >= (NSInteger)vals.count) return;
    NSString *val = vals[seg.selectedSegmentIndex];
    LRCUISave(key, val);
    if ([key isEqualToString:@"Source"]) {
        // 缓存不分来源：不清掉的话换完源还是读旧词；清完立刻按新来源重新检索
        LRCRemoveCacheFile(gRealTitle, gRealArtist);
        // 播放中手动切源：本次代次内不回退其他源，选中源没取到也保持空词；
        // 下一首换歌时再按选中源优先、取不到再回退优选。
        gManualSwitchGen = gTrackGen;
        LRC(@"歌词来源切换为 %@，清缓存并重新检索", val);
        LRCUIRenewLyrics();
        [self refreshLive];
        return;
    }
    LRCApplyNow();
    if ([key isEqualToString:@"TextMode"]) {
        // 切到「翻译」后：自动优选模式下，若当前 winner 完全没有翻译，
        // 说明先前是按原文取的词，后台重新检索，让带翻译的源抢占上来；
        // 显式选定来源时尊重用户选择，不重抢。注意：只做后台重取，保留现有原文兜底，不清空内存歌词。
        if (LRCNeededAuxKind() && !LRCIsExplicitSource() && LRCWinnerAuxCount() == 0) {
            LRCRemoveCacheFile(gRealTitle, gRealArtist);
            LRCUIRefetchAuxOnly();
            [self refreshLive];
        }
    }
}

- (void)modeChanged:(UISegmentedControl *)seg
{
    NSArray *vals = @[@"native", @"plugin"];
    if (seg.selectedSegmentIndex < 0 || seg.selectedSegmentIndex >= (NSInteger)vals.count) return;
    NSString *mode = vals[seg.selectedSegmentIndex];
    LRCUISave(@"LyricMode", mode);
    LRCSettingsReload();
    // 原生 / 插件两种来源的内存歌词与磁盘缓存互不混用：切开关即清空另一来源残留，按新来源重新取词
    LRCResetForSourceSwitch();
    LRC(@"歌词来源模式切换为 %@", mode);
    // 分节内容随模式变化，整表刷新；同时重推当前句
    [self.tv reloadData];
    LRCApplyNow();
    // 切到插件源后立刻尝试自取，不等下一轮定时 tick；原生模式内部直接 early return
    LRCFetchMaybe();
    [self refreshLive];
}

- (void)updateOffsetLabel
{
    double v = [LRCUISnapshot()[@"Offset"] doubleValue];
    NSString *s = fabs(v) < 0.05 ? @"0.0 秒" : [NSString stringWithFormat:@"%+.1f 秒", v];
    if (self.offsetValue.text != s) self.offsetValue.text = s;
}

- (void)offsetChanged:(UISlider *)sl
{
    double v = roundf(sl.value * 10.0) / 10.0;
    LRCUISave(@"Offset", @(v));
    [self updateOffsetLabel];
    [self refreshLive];
}

- (void)offsetDone:(UISlider *)sl
{
    // 拖动过程中不重推，松手才真正改播放信息，避免拖一下弹几十次
    LRCApplyNow();
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip
{
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSInteger sec = [self lrcLogicalSection:ip.section];
    if (sec == 2) {
        if (ip.row == 2) {       // 重新获取歌词
            LRCUIRenewLyrics();
            [self refreshLive];
            return;
        }
        if (ip.row == 3) {       // 清除歌词缓存
            NSString *p = LRCCachePath(LRCBareTitle(gRealTitle ?: @""), gRealArtist ?: @"");
            LRCRemoveCacheFile(gRealTitle, gRealArtist);
            LRC(@"已清除缓存 %@", p ?: @"-");
            LRCUIRenewLyrics();
            [self refreshLive];
            return;
        }
    }
    if (sec == 5) {
        if (ip.row == 0) {
            NSURL *u = [NSURL URLWithString:kGitHubURL];
            if (u) [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
            return;
        }
        if ([self updateHasNewer]) {
            NSURL *u = [NSURL URLWithString:[kGitHubURL stringByAppendingPathComponent:@"releases/latest"]];
            if (u) [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
            return;
        }
        // 手动点击强制检查：清掉节流时间，不受 60 秒限制
        gUpdateCheckedAt = 0;
        [self checkUpdate];
        return;
    }
    if (sec == 4 && ip.row == 0) {
        NSString *txt = LRCRecentLogText();
        [UIPasteboard generalPasteboard].string = txt ?: @"";
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"日志已复制"
                                                                  message:[NSString stringWithFormat:@"已复制 %lu 行到剪贴板",
                                                                           (unsigned long)[txt componentsSeparatedByString:@"\n"].count]
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
}

@end

static UIViewController *LRCTopVC(void)
{
    UIWindow *w = LRCKeyWindow();
    UIViewController *vc = w.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

/// 递归遍历 VC 树（子级 + 弹层），在每个可识别的设置页上补挂入口。
static void LRCWalkVCInstallEntry(UIViewController *vc)
{
    if (!vc) return;
    @try {
        LRCInstallEntryOn(vc);
        for (UIViewController *c in vc.childViewControllers) LRCWalkVCInstallEntry(c);
        if (vc.presentedViewController) LRCWalkVCInstallEntry(vc.presentedViewController);
    } @catch (NSException *e) {}
}

/// 跨窗口兜底：遍历所有可见窗口的根 VC 树，避免 gnoix 容器把设置页放进次要场景/窗口而漏掉入口。
static void LRCEnsureEntryAcrossWindows(void)
{
    @try {
        NSMutableArray *windows = [NSMutableArray array];
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) [windows addObjectsFromArray:((UIWindowScene *)sc).windows];
        }
        [windows addObjectsFromArray:[UIApplication sharedApplication].windows];
        for (UIWindow *w in windows) {
            if (w.hidden || w.alpha < 0.01 || !w.rootViewController) continue;
            LRCWalkVCInstallEntry(w.rootViewController);
        }
    } @catch (NSException *e) {}
}

static BOOL LRCIsOurSettingsVC(UIViewController *vc)
{
    if (!vc) return NO;
    if ([vc isKindOfClass:[LRCPluginSettingsVC class]]) return YES;
    if ([vc isKindOfClass:[UINavigationController class]])
        return LRCIsOurSettingsVC(((UINavigationController *)vc).topViewController);
    return NO;
}

// 递归子级 + 弹层：只要设置页已在层级里，就不再重复拉起，避免叠多份表格/定时器导致滑动抖动
static BOOL LRCSubtreeHasOurSettingsVC(UIViewController *vc)
{
    if (!vc) return NO;
    if (LRCIsOurSettingsVC(vc)) return YES;
    for (UIViewController *c in vc.childViewControllers)
        if (LRCSubtreeHasOurSettingsVC(c)) return YES;
    if (vc.presentedViewController && LRCSubtreeHasOurSettingsVC(vc.presentedViewController)) return YES;
    return NO;
}

static void LRCSettingsShow(void)
{
    UIViewController *top = LRCTopVC();
    if (!top) return;
    // 已在前台的设置页直接复用，不再叠新表格/定时器
    LRCPluginSettingsVC *existing = gSettingsVC;
    if (existing && existing.view.window) return;
    if (LRCSubtreeHasOurSettingsVC(top)) return;

    LRCPluginSettingsVC *vc = existing ?: [[LRCPluginSettingsVC alloc] init];
    gSettingsVC = vc;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *pc = nav.sheetPresentationController;
        pc.detents = @[UISheetPresentationControllerDetent.largeDetent];
        pc.prefersGrabberVisible = YES;
        pc.preferredCornerRadius = 16;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *t2 = LRCTopVC();
        if (t2 && !t2.presentedViewController) [t2 presentViewController:nav animated:YES completion:nil];
    });
    LRC(@"设置页已打开 from %@", NSStringFromClass([top class]));
}

#pragma mark - 在 App 设置页挂入口

@implementation LRCSetEntryTarget
- (void)fire { LRCSettingsShow(); }
@end

static LRCSetEntryTarget *LRCSetEntryShared(void)
{
    static LRCSetEntryTarget *t = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [LRCSetEntryTarget new]; });
    return t;
}

static BOOL LRCStrIsSettings(NSString *s)
{
    if (!s.length) return NO;
    NSString *t = s.lowercaseString;
    return [t containsString:@"设置"] || [t containsString:@"settings"] ||
           [t containsString:@"偏好"] || [t containsString:@"preference"];
}

static BOOL LRCSelfSettings(UIViewController *vc)
{
    if ([vc isKindOfClass:[UINavigationController class]])
        return LRCSelfSettings(((UINavigationController *)vc).topViewController);
    if (vc.childViewControllers.count && [vc.childViewControllers.firstObject isKindOfClass:[LRCPluginSettingsVC class]])
        return YES;
    UIViewController *v = vc;
    for (int i = 0; i < 6 && v; i++) {
        if ([v isKindOfClass:[LRCPluginSettingsVC class]]) return YES;
        if ([v isKindOfClass:NSClassFromString(@"LRCPluginSettingsVC")]) return YES;
        v = v.parentViewController ?: v.presentingViewController;
    }
    return NO;
}

/// 顶部区域是否有一枚文本恰为「设置 / Settings」的 label（应对纯 SwiftUI 页面标题不在 navigationItem 上的情况）
static BOOL LRCStrIsSettingsExact(NSString *s)
{
    if (!s.length) return NO;
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray *ok = @[@"设置", @"設定", @"Settings", @"settings", @"偏好设置", @"设置与帮助", @"设定"];
    return [ok containsObject:t];
}

static BOOL LRCViewHasTopSettingsLabel(UIView *v, int depth)
{
    if (!v || depth > 24) return NO;
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (LRCStrIsSettingsExact(l.text) && l.frame.size.height <= 40) return YES;
        return NO;
    }
    for (UIView *s in v.subviews) if (LRCViewHasTopSettingsLabel(s, depth + 1)) return YES;
    return NO;
}

static BOOL LRCIsSettingsVC(UIViewController *vc)
{
    if (!vc) return NO;
    if ([vc isKindOfClass:[UINavigationController class]]) return NO;
    if ([vc isKindOfClass:[UITabBarController class]]) return NO;
    if (LRCSelfSettings(vc)) return NO;
    if (LRCStrIsSettings(vc.navigationItem.title)) return YES;
    if (LRCStrIsSettings(vc.title)) return YES;
    if (LRCStrIsSettings(vc.restorationIdentifier)) return YES;
    if (LRCStrIsSettings(vc.navigationItem.accessibilityLabel)) return YES;
    if (LRCStrIsSettings(vc.view.accessibilityLabel)) return YES;
    if (LRCStrIsSettings(vc.view.accessibilityIdentifier)) return YES;
    NSString *cn = NSStringFromClass([vc class]);
    if ([cn rangeOfString:@"Setting" options:NSCaseInsensitiveSearch].location != NSNotFound &&
        ![cn hasPrefix:@"NS"] && ![cn hasPrefix:@"UI"]) return YES;
    if ([cn rangeOfString:@"Preference" options:NSCaseInsensitiveSearch].location != NSNotFound &&
        ![cn hasPrefix:@"NS"] && ![cn hasPrefix:@"UI"]) return YES;
    if (vc.navigationController && vc.isViewLoaded) {
        CGFloat maxY = vc.view.safeAreaInsets.top + 60;
        for (UIView *s in vc.view.subviews) {
            if (s.frame.origin.y > maxY) continue;
            if (LRCViewHasTopSettingsLabel(s, 0)) return YES;
        }
    }
    return NO;
}

static UINavigationBar *LRCFindNavBar(UIView *v, int depth)
{
    if (!v || depth > 30) return nil;
    if ([v isKindOfClass:[UINavigationBar class]]) return (UINavigationBar *)v;
    for (UIView *s in v.subviews) {
        UINavigationBar *b = LRCFindNavBar(s, depth + 1);
        if (b) return b;
    }
    return nil;
}

/// 移除之前兜底加到导航栏上的自绘入口按钮（切换到系统 barButtonItem 路径时调用，避免两个入口重叠）
static void LRCRemoveEntryFromBar(UINavigationBar *bar)
{
    if (!bar) return;
    UIView *v = [bar viewWithTag:0x2329];
    if (v) [v removeFromSuperview];
}

/// 收集当前 VC 已有的左按钮（数组 + 单枚两种写法），供多插件并存时保留其它入口。
static NSArray<UIBarButtonItem *> *LRCExistingLeftItems(UIViewController *vc)
{
    NSMutableArray *arr = [NSMutableArray array];
    if (vc.navigationItem.leftBarButtonItems) [arr addObjectsFromArray:vc.navigationItem.leftBarButtonItems];
    UIBarButtonItem *one = vc.navigationItem.leftBarButtonItem;
    if (one && ![arr containsObject:one]) [arr addObject:one];
    return arr;
}

static BOOL LRCItemIsOurs(UIBarButtonItem *it)
{
    return it && [it.title isEqualToString:kEntryName];
}

/// 构造我们自己的左导航栏按钮（共用样式）
static UIBarButtonItem *LRCMakeEntryItem(void)
{
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:kEntryName
                                                             style:UIBarButtonItemStylePlain
                                                            target:LRCSetEntryShared()
                                                            action:@selector(fire)];
    [item setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:kEntryFontSize weight:UIFontWeightSemibold],
                                   NSForegroundColorAttributeName: LRCCodaRed()}
                        forState:UIControlStateNormal];
    return item;
}

/// 递归统计导航栏左侧已有控件的最右缘（供多插件并存时把我们的按钮排在其后）。
static CGFloat LRCMaxRightOfLeftControls(UIView *v, CGFloat barW)
{
    if (!v) return 16.0;
    CGFloat maxRight = 16.0;
    if (!v.hidden && v.alpha > 0.01 && v.frame.size.width > 0 &&
        CGRectGetMidX(v.frame) < barW / 2.0) {
        maxRight = MAX(maxRight, CGRectGetMaxX(v.frame));
    }
    for (UIView *s in v.subviews) maxRight = MAX(maxRight, LRCMaxRightOfLeftControls(s, barW));
    return maxRight;
}

/// 设置页入口：真正的左导航栏文字按钮 → 与页面自带「完成」同一条基线、左右边距自然对称
/// 多插件并存：保留其它插件已挂的左按钮，我们排在其后，不覆盖、不遮挡。
static void LRCAddEntryToBar(UINavigationBar *bar)
{
    if (!bar || [bar viewWithTag:0x2329]) return;
    CGFloat maxRight = LRCMaxRightOfLeftControls(bar, bar.bounds.size.width) + 8.0;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.tag = 0x2329;
    [b setTitle:kEntryName forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:kEntryFontSize weight:UIFontWeightSemibold];
    b.tintColor = LRCCodaRed();
    b.titleLabel.textColor = LRCCodaRed();
    b.backgroundColor = UIColor.clearColor;
    [b addTarget:LRCSetEntryShared() action:@selector(fire) forControlEvents:UIControlEventTouchUpInside];
    [b sizeToFit];
    CGSize bs = b.frame.size;
    b.frame = CGRectMake(maxRight, (bar.bounds.size.height - bs.height) / 2.0, bs.width, bs.height);
    b.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    [bar addSubview:b];
    LRC(@"入口已加到导航栏左侧(自绘) bar=%.0fx%.0f frame=%@", bar.bounds.size.width, bar.bounds.size.height,
        NSStringFromCGRect(b.frame));
}

#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>

/// 主二进制是否仍引用某个 dylib（TrollFools 注入会写 LC_LOAD_DYLIB）。
/// 仍被引用的文件绝不能改名，否则下次启动 dyld 缺文件直接闪退。
static BOOL LRCMainBinaryReferences(NSString *baseName)
{
    const struct mach_header *mh = _dyld_get_image_header(0);
    if (!mh) return NO;
    BOOL is64 = (mh->magic == MH_MAGIC_64);
    const uint8_t *p = (const uint8_t *)mh + (is64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize == 0) break;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB) {
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            if (dc->dylib.name.offset < lc->cmdsize) {
                const char *nm = (const char *)lc + dc->dylib.name.offset;
                if ([[[NSString stringWithUTF8String:nm] lastPathComponent] isEqualToString:baseName]) return YES;
            }
        }
        p += lc->cmdsize;
    }
    return NO;
}

/// 旧版交付带版本号文件名（CodaLyrics_11.x.dylib），TrollFools 会当成新插件叠加注入。
/// 加载时把同目录「未被主二进制引用」的旧命名兄弟改名 .old；仍被注入的只提示不改动。
static void LRCCleanupOldCopies(void)
{
    @try {
        Dl_info info;
        if (!dladdr((void *)&LRCCleanupOldCopies, &info) || !info.dli_fname) return;
        NSString *me = [NSString stringWithUTF8String:info.dli_fname];
        NSString *dir = [me stringByDeletingLastPathComponent];
        NSString *myName = [me lastPathComponent];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *n in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
            if (![n hasPrefix:@"CodaLyrics"] || ![n hasSuffix:@".dylib"]) continue;
            if ([n isEqualToString:myName]) continue;
            if (LRCMainBinaryReferences(n)) {
                LRC(@"旧版仍被注入，请在 TrollFools 移除: %@", n);
                continue;
            }
            NSString *from = [dir stringByAppendingPathComponent:n];
            NSString *to = [from stringByAppendingString:@".old"];
            if ([fm moveItemAtPath:from toPath:to error:NULL])
                LRC(@"旧版插件已停用: %@ -> .old", n);
        }
    } @catch (NSException *e) { LRC(@"cleanup exception: %@", e.reason); }
}

/// 该 VC 是否只是外层包裹（子级是内层 hosting 或导航控制器，真正的导航栏在子级里）。
/// 外层若也往内层 bar 塞按钮，会和内层入口叠成两个；这种外层直接跳过，交给内层挂。
static BOOL LRCIsWrapperHosting(UIViewController *vc)
{
    if (!vc) return NO;
    for (UIViewController *c in vc.childViewControllers) {
        NSString *cn = NSStringFromClass([c class]);
        if ([cn rangeOfString:@"Hosting" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
        if ([c isKindOfClass:[UINavigationController class]]) return YES;
    }
    return NO;
}

static __weak UIViewController *gEntryVC = nil;

/// 移除某个 VC 上的全部入口痕迹（系统左按钮 + bar 自绘按钮 + 页面浮层按钮）。
/// 只移除我们自己的入口，保留其它插件已挂的左按钮，避免清场时误伤并存插件。
static void LRCEntryClear(UIViewController *vc)
{
    if (!vc) return;
    @try {
        if (vc.navigationController.navigationBar) LRCRemoveEntryFromBar(vc.navigationController.navigationBar);
        NSMutableArray *kept = [NSMutableArray array];
        for (UIBarButtonItem *it in LRCExistingLeftItems(vc)) if (!LRCItemIsOurs(it)) [kept addObject:it];
        if (kept.count) {
            vc.navigationItem.leftBarButtonItems = kept;
        } else {
            vc.navigationItem.leftBarButtonItems = nil;
            vc.navigationItem.leftBarButtonItem = nil;
        }
        for (UIView *s in vc.view.subviews) if (s.tag == 0x2329) [s removeFromSuperview];
    } @catch (NSException *e) {}
}

static void LRCInstallEntryOn(UIViewController *vc)
{
    if (!vc || !vc.isViewLoaded) return;
    if (!LRCIsSettingsVC(vc)) return;
    // 外层包裹 hosting 跳过，避免与内层导航栏入口重复叠加
    if (LRCIsWrapperHosting(vc)) return;

    UINavigationController *navc = vc.navigationController;
    UINavigationBar *bar = (navc && navc.navigationBar) ? navc.navigationBar : LRCFindNavBar(vc.view, 0);

    // 有导航栏：由该 VC 作为唯一入口；承载者切换时清掉旧的，避免多个入口叠加
    if (bar) {
        if (gEntryVC && gEntryVC != vc) { LRCEntryClear(gEntryVC); }
        gEntryVC = vc;

        // 1) 系统导航控制器 → 用左 barButtonItem 组；保留其它插件已有入口，我们追加在末尾，互不覆盖/遮挡
        if (navc && navc.navigationBar && (navc.topViewController == vc || navc.viewControllers.count == 0)) {
            LRCRemoveEntryFromBar(navc.navigationBar);

            // 收集「其它插件」的左按钮（剔除我们自己的）
            NSMutableArray *kept = [NSMutableArray array];
            BOOL haveOurs = NO;
            for (UIBarButtonItem *it in LRCExistingLeftItems(vc)) {
                if (LRCItemIsOurs(it)) { haveOurs = YES; continue; }
                [kept addObject:it];
            }
            if (!haveOurs) {
                if (kept.count == 0) {
                    // 无其它插件入口：单枚左按钮（hosting 上属性写法最稳，可正常渲染）
                    vc.navigationItem.leftBarButtonItem = LRCMakeEntryItem();
                } else {
                    // 已有其它插件入口：保留其按钮，我们追加到左按钮组末尾，交给系统并排布局，不覆盖、不遮挡
                    [kept addObject:LRCMakeEntryItem()];
                    vc.navigationItem.leftBarButtonItems = kept;
                }
                // 仅在新安装时记录；入口已存在的重复校验不再刷屏
                LRC(@"入口已设为左导航栏按钮 %@ (并存其它入口 %lu 枚)",
                    NSStringFromClass([vc class]), (unsigned long)kept.count);
            }
            // SwiftUI 会重写 navigationItem，隔几个时间点补挂一次；补挂时仍保留其它插件按钮
            for (int i = 1; i <= 5; i++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.6 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (!vc.isViewLoaded || !vc.view.window) return;
                    NSMutableArray *keep = [NSMutableArray array];
                    BOOL stillOurs = NO;
                    for (UIBarButtonItem *it in LRCExistingLeftItems(vc)) {
                        if (LRCItemIsOurs(it)) { stillOurs = YES; continue; }
                        [keep addObject:it];
                    }
                    if (keep.count == 0) {
                        // 纯 solo：确保系统左按钮在
                        if (!stillOurs) vc.navigationItem.leftBarButtonItem = LRCMakeEntryItem();
                    } else {
                        // 并存：其它插件按钮保留，我们追加到左按钮组末尾
                        if (!stillOurs) { [keep addObject:LRCMakeEntryItem()]; vc.navigationItem.leftBarButtonItems = keep; }
                    }
                    if (!stillOurs) LRC(@"入口被 SwiftUI 清掉，已补挂 #%d", i);
                });
            }
            return;
        }

        // 2) SwiftUI 树内 bar → 往那根 bar 左侧塞同款文字按钮；已有我们的系统左按钮就不再自绘
        BOOL oursInSystem = NO;
        for (UIBarButtonItem *it in LRCExistingLeftItems(vc)) if (LRCItemIsOurs(it)) { oursInSystem = YES; break; }
        if (oursInSystem) { LRCRemoveEntryFromBar(bar); return; }
        LRCAddEntryToBar(bar);
        return;
    }

    // 3) 完全没有导航栏：已有别的承载者就不再贴浮层；浮层位置避开其它插件已贴的顶部按钮，避免叠压
    if (gEntryVC && gEntryVC != vc) return;
    gEntryVC = vc;
    UIView *root = vc.view;
    for (UIView *v in root.subviews) if (v.tag == 0x2329) { [root bringSubviewToFront:v]; return; }

    // 扫描顶部左侧已有的其它浮层控件，我们排在其右侧（空间不够则下移一行）
    CGFloat x = 21.0;
    CGFloat topBand = root.safeAreaInsets.top + 70.0;
    for (UIView *v in root.subviews) {
        if (v.tag == 0x2329) continue;
        if (!v.hidden && v.alpha > 0.01 && v.frame.size.width > 0 && CGRectGetMaxY(v.frame) <= topBand) {
            x = MAX(x, CGRectGetMaxX(v.frame) + 8.0);
        }
    }
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.tag = 0x2329;
    [b setTitle:kEntryName forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:kEntryFontSize weight:UIFontWeightSemibold];
    b.tintColor = LRCCodaRed();
    b.titleLabel.textColor = LRCCodaRed();
    b.backgroundColor = UIColor.clearColor;
    [b addTarget:LRCSetEntryShared() action:@selector(fire) forControlEvents:UIControlEventTouchUpInside];
    [b sizeToFit];
    CGSize bs = b.frame.size;
    if (x + bs.width > root.bounds.size.width - 16.0) {   // 右侧放不下 → 下移一行
        x = 21.0;
        CGFloat maxBottom = root.safeAreaInsets.top + 22.0;
        for (UIView *v in root.subviews) {
            if (v.tag == 0x2329 || v.hidden) continue;
            if (CGRectGetMaxY(v.frame) <= topBand) maxBottom = MAX(maxBottom, CGRectGetMaxY(v.frame) + 8.0);
        }
        b.frame = CGRectMake(x, maxBottom, bs.width, bs.height);
    } else {
        // 贴在状态栏下方，避免压住时间/电量
        b.frame = CGRectMake(x, root.safeAreaInsets.top + 6.0, bs.width, bs.height);
    }
    [root addSubview:b];
    LRC(@"入口已贴页面顶部(无 bar) %@ frame=%@", NSStringFromClass([vc class]), NSStringFromCGRect(b.frame));
}

static void LRCInstallSettingsEntryHook(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            LRC(@"设置页入口已就绪（复用已有 viewDidAppear 钩子）");
        } @catch (NSException *e) { LRC(@"挂 viewDidAppear 失败 %@", e.reason); }
    });
}

#pragma mark - 安装

static void LRCWriteDefaultSettings(void)
{
    @try {
        NSString *dir = @"/var/mobile/Library/CodaLockLyrics";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        if (![[NSFileManager defaultManager] fileExistsAtPath:LRCSettingsFilePath()]) {
            // SubtitleMode: songartist(歌名歌手) / song(歌名) / artist(歌手)
            // LyricMode: native(Coda原生) / plugin(插件源，默认)
            // Source: auto / netease / qq / kugou / qishui / bodian   Offset: 秒，歌词偏早填正数
            NSDictionary *d = @{@"SubtitleMode": @"songartist", @"LyricMode": @"plugin",
                                 @"Offset": @0, @"Source": @"auto"};
            [d writeToFile:LRCSettingsFilePath() atomically:YES];
        }
    } @catch (NSException *e) {}
}

static BOOL LRCDisabled(void)
{
    NSString *d = @"/var/mobile/Library/CodaLockLyrics/disable";
    return [[NSFileManager defaultManager] fileExistsAtPath:d];
}

/// 崩溃循环自保护：45 秒内第 3 次加载就自停用
static BOOL LRCBootGuard(void)
{
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (!docs) return NO;
    NSString *p = [docs stringByAppendingPathComponent:@"codalrc_boot.log"];
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    NSMutableArray *ts = [NSMutableArray array];
    NSString *old = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *ln in [old componentsSeparatedByString:@"\n"]) {
        if (ln.length) [ts addObject:@([ln doubleValue])];
    }
    [ts addObject:@(now)];
    NSMutableArray *keep = [NSMutableArray array];
    for (NSNumber *n in ts) if (now - n.doubleValue < 45.0) [keep addObject:n];
    NSMutableString *out = [NSMutableString string];
    for (NSNumber *n in keep) [out appendFormat:@"%.3f\n", n.doubleValue];
    [out writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    // 45 秒内第 3 次及以后仍崩 → 自停用，避免死循环
    if (keep.count >= 3) {
        [[NSFileManager defaultManager] createDirectoryAtPath:@"/var/mobile/Library/CodaLockLyrics"
                                 withIntermediateDirectories:YES attributes:nil error:NULL];
        [@"auto" writeToFile:@"/var/mobile/Library/CodaLockLyrics/disable"
                  atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        LRC(@"45 秒内第 %lu 次启动，判定为崩溃循环，已自动停用", (unsigned long)keep.count);
        return YES;
    }
    return NO;
}

static IMP gOrigVDA = NULL;
static IMP gOrigVWA = NULL;
static IMP gOrigVDL = NULL;
static IMP gOrigVWD = NULL;
static IMP gOrigPresent = NULL;

static void LRC_vda(id self, SEL _cmd)
{
    ((void (*)(id, SEL))gOrigVDA)(self, _cmd);
    @try { LRCInstallEntryOn((UIViewController *)self); } @catch (NSException *e) {}
}

static void LRC_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void))
{
    ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))gOrigPresent)(self, _cmd, vc, animated, completion);
    @try { LRCInstallEntryOn(vc); } @catch (NSException *e) {}
}

static void LRC_vwa(id self, SEL _cmd)
{
    ((void (*)(id, SEL))gOrigVWA)(self, _cmd);
    @try { LRCInstallEntryOn((UIViewController *)self); } @catch (NSException *e) {}
}

static void LRC_vdl(id self, SEL _cmd)
{
    ((void (*)(id, SEL))gOrigVDL)(self, _cmd);
    @try { LRCInstallEntryOn((UIViewController *)self); } @catch (NSException *e) {}
}

static void LRC_vwd(id self, SEL _cmd)
{
    ((void (*)(id, SEL))gOrigVWD)(self, _cmd);
    @try {
        UIViewController *vc = (UIViewController *)self;
        if (gEntryVC == vc) { LRCEntryClear(vc); gEntryVC = nil; }
    } @catch (NSException *e) {}
}

static void LRCHookViewControllers(void)
{
    @try {
        Class c = [UIViewController class];
        Method m1 = class_getInstanceMethod(c, @selector(viewDidAppear:));
        Method m2 = class_getInstanceMethod(c, @selector(viewWillDisappear:));
        Method m3 = class_getInstanceMethod(c, @selector(viewWillAppear:));
        Method m4 = class_getInstanceMethod(c, @selector(viewDidLoad));
        Method mp = class_getInstanceMethod(c, @selector(presentViewController:animated:completion:));
        if (m1) { gOrigVDA = method_getImplementation(m1); method_setImplementation(m1, (IMP)LRC_vda); }
        if (m2) { gOrigVWD = method_getImplementation(m2); method_setImplementation(m2, (IMP)LRC_vwd); }
        if (m3) { gOrigVWA = method_getImplementation(m3); method_setImplementation(m3, (IMP)LRC_vwa); }
        if (m4) { gOrigVDL = method_getImplementation(m4); method_setImplementation(m4, (IMP)LRC_vdl); }
        if (mp) { gOrigPresent = method_getImplementation(mp); method_setImplementation(mp, (IMP)LRC_present); }
        LRC(@"hook VDA/VWA/VDL/VWD/Present ok=%d/%d/%d/%d/%d", m1 ? 1 : 0, m3 ? 1 : 0, m4 ? 1 : 0, m2 ? 1 : 0, mp ? 1 : 0);
    } @catch (NSException *e) { LRC(@"hook VC 失败 %@", e.reason); }
}

/// 路径是否带 Coda 标记：专属资源包 / 可执行名 CodaIOS / 嵌套 .app 的标识或可执行名。
static BOOL LRCMatchCodaPath(NSFileManager *fm, NSString *path)
{
    if (!path.length) return NO;
    @try {
        NSString *dir = path.stringByDeletingLastPathComponent;
        if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Coda_CodaCore.bundle"]]) return YES;
        if ([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"Coda_CodaCore.bundle"]]) return YES;
        if ([path.lastPathComponent isEqualToString:@"CodaIOS"]) return YES;
        if ([path hasSuffix:@".app"]) {
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
            if ([info[@"CFBundleIdentifier"] isEqualToString:@"wow.caicai.coda"]) return YES;
            if ([info[@"CFBundleExecutable"] isEqualToString:@"CodaIOS"]) return YES;
        }
    } @catch (NSException *e) {}
    return NO;
}

/// 判断当前宿主是否为 Coda（含 lcsign 重签名 / gnoix 容器等场景）。
/// 容器模式下 mainBundle 可能是容器自身、bid 被重映射，因此同时扫描：主 bundle 自身、
/// 目录下一层嵌套 .app、已加载的 NSBundle / framework、已映射的 Mach-O 镜像路径。
static BOOL LRCIsCodaHostApp(NSString *mainBid)
{
    NSSet *allowedBids = [NSSet setWithArray:@[@"wow.caicai.coda", @"com.coda.arttest", @"com.coda.mocktest"]];
    if ([allowedBids containsObject:mainBid]) return YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSBundle *mb = [NSBundle mainBundle];

    // 1) 主 bundle 自身（可执行名 / 资源包 / 嵌套 .app）
    if (LRCMatchCodaPath(fm, mb.bundlePath)) return YES;
    if (LRCMatchCodaPath(fm, mb.executablePath)) return YES;
    if ([mb.infoDictionary[@"CFBundleExecutable"] isEqualToString:@"CodaIOS"]) return YES;

    // 2) mainBundle 目录下一层嵌套 .app（容器把 Coda.app 塞进资源目录）
    @try {
        NSString *root = mb.bundlePath;
        for (NSString *s in [fm contentsOfDirectoryAtPath:root error:NULL])
            if (LRCMatchCodaPath(fm, [root stringByAppendingPathComponent:s])) return YES;
    } @catch (NSException *e) {}

    // 3) 已加载 bundle / framework / dyld 镜像路径扫描
    NSMutableSet *paths = [NSMutableSet set];
    @try {
        for (NSBundle *b in [NSBundle allBundles]) if (b.bundlePath.length) [paths addObject:b.bundlePath];
        for (NSBundle *f in [NSBundle allFrameworks]) if (f.bundlePath.length) [paths addObject:f.bundlePath];
        uint32_t n = _dyld_image_count();
        for (uint32_t i = 0; i < n; i++) {
            const char *p = _dyld_get_image_name(i);
            if (p) [paths addObject:[NSString stringWithUTF8String:p]];
        }
    } @catch (NSException *e) {}
    for (NSString *path in paths) if (LRCMatchCodaPath(fm, path)) return YES;

    return NO;
}

static void LRCInstall(void)
{
    LRCCleanupOldCopies();
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"unknown";
        if (!LRCIsCodaHostApp(bid)) { LRC(@"非 Coda 宿主，不加载 bid=%@", bid); return; }
        LRC(@"loaded %@ pid=%d bid=%@", kSetVer, getpid(), bid);

        LRCWriteDefaultSettings();
        if (LRCDisabled()) { LRC(@"检测到 disable，本次不启用"); return; }
        if (LRCBootGuard()) return;

        LRCResetLyrics();
        LRCRotateLog();
        LRC(@"boot %@ pid=%d bid=%@", kSetVer, getpid(), bid);
        LRC(@"LyricMode=%@", LRCNativeMode() ? @"native" : @"plugin");

        LRCHookSession();
        LRCHookFile();
        LRCHookJSValue();
        LRCHookViewControllers();

        // 回到前台时补挂入口：容器/场景切换后入口可能被系统清掉，恢复活跃即重扫一遍跨窗口 VC 树
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *_Nonnull note) {
            (void)note;
            LRCEnsureEntryAcrossWindows();
        }];

        Class npc = NSClassFromString(@"MPNowPlayingInfoCenter");
        SEL sel = NSSelectorFromString(@"setNowPlayingInfo:");
        if (npc && [npc instancesRespondToSelector:sel]) {
            Method m = class_getInstanceMethod(npc, sel);
            gOrigSetNowPlaying = method_getImplementation(m);
            method_setImplementation(m, (IMP)LRCSetNowPlaying);
            gHookOK = 1;
            LRC(@"hook setNowPlayingInfo: ok");
        } else {
            LRC(@"WARN 找不到 MPNowPlayingInfoCenter setNowPlayingInfo:");
        }

        // 插件比 App 晚加载时，第一条 nowPlayingInfo 已经设完了，这里补读一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                id npc2 = [MPNowPlayingInfoCenter defaultCenter];
                NSDictionary *info = [npc2 nowPlayingInfo];
                if (info && !gRealTitle.length) {
                    LRC(@"补读 nowPlayingInfo");
                    LRCSetNowPlaying(npc2, NSSelectorFromString(@"setNowPlayingInfo:"), info);
                }
            } @catch (NSException *e) { LRC(@"补读异常 %@", e.reason); }
        });

        // 必须静态持有：ARC 下局部 dispatch_source_t 出作用域即被释放，定时器会彻底失效
        static dispatch_source_t t = nil;
        if (!t) t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                                  (uint64_t)(0.3 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
        static int waitTicks = 0;
        static int quiet = 0;
        dispatch_source_set_event_handler(t, ^{
            @try {
                LRCTick();
                LRCFetchMaybe();
                quiet++;
                if (quiet % 4 == 0) LRCWatchdog();
                // 轮询兜底：部分新系统上 viewDidAppear 钩子可能不触发，
                // 跨窗口遍历 VC 树，缺入口就补挂；被 SwiftUI 清掉也能自动恢复。
                if (quiet % 4 == 0) LRCEnsureEntryAcrossWindows();
                if (++waitTicks % 40 == 0 && gTexts.count < 2 && gRealTitle.length) {
                    double nowW = CFAbsoluteTimeGetCurrent();
                    double el = gElapsed + (nowW - gElapsedAt) * gRate;
                    double age = gElapsedAt > 0 ? nowW - gElapsedAt : -1;
                    LRC(@"waiting lyrics: mode=%@ title=%@ elapsed=%.1f rate=%.2f npAge=%.1fs dur=%.0f hits=%d tries=%d",
                        LRCNativeMode() ? @"native" : @"plugin", gRealTitle, el, gRate, age,
                        gDuration, gCapturedBodies, gFetchCount);
                }
                if (quiet == 40) {   // 约 12 秒自检一次
                    LRC(@"selfcheck hook=%d sources=%d urls=%d lines=%lu tries=%d",
                        gHookOK, gCapturedBodies, gCapturedBodies, (unsigned long)gTexts.count, gFetchCount);
                }
                if (quiet % 200 == 0) {
                    LRC(@"tick alive lines=%lu title=%@", (unsigned long)gTexts.count, gRealTitle ?: @"-");
                }
            } @catch (NSException *e) {}
        });
        dispatch_resume(t);
        LRC(@"ticker started");

        dispatch_async(dispatch_get_main_queue(), ^{ LRCInstallSettingsEntryHook(); });
        if (getenv("LRC_TEST_SETTINGS"))
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ LRCSettingsShow(); });

    }
}

// v11.6：文件名带版本号后可多版共存；旧版检测到同目录有更新版即休眠不挂钩，仅最新生效
static NSArray<NSNumber *> *LRCVersionParts(NSString *v)
{
    v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (v.length && ([v hasPrefix:@"v"] || [v hasPrefix:@"V"])) v = [v substringFromIndex:1];
    NSMutableArray *a = [NSMutableArray array];
    for (NSString *x in [v componentsSeparatedByString:@"."]) [a addObject:@(x.integerValue)];
    return a;
}

/// 从 GitHub releases/latest 或 tags 响应里取第一个版本标签
static NSString *LRCFirstTagName(NSData *d)
{
    if (!d.length) return nil;
    @try {
        id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if ([json isKindOfClass:[NSDictionary class]]) {
            id tag = json[@"tag_name"];
            if ([tag isKindOfClass:[NSString class]]) return tag;
        } else if ([json isKindOfClass:[NSArray class]]) {
            id first = [(NSArray *)json firstObject];
            if ([first isKindOfClass:[NSDictionary class]]) {
                id tag = first[@"name"];
                if ([tag isKindOfClass:[NSString class]]) return tag;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}
static BOOL LRCVersionGreaterThan(NSArray *a, NSArray *b)
{
    NSUInteger n = MAX(a.count, b.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger av = i < a.count ? [(NSNumber *)a[i] integerValue] : 0;
        NSInteger bv = i < b.count ? [(NSNumber *)b[i] integerValue] : 0;
        if (av > bv) return YES;
        if (av < bv) return NO;
    }
    return NO;
}
static BOOL LRCStaleComparedToSiblings(void)
{
    NSArray<NSNumber *> *mine = LRCVersionParts([kSetVer substringFromIndex:1]);
    // 容器/侧载环境下 mainBundle 可能是容器自身，按 dylib 自身所在目录找同版本兄弟，避免误判
    NSString *dir = nil;
    Dl_info info;
    if (dladdr((void *)&LRCStaleComparedToSiblings, &info) && info.dli_fname) {
        dir = [NSString stringWithUTF8String:info.dli_fname].stringByDeletingLastPathComponent;
    }
    if (!dir.length) dir = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"Frameworks"];
    NSArray *fs = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^CodaLyrics_(\\d+(?:\\.\\d+)?)\\.dylib$" options:0 error:NULL];
    for (NSString *f in fs) {
        NSTextCheckingResult *m = [re firstMatchInString:f options:0 range:NSMakeRange(0, f.length)];
        if (!m) continue;
        NSString *ver = [f substringWithRange:[m rangeAtIndex:1]];
        if (LRCVersionGreaterThan(LRCVersionParts(ver), mine)) return YES;
    }
    return NO;
}

__attribute__((constructor)) static void CodaLyricsCtor(void)
{
    if (LRCStaleComparedToSiblings()) { LRC(@"休眠：同目录存在更新版本，本旧版不挂钩"); return; }
    dispatch_async(dispatch_get_main_queue(), ^{ LRCInstall(); });
}
