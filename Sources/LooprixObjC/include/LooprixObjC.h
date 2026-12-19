#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs the block and returns the Objective-C exception it raised, or nil. Swift cannot catch these by itself:
/// AVAudioEngine raises one (instead of returning an error) when a device changes format while it is being connected.
NSException *_Nullable LooprixCatch(void (NS_NOESCAPE ^block)(void));

NS_ASSUME_NONNULL_END
