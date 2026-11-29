#import "darksword_api_shim.h"
#import "darksword.h"
#import "offsets.h"
#import "utils.h"
#import <pthread.h>
#import <syslog.h>

NSString *const DarkSwordShimErrorDomain = @"DarkSwordShimErrorDomain";

static void DarkSwordLogTrampoline(const char *message) {
    if (message != NULL) {
        fprintf(stderr, "[DarkSword] %s\n", message);
        syslog(LOG_NOTICE, "[DarkSword] %s", message);
    }
}

static void DarkSwordProgressTrampoline(double progress) {
    if (progress >= 0.0 && progress <= 1.0) {
        fprintf(stderr, "[DarkSword] progress %.0f%%\n", progress * 100.0);
        syslog(LOG_NOTICE, "[DarkSword] progress %.0f%%", progress * 100.0);
    }
}

NSError *DSError(NSInteger code, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:DarkSwordShimErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

@interface DarkSwordAPIShim ()
@property (nonatomic, copy, nullable) DarkSwordInitBlock initBlock;
@property (nonatomic, copy, nullable) DarkSwordKReadBlock kreadBlock;
@property (nonatomic, copy, nullable) DarkSwordKWriteBlock kwriteBlock;
@property (nonatomic, copy, nullable) DarkSwordKCallBlock kcallBlock;
// 初始化互斥状态：受 _initLock 保护；ds_run() 只在锁外执行。
@property (nonatomic, strong, nullable) NSError *cachedInitError;
@property (nonatomic, assign) BOOL cachedInitSuccess;
@property (nonatomic, strong) NSMutableArray<void (^)(BOOL, NSError *)> *pendingWaiters;
- (void)finishInitWithSuccess:(BOOL)success error:(NSError *)error;
@end

@implementation DarkSwordAPIShim {
    pthread_mutex_t _initLock;
    DarkSwordInitState _initState;
}

+ (instancetype)sharedShim {
    static dispatch_once_t onceToken;
    static DarkSwordAPIShim *shim = nil;
    dispatch_once(&onceToken, ^{
        shim = [[DarkSwordAPIShim alloc] init];
        pthread_mutex_init(&shim->_initLock, NULL);
        shim->_initState = DarkSwordInitStateNotStarted;
        shim->_pendingWaiters = [NSMutableArray array];
    });
    return shim;
}

- (void)dealloc {
    pthread_mutex_destroy(&_initLock);
}

- (DarkSwordInitState)currentInitState {
    pthread_mutex_lock(&_initLock);
    DarkSwordInitState s = _initState;
    pthread_mutex_unlock(&_initLock);
    return s;
}

- (void)resetInitState {
    pthread_mutex_lock(&_initLock);
    _initState = DarkSwordInitStateNotStarted;
    _cachedInitError = nil;
    _cachedInitSuccess = NO;
    NSArray *pending = [_pendingWaiters copy];
    [_pendingWaiters removeAllObjects];
    pthread_mutex_unlock(&_initLock);
    NSError *resetErr = DSError(DarkSwordShimErrorInitFailed, @"初始化状态被重置，等待者需重新发起");
    for (void (^cb)(BOOL, NSError *) in pending) {
        if (cb) dispatch_async(dispatch_get_main_queue(), ^{ cb(NO, resetErr); });
    }
}

- (BOOL)isBackendBound {
    return self.initBlock != nil && self.kreadBlock != nil && self.kwriteBlock != nil;
}

- (void)bindLaraBackend {
    [self setInitBlock:^BOOL(NSError **error) {
        // lara 官方启动顺序：init_offsets() -> offsets_init() -> ds_run()。
        // 直接 ds_run() 会让所有 off_* = 0，PE 阶段按 0 偏移读写内核，必然 panic。
        // iPhone16,1 / A17 需要 t1sz_boot=0x11，先写默认值再让 loadalloffsets() 载入。
        NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
        if ([prefs objectForKey:@"lara.t1sz_boot"] == nil) {
            [prefs setObject:@(0x11) forKey:@"lara.t1sz_boot"];
            [prefs synchronize];
        }
        init_offsets();
        offsets_init();

        // 防护：关键偏移仍为 0 时拒绝执行，避免用 0 偏移打内核。
        extern uint32_t off_inpcb_inp_depend6_inp6_icmp6filt;
        extern uint32_t off_socket_so_usecount;
        extern uint32_t off_protosw_pr_input;
        if (off_inpcb_inp_depend6_inp6_icmp6filt == 0 ||
            off_socket_so_usecount == 0 || off_protosw_pr_input == 0) {
            if (error) {
                *error = DSError(DarkSwordShimErrorBackendNotBound,
                                 @"内核偏移未初始化（icmp6filt=0x%x usecount=0x%x protosw=0x%x），拒绝 ds_run",
                                 off_inpcb_inp_depend6_inp6_icmp6filt,
                                 off_socket_so_usecount, off_protosw_pr_input);
            }
            return NO;
        }

        ds_set_log_callback(DarkSwordLogTrampoline);
        ds_set_progress_callback(DarkSwordProgressTrampoline);
        syslog(LOG_NOTICE, "[AXInit] ds_run BEGIN");
        int result = ds_run();
        syslog(LOG_NOTICE, "[AXInit] ds_run RETURN result=%d ds_is_ready=%d", result, ds_is_ready() ? 1 : 0);
        if (result != 0 || !ds_is_ready()) {
            if (error) {
                *error = DSError(DarkSwordShimErrorBackendNotBound,
                                 @"ds_run 返回 %d，ds_is_ready=%d",
                                 result, ds_is_ready() ? 1 : 0);
            }
            return NO;
        }
        return YES;
    }];

    [self setKreadBlock:^BOOL(uint64_t address, uint64_t *value, NSError **error) {
        if (value == NULL) {
            if (error) {
                *error = DSError(DarkSwordShimErrorNullOutput, @"kread64 输出指针为空");
            }
            return NO;
        }
        if (!ds_is_ready()) {
            if (error) {
                *error = DSError(DarkSwordShimErrorBackendNotBound, @"ds_is_ready=false，先调用 ds_run");
            }
            return NO;
        }
        *value = ds_kread64(address);
        return YES;
    }];

    [self setKwriteBlock:^BOOL(uint64_t address, uint64_t value, NSError **error) {
        if (!ds_is_ready()) {
            if (error) {
                *error = DSError(DarkSwordShimErrorBackendNotBound, @"ds_is_ready=false，先调用 ds_run");
            }
            return NO;
        }
        ds_kwrite64(address, value);
        return YES;
    }];
}

- (void)setInitBlock:(DarkSwordInitBlock)block   { _initBlock = [block copy]; }
- (void)setKreadBlock:(DarkSwordKReadBlock)block { _kreadBlock = [block copy]; }
- (void)setKwriteBlock:(DarkSwordKWriteBlock)block { _kwriteBlock = [block copy]; }
- (void)setKcallBlock:(DarkSwordKCallBlock)block { _kcallBlock = [block copy]; }

- (void)initExploitWithCompletion:(void (^)(BOOL, NSError *))completion {
    // 幂等入口：所有内核初始化调用（主流程 + 调试按钮）都经过这里。
    // 互斥状态在锁内判定；ds_run() 在锁外执行，避免持锁回调/耗时死锁。
    pthread_mutex_lock(&_initLock);
    switch (_initState) {
        case DarkSwordInitStateSucceeded: {
            BOOL ok = _cachedInitSuccess;
            NSError *cached = _cachedInitError;
            pthread_mutex_unlock(&_initLock);
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, cached); });
            return;
        }
        case DarkSwordInitStateRunning: {
            // 第二个调用者不重复执行 ds_run，排入等待队列；待首个完成后统一回调相同结果。
            if (completion) [_pendingWaiters addObject:[completion copy]];
            pthread_mutex_unlock(&_initLock);
            return;
        }
        case DarkSwordInitStateFailed: {
            // 失败不无条件重试底层初始化；需要显式 resetInitState 才能重新执行。
            NSError *cached = _cachedInitError ?: DSError(DarkSwordShimErrorInitFailed, @"内核初始化此前失败，需 resetInitState 后重试");
            pthread_mutex_unlock(&_initLock);
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, cached); });
            return;
        }
        case DarkSwordInitStateNotStarted:
            break;
    }

    // 抢占执行权：状态置 Running，随后在锁外做绑定检查和 ds_run。
    // FIX(2026-11-28): 首个调用者的 completion 也必须进 _pendingWaiters，
    // 否则 finishInitWithSuccess 取到 waiters=0，completion 永不触发。
    // 实测证据：waiters=0 且 [AXLaunch] kernel completion 从未出现。
    if (completion) [_pendingWaiters addObject:[completion copy]];
    _initState = DarkSwordInitStateRunning;
    DarkSwordInitBlock block = self.initBlock;
    pthread_mutex_unlock(&_initLock);

    if (block == nil) {
        NSError *error = DSError(DarkSwordShimErrorBackendNotBound, @"DarkSword init block 未绑定");
        [self finishInitWithSuccess:NO error:error];
        return;
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *error = nil;
        syslog(LOG_NOTICE, "[AXInit] initBlock START on background queue");
        BOOL success = block(&error);
        syslog(LOG_NOTICE, "[AXInit] initBlock DONE success=%d err=%d", success ? 1 : 0, (int)error.code);
        [self finishInitWithSuccess:success error:error];
        syslog(LOG_NOTICE, "[AXInit] finishInitWithSuccess dispatched");
    });
}

