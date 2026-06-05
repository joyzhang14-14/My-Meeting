#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 自定义非 Sendable block 类型（避免 dispatch_block_t 被 Swift 当作 @Sendable）。
typedef void (^ObjCThrowingBlock)(void);

/// 跑 block，捕获 NSException 转 NSError 返回（nil = 正常）。
NSError * _Nullable ObjCTryCatch(NS_NOESCAPE ObjCThrowingBlock block);

NS_ASSUME_NONNULL_END
