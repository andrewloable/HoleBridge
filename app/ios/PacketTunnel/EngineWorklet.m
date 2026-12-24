#import "EngineWorklet.h"

#import <dlfcn.h>

// The part of BareKit.h (Bare Kit 2.5.5) this file uses. The classes come from the loaded framework by name.
@protocol HBWorklet <NSObject>
- (nullable instancetype)initWithConfiguration:(nullable id)options;
- (void)start:(NSString *)filename arguments:(nullable NSArray<NSString *> *)arguments;
- (void)terminate;
@end

@protocol HBWorkletClass <NSObject>
+ (void)optimizeForMemory:(BOOL)enabled;
@end

@protocol HBPipe <NSObject>
- (nullable instancetype)initWithWorklet:(id<HBWorklet>)worklet;
- (void)read:(void (^)(NSData *_Nullable data, NSError *_Nullable error))completion;
- (void)write:(NSData *)data completion:(void (^)(NSError *_Nullable error))completion;
- (void)close;
@end

@implementation EngineWorklet {
  id<HBWorklet> _worklet;
  id<HBPipe> _pipe;
  dispatch_queue_t _queue;
  void (^_onData)(NSData *_Nullable);
}

- (instancetype)initWithFrameworks:(NSURL *)frameworks
                            bundle:(NSURL *)bundle
                             queue:(dispatch_queue_t)queue
                            onData:(void (^)(NSData *_Nullable))onData {
  self = [super init];
  if (!self) return nil;
  NSString *kit = [frameworks URLByAppendingPathComponent:@"BareKit.framework/BareKit"].path;
  if (!dlopen(kit.fileSystemRepresentation, RTLD_NOW)) return nil;
  Class worklet = NSClassFromString(@"BareWorklet");
  Class pipe = NSClassFromString(@"BareIPC");
  if (!worklet || !pipe) return nil;

  // The extension has a small memory limit, and iOS ends it when it goes over.
  [(Class<HBWorkletClass>)worklet optimizeForMemory:YES];
  _worklet = [(id<HBWorklet>)[worklet alloc] initWithConfiguration:nil];
  if (!_worklet) return nil;
  [_worklet start:bundle.path arguments:@[]];
  _pipe = [(id<HBPipe>)[pipe alloc] initWithWorklet:_worklet];
  if (!_pipe) {
    [_worklet terminate];
    return nil;
  }
  _queue = queue;
  _onData = [onData copy];
  [self readNext];
  return self;
}

- (void)readNext {
  __weak EngineWorklet *weakSelf = self;
  [_pipe read:^(NSData *data, NSError *error) {
    EngineWorklet *worklet = weakSelf;
    if (!worklet) return;
    dispatch_async(worklet->_queue, ^{
      if (!worklet->_onData) return; // stopped
      if (error || !data) {
        void (^ended)(NSData *) = worklet->_onData;
        [worklet stop];
        ended(nil);
        return;
      }
      worklet->_onData(data);
      if (worklet->_onData) [worklet readNext];
    });
  }];
}

- (void)write:(NSData *)data {
  // A write that fails means the worklet is gone, which the read reports.
  [_pipe write:data completion:^(NSError *error){}];
}

- (void)stop {
  _onData = nil;
  // The pipe goes first: it uses the worklet's memory.
  [_pipe close];
  _pipe = nil;
  [_worklet terminate];
  _worklet = nil;
}

@end