// 初始化收尾：在锁内落定状态并取出等待者，锁外统一派发回调（不在持锁期间回调）。
- (void)finishInitWithSuccess:(BOOL)success error:(NSError *)error {
    syslog(LOG_NOTICE, "[AXInit] finishInitWithSuccess ENTER success=%d", success ? 1 : 0);
    pthread_mutex_lock(&_initLock);
    _cachedInitSuccess = success;
    _cachedInitError = error;
    _initState = success ? DarkSwordInitStateSucceeded : DarkSwordInitStateFailed;
    NSArray *waiters = [_pendingWaiters copy];
    [_pendingWaiters removeAllObjects];
    pthread_mutex_unlock(&_initLock);
    syslog(LOG_NOTICE, "[AXInit] finishInitWithSuccess waiters=%lu", (unsigned long)waiters.count);

    for (void (^cb)(BOOL, NSError *) in waiters) {
        if (cb) dispatch_async(dispatch_get_main_queue(), ^{ cb(success, error); });
    }
}

- (BOOL)kread64:(uint64_t)address value:(uint64_t *)value error:(NSError **)error {
    if (value == NULL) {
        if (error) {
            *error = DSError(DarkSwordShimErrorNullOutput, @"kread64 输出指针为空");
        }
        return NO;
    }
    DarkSwordKReadBlock block = self.kreadBlock;
    if (block == nil) {
        if (error) {
            *error = DSError(DarkSwordShimErrorBackendNotBound, @"kread block 未绑定");
        }
        return NO;
    }
    return block(address, value, error);
}

- (BOOL)kwrite64:(uint64_t)address value:(uint64_t)value error:(NSError **)error {
    DarkSwordKWriteBlock block = self.kwriteBlock;
    if (block == nil) {
        if (error) {
            *error = DSError(DarkSwordShimErrorBackendNotBound, @"kwrite block 未绑定");
        }
        return NO;
    }
    return block(address, value, error);
}

- (BOOL)kcall:(uint64_t)functionAddress
    arguments:(NSArray<NSNumber *> *)arguments
       result:(uint64_t *)result
        error:(NSError **)error {
    DarkSwordKCallBlock block = self.kcallBlock;
    if (block == nil) {
        if (error) {
            *error = DSError(DarkSwordShimErrorKCallUnavailable,
                             @"arm64kcall 后端未绑定；接入 lara TaskRop/RemoteCall.m 后再启用");
        }
        return NO;
    }
    return block(functionAddress, arguments ?: @[], result, error);
}

@end
