#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A Bare Kit worklet and its byte pipe, for the packet tunnel extension. The app itself runs its worklet through
/// flutter_pear_bare, which needs Flutter.
///
/// Bare Kit is the app's own copy, loaded from `frameworks` (the app's Frameworks folder), and so are the engine's
/// native addons, which the extension finds through its run path. Neither is linked: the package that brings Bare Kit
/// into the app would bring Flutter into the extension.
@interface EngineWorklet : NSObject

/// Starts the bundle file. Returns nil when Bare Kit is not there or does not start. `onData` gets the bytes the
/// worklet writes, in order, and nil once when the worklet has ended by itself. It is called on `queue`.
- (nullable instancetype)initWithFrameworks:(NSURL *)frameworks
                                     bundle:(NSURL *)bundle
                                      queue:(dispatch_queue_t)queue
                                     onData:(void (^)(NSData *_Nullable data))onData;

/// Sends bytes to the worklet.
- (void)write:(NSData *)data;

/// Ends the worklet. onData is not called after this. Call it on `queue`.
- (void)stop;

@end

NS_ASSUME_NONNULL_END
