#import <Foundation/Foundation.h>

/// Asks the network's own DNS servers and returns their answer, or nil. The servers are read for each query, so a move
/// from Wi-Fi to mobile data needs nothing, and they may be IPv6. It blocks for up to about 4 s.
NSData *_Nullable SystemResolve(NSData *_Nonnull query);
