#import "ObjCExceptionCatcher.h"

NSError * _Nullable ObjCTryCatch(NS_NOESCAPE ObjCThrowingBlock block) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        NSDictionary *info = @{
            NSLocalizedDescriptionKey: exception.reason ?: @"Unknown NSException",
            @"ExceptionName": exception.name ?: @"NSException"
        };
        return [NSError errorWithDomain:@"ObjCException" code:-1 userInfo:info];
    }
}
