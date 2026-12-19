#import "LooprixObjC.h"

NSException *LooprixCatch(void (NS_NOESCAPE ^block)(void)) {
    @try { block(); return nil; }
    @catch (NSException *e) { return e; }
}
