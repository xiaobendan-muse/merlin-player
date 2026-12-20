#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 内嵌 CPython 桥：bootstrap 只跑一次，之后每次调用 __feng_call(payloadJSON)。
/// 返回 JSON 字符串；失败返回 nil 并填 error。主解释器调用须串行。
NSString * _Nullable FengPythonCall(NSString *bootstrap,
                                    NSString *payloadJSON,
                                    NSString * _Nullable * _Nullable error);

/// 每源子解释器隔离调用（映匣式）：每个 moduleId 一个 Py_NewInterpreter
/// 子解释器（共享 GIL：own-GIL 下 _ssl/_socket 等单相扩展无法导入，
/// requests 栈会整类失效，故不用 own-GIL；共享 GIL 下网络 IO 释放 GIL，
/// 一源网络堵死不堵其他源，纯 CPU 死循环仍会占 GIL——已知边界）。
/// 同源调用方须串行（Swift 侧每源一条队列），异源可并行。
/// 子解释器创建/bootstrap 失败时回退主解释器并在 error 里注明（不静默）。
NSString * _Nullable FengPythonCallForModule(NSString *bootstrap,
                                             NSString *payloadJSON,
                                             NSString *moduleId,
                                             NSString * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
