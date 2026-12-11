#import "ObjCTry.h"

NSString * _Nullable MBTry(NS_NOESCAPE void (^ _Nonnull block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @"no reason given"];
    }
}
