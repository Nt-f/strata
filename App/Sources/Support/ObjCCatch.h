#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`; returns "name: reason" if it threw an Objective-C exception, nil otherwise.
/// AVFoundation reports invalid camera configurations by throwing NSExceptions, which Swift cannot catch.
FOUNDATION_EXPORT NSString * _Nullable StrataCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
