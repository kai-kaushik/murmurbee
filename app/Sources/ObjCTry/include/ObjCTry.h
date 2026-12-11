#import <Foundation/Foundation.h>

/// Runs `block` and returns nil, or, if it raised an Objective-C exception, the exception's name and reason.
/// Swift can't catch these, and AVAudioEngine raises them (a tap whose format no longer matches the device, a tap
/// already on the bus). Uncaught on the main thread, AppKit swallows one but a Timer it went through never fires
/// again; uncaught on any other thread, it ends the app.
NSString * _Nullable MBTry(NS_NOESCAPE void (^ _Nonnull block)(void));
