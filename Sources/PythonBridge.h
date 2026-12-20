#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 内嵌 CPython 桥：bootstrap 只跑一次，之后每次调用 __feng_call(payloadJSON)。
/// 返回 JSON 字符串；失败返回 nil 并填 error。调用方须串行（单解释器）。
NSString * _Nullable FengPythonCall(NSString *bootstrap,
                                    NSString *payloadJSON,
                                    NSString * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
