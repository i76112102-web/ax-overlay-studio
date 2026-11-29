#import "AXCapabilityDiagnostics.h"
#include <unistd.h>
#include <syslog.h>

@interface AXCapabilityDiagnostics () {
    AXCapabilityMask _mask;
    uint64_t _generation;
    NSString *_step;
    NSString *_reason;
}
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSFileHandle *logHandle;
@end

@implementation AXCapabilityDiagnostics

+ (instancetype)shared {
    static AXCapabilityDiagnostics *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _mask = AXCapabilityNone;
        _generation = 0;
        _step = @"boot";
        _reason = @"";
        _queue = dispatch_queue_create("com.vantahud.capability.diag", DISPATCH_QUEUE_SERIAL);
        NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [doc stringByAppendingPathComponent:@"vanta_diag.log"];
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        _logHandle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    return self;
}

- (void)setCapability:(AXCapabilityMask)cap enabled:(BOOL)enabled {
    dispatch_sync(self.queue, ^{
        if (enabled) {
            self->_mask |= cap;
        } else {
            self->_mask &= ~cap;
        }
    });
}

- (BOOL)hasCapability:(AXCapabilityMask)cap {
    __block BOOL result = NO;
    dispatch_sync(self.queue, ^{
        result = (self->_mask & cap) == cap;
    });
    return result;
}

- (void)setGeneration:(uint64_t)gen {
    dispatch_sync(self.queue, ^{
        self->_generation = gen;
    });
}

- (void)setStep:(NSString *)step reason:(NSString *)reason {
    dispatch_sync(self.queue, ^{
        self->_step = [step copy] ?: @"";
        self->_reason = [reason copy] ?: @"";
    });
}

- (NSDictionary<NSString *, id> *)snapshot {
    __block NSDictionary *result = nil;
    dispatch_sync(self.queue, ^{
        result = @{
            @"overlay":     @((self->_mask & AXCapabilityOverlay) ? 1 : 0),
            @"kernel":      @((self->_mask & AXCapabilityKernel) ? 1 : 0),
            @"remote":      @((self->_mask & AXCapabilityRemote) ? 1 : 0),
            @"host":        @((self->_mask & AXCapabilityHost) ? 1 : 0),
            @"scene":       @((self->_mask & AXCapabilityOverlay) ? 1 : 0),
            @"input":       @((self->_mask & AXCapabilityInput) ? 1 : 0),
            @"hid":         @((self->_mask & AXCapabilityHID) ? 1 : 0),
            @"pathGate":    @((self->_mask & AXCapabilityPathGate) ? 1 : 0),
            @"generation":  @(self->_generation),
            @"step":        self->_step ?: @"",
            @"reason":      self->_reason ?: @"",
        };
    });
    return result;
}

- (void)emit {
    NSDictionary *s = [self snapshot];
    NSString *line = [NSString stringWithFormat:@"[AXDIAG] vanta overlay=%@ kernel=%@ remote=%@ host=%@ scene=%@ input=%@ hid=%@ pathGate=%@ pid=%d gen=%@ step=%@ reason=%@",
                      s[@"overlay"], s[@"kernel"], s[@"remote"], s[@"host"], s[@"scene"],
                      s[@"input"], s[@"hid"], s[@"pathGate"], getpid(), s[@"generation"],
                      s[@"step"], s[@"reason"]];
    syslog(LOG_NOTICE, "%s", line.UTF8String ?: "");
    NSLog(@"%@", line);
    NSFileHandle *handle = self.logHandle;
    if (!handle) return;
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    dispatch_async(self.queue, ^{
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (__unused NSException *e) {}
    });
}

@end
