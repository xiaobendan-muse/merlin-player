#import "PythonBridge.h"
#include <Python/Python.h>
#include <stdlib.h>

static BOOL FengPythonReady = NO;
static NSString *FengPythonInitError = nil;
static PyThreadState *FengMainTState = NULL;
static NSLock *FengInitLock = nil;

static NSString *FengPythonErrorText(void) {
    PyObject *type = NULL, *value = NULL, *tb = NULL;
    PyErr_Fetch(&type, &value, &tb);
    if (value == NULL) {
        Py_XDECREF(type);
        Py_XDECREF(tb);
        return @"Python 未知错误";
    }
    PyErr_NormalizeException(&type, &value, &tb);
    PyObject *text = PyObject_Str(value);
    const char *utf8 = text ? PyUnicode_AsUTF8(text) : NULL;
    NSString *result = utf8 ? [NSString stringWithUTF8String:utf8]
                            : @"Python 未知错误";
    Py_XDECREF(text);
    Py_XDECREF(type);
    Py_XDECREF(value);
    Py_XDECREF(tb);
    return result;
}

static BOOL FengPythonInitializeLocked(NSString *bootstrap) {
    if (FengPythonReady) return YES;
    if (FengPythonInitError != nil) return NO;

    NSString *resource = [[NSBundle mainBundle] resourcePath];
    NSString *home = [resource stringByAppendingPathComponent:@"python"];
    NSString *lib = [home stringByAppendingPathComponent:@"lib/python3.13"];
    NSArray<NSString *> *paths = @[
        lib,
        [lib stringByAppendingPathComponent:@"lib-dynload"],
        [lib stringByAppendingPathComponent:@"site-packages"],
        [resource stringByAppendingPathComponent:@"python_packages"],
        resource,
    ];
    setenv("PYTHONHOME", home.UTF8String, 1);
    setenv("PYTHONPATH", [paths componentsJoinedByString:@":"].UTF8String, 1);
    setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
    setenv("PYTHONUTF8", "1", 1);
    // 蜘蛛大量用 http 代理环境变量读配置；清掉宿主继承值防串
    unsetenv("http_proxy");
    unsetenv("https_proxy");
    unsetenv("HTTP_PROXY");
    unsetenv("HTTPS_PROXY");

    Py_Initialize();
    if (!Py_IsInitialized()) {
        FengPythonInitError = @"CPython 初始化失败（Py_Initialize）";
        return NO;
    }
    if (PyRun_SimpleString(bootstrap.UTF8String) != 0) {
        FengPythonInitError = [NSString stringWithFormat:
            @"Python 宿主脚本加载失败：%@", FengPythonErrorText()];
        return NO;
    }
    // 保存主解释器 tstate 并释放 GIL；之后所有入口 RestoreThread/SaveThread
    // 成对，不再混用 PyGILState（计数泄漏会让 GIL 永不释放）。
    FengMainTState = PyEval_SaveThread();
    FengPythonReady = YES;
    return YES;
}

static BOOL FengPythonInitialize(NSString *bootstrap) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ FengInitLock = [[NSLock alloc] init]; });
    [FengInitLock lock];
    BOOL ok = FengPythonInitializeLocked(bootstrap);
    [FengInitLock unlock];
    return ok;
}

// 结束子解释器：Py_EndInterpreter 返回后 GIL 仍在本线程、当前 tstate 已
// 失效，必须换回主 tstate 再 SaveThread 释放，否则下一次 RestoreThread
// 在已持 GIL 时再抢非递归锁自死锁（2号复核 P0，第 9 个 py 源触发）。
// 调用前不得持有 GIL。
// 返回 NO 表示子解释器里还有自起线程，跳过淘汰（EndInterpreter 会 abort）
static BOOL FengEndSubInterpreter(PyThreadState *tstate) {
    PyEval_RestoreThread(tstate);
    long threads = 1;
    // threading.active_count 漏 _thread 起的裸线程（4号复核），用
    // _thread._count 兜底取大者，防 EndInterpreter abort。
    // 线程检查任一步失败 fail-closed：查不清就不 End（返回 NO，
    // 调用方保留 tstate），绝不默认单线程硬 End 赌 abort。
    BOOL checkOK = YES;
    PyObject *mod = PyImport_ImportModule("threading");
    if (mod == NULL) {
        checkOK = NO;
    } else {
        PyObject *count = PyObject_CallMethod(mod, "active_count", NULL);
        if (count == NULL) {
            checkOK = NO;
        } else {
            long n = PyLong_AsLong(count);
            if (n < 1 || PyErr_Occurred() != NULL) checkOK = NO;
            else threads = n;
            Py_DECREF(count);
        }
        Py_DECREF(mod);
    }
    PyObject *raw = checkOK ? PyImport_ImportModule("_thread") : NULL;
    if (checkOK && raw == NULL) {
        checkOK = NO;
    } else if (raw != NULL) {
        PyObject *count = PyObject_CallMethod(raw, "_count", NULL);
        if (count == NULL) {
            checkOK = NO;
        } else {
            long n = PyLong_AsLong(count);
            if (n < 0 || PyErr_Occurred() != NULL) checkOK = NO;
            else if (n + 1 > threads) threads = n + 1;
            Py_DECREF(count);
        }
        Py_DECREF(raw);
    }
    PyErr_Clear();
    if (!checkOK || threads > 1) { PyEval_SaveThread(); return NO; }
    Py_EndInterpreter(tstate);
    PyThreadState_Swap(FengMainTState);
    PyEval_SaveThread();
    return YES;
}

// 在当前线程状态（已持有 GIL）里调用 __feng_call
static NSString *FengPythonCallLocked(NSString *payloadJSON, NSString **failureOut) {
    NSString *result = nil;
    NSString *failure = nil;

    PyObject *mainModule = PyImport_AddModule("__main__");
    PyObject *dict = mainModule ? PyModule_GetDict(mainModule) : NULL;
    PyObject *fn = dict ? PyDict_GetItemString(dict, "__feng_call") : NULL;
    if (fn == NULL) {
        failure = @"Python 宿主缺 __feng_call";
    } else {
        PyObject *arg = PyUnicode_FromString(payloadJSON.UTF8String);
        PyObject *ret = arg ? PyObject_CallOneArg(fn, arg) : NULL;
        Py_XDECREF(arg);
        if (ret == NULL) {
            failure = FengPythonErrorText();
        } else {
            const char *utf8 = PyUnicode_AsUTF8(ret);
            if (utf8) {
                result = [NSString stringWithUTF8String:utf8];
            } else {
                failure = @"Python 宿主返回不是字符串";
                PyErr_Clear();
            }
            Py_DECREF(ret);
        }
    }
    if (failureOut) *failureOut = failure;
    return result;
}

NSString * _Nullable FengPythonCall(NSString *bootstrap,
                                    NSString *payloadJSON,
                                    NSString * _Nullable * _Nullable error) {
    if (!FengPythonInitialize(bootstrap)) {
        if (error) *error = FengPythonInitError;
        return nil;
    }
    PyEval_RestoreThread(FengMainTState);
    NSString *failure = nil;
    NSString *result = FengPythonCallLocked(payloadJSON, &failure);
    PyEval_SaveThread();
    if (error) *error = failure;
    return result;
}

// MARK: - 每源子解释器
// 每源保留一个 PyThreadState（子解释器本体），调用时 RestoreThread 取得
// 共享 GIL、SaveThread 释放；不逐调用建/删 tstate（Clear/Delete 的 GIL
// 前置条件易踩）。淘汰时 RestoreThread 后 EndInterpreter。
static NSMutableDictionary<NSString *, NSValue *> *FengSubTStates = nil;
static NSMutableDictionary<NSString *, NSNumber *> *FengSubInUse = nil;
static NSMutableArray<NSString *> *FengSubLRU = nil;
// End 失败且注册表槽位已被新 tstate 占用的孤儿 tstate：留此待重试
// End，绝不丢指针（丢了子解释器永不回收、线程状态成黑箱）
static NSMutableArray<NSValue *> *FengPendingEnd = nil;
static NSLock *FengSubLock = nil;
static const NSUInteger FengSubMax = 8;

static void FengSubInitRegistry(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        FengSubTStates = [NSMutableDictionary dictionary];
        FengSubInUse = [NSMutableDictionary dictionary];
        FengSubLRU = [NSMutableArray array];
        FengPendingEnd = [NSMutableArray array];
        FengSubLock = [[NSLock alloc] init];
    });
}

// 调用方不得持有 GIL。成功返回子解释器 tstate（已 SaveThread 释放
// GIL），失败返回 NULL 且 GIL 已释放。
static PyThreadState *FengCreateSubInterpreter(NSString *bootstrap,
                                               NSString **failureOut) {
    PyThreadState *subTState = Py_NewInterpreter();
    if (subTState == NULL) {
        if (failureOut) *failureOut = @"子解释器创建失败（Py_NewInterpreter）";
        PyThreadState_Swap(FengMainTState);
        PyEval_SaveThread();
        return NULL;
    }
    // 子解释器 os.environ 独立一份：进程级 environ 仍共享，但蜘蛛读的
    // os.environ 换成本解释器 dict，异源并行注入不串（C getenv 不受影响）。
    NSString *envIsolation =
        @"import os as _feng_os\n"
        @"_feng_os.environ = dict(_feng_os.environ)\n";
    int rc = PyRun_SimpleString(envIsolation.UTF8String);
    if (rc == 0) rc = PyRun_SimpleString(bootstrap.UTF8String);
    if (rc != 0) {
        if (failureOut) {
            *failureOut = [NSString stringWithFormat:
                @"子解释器 bootstrap 失败：%@", FengPythonErrorText()];
        }
        Py_EndInterpreter(subTState);
        PyThreadState_Swap(FengMainTState);
        PyEval_SaveThread();
        return NULL;
    }
    PyEval_SaveThread();  // 释放 GIL，tstate 保留待复用
    return subTState;
}

NSString * _Nullable FengPythonCallForModule(NSString *bootstrap,
                                             NSString *payloadJSON,
                                             NSString *moduleId,
                                             NSString * _Nullable * _Nullable error) {
    if (!FengPythonInitialize(bootstrap)) {
        if (error) *error = FengPythonInitError;
        return nil;
    }
    FengSubInitRegistry();
    PyThreadState *tstate = NULL;
    NSString *createFailure = nil;
    // 回退粘性：创建失败过的源不再反复重试子解释器（主解释器并发清/注
    // env 串源风险靠 Swift 侧每源队列+env 指纹重载兜，显形不静默）
    static NSMutableSet<NSString *> *fallbackModules = nil;
    static dispatch_once_t fbOnce;
    dispatch_once(&fbOnce, ^{ fallbackModules = [NSMutableSet set]; });
    [FengSubLock lock];
    BOOL stickyFallback = [fallbackModules containsObject:moduleId];
    [FengSubLock unlock];
    if (stickyFallback) {
        NSString *failure = nil;
        NSString *result = FengPythonCall(bootstrap, payloadJSON, &failure);
        if (error) *error = failure ?: @"子解释器此前创建失败，已回退主解释器（粘性）";
        return result;
    }
    [FengSubLock lock];
    NSValue *cached = FengSubTStates[moduleId];
    if (cached != nil) {
        tstate = (PyThreadState *)cached.pointerValue;
        FengSubInUse[moduleId] = @(FengSubInUse[moduleId].integerValue + 1);
        [FengSubLRU removeObject:moduleId];
        [FengSubLRU addObject:moduleId];
    }
    [FengSubLock unlock];
    if (tstate == NULL) {
        PyEval_RestoreThread(FengMainTState);
        tstate = FengCreateSubInterpreter(bootstrap, &createFailure);
        // 成功/失败两条路 GIL 都已由 SaveThread 释放，不再配对 Release
        // （旧版 Ensure 后永不 Release，GCD 线程复用后计数泄漏冻死）。
        if (tstate != NULL) {
            [FengSubLock lock];
            if (FengSubTStates[moduleId] == nil) {
                FengSubTStates[moduleId] = [NSValue valueWithPointer:tstate];
                FengSubInUse[moduleId] = @1;
                [FengSubLRU addObject:moduleId];
                // 孤儿 pending 先各重试 End 一次，失败留待下轮、不阻塞。
                // 先摘除认领再解锁 End，防两线程并发 End 同一 tstate
                NSMutableSet<NSValue *> *triedPending = [NSMutableSet set];
                while (YES) {
                    NSValue *pending = nil;
                    for (NSValue *candidate in FengPendingEnd) {
                        if (![triedPending containsObject:candidate]) {
                            pending = candidate;
                            break;
                        }
                    }
                    if (pending == nil) break;
                    [triedPending addObject:pending];
                    [FengPendingEnd removeObject:pending];
                    [FengSubLock unlock];
                    BOOL ended = FengEndSubInterpreter(
                        (PyThreadState *)pending.pointerValue);
                    [FengSubLock lock];
                    if (!ended) [FengPendingEnd addObject:pending];
                }
                // 超上限淘汰最久未用且不在用的子解释器。End 失败不丢
                // tstate（挂回注册表或 pending）、不队头阻塞：失败者
                // 挪队尾并继续试下一个候选，本轮试过的跳过防死循环。
                NSMutableSet<NSString *> *attempted = [NSMutableSet set];
                while (FengSubTStates.count > FengSubMax) {
                    NSString *victim = nil;
                    for (NSString *candidate in FengSubLRU) {
                        if (FengSubInUse[candidate].integerValue == 0
                            && ![attempted containsObject:candidate]) {
                            victim = candidate;
                            break;
                        }
                    }
                    if (victim == nil) break;
                    [attempted addObject:victim];
                    PyThreadState *victimTState =
                        (PyThreadState *)FengSubTStates[victim].pointerValue;
                    // 先摘注册表再 EndInterpreter（4号复核）：End 期间并发
                    // 调用查不到该源、不会拿到正在销毁的 tstate；End 失败
                    // （有自起线程/线程检查不过）再挂回，软上限不硬杀。
                    [FengSubTStates removeObjectForKey:victim];
                    [FengSubInUse removeObjectForKey:victim];
                    [FengSubLRU removeObject:victim];
                    [FengSubLock unlock];
                    BOOL ended = FengEndSubInterpreter(victimTState);
                    [FengSubLock lock];
                    if (!ended) {
                        if (FengSubTStates[victim] == nil) {
                            FengSubTStates[victim] =
                                [NSValue valueWithPointer:victimTState];
                            FengSubInUse[victim] = @0;
                            [FengSubLRU addObject:victim];
                        } else {
                            // 槽位已被新 tstate 占：旧的进 pending 待
                            // 重试 End，指针不许丢
                            NSValue *orphan =
                                [NSValue valueWithPointer:victimTState];
                            if (![FengPendingEnd containsObject:orphan]) {
                                [FengPendingEnd addObject:orphan];
                            }
                        }
                    }
                }
            } else {
                // 同源 Swift 侧串行，实际不会并发创建；防御性复用已有的，
                // 多余子解释器直接结束，不泄漏
                PyThreadState *extra = tstate;
                tstate = (PyThreadState *)FengSubTStates[moduleId].pointerValue;
                FengSubInUse[moduleId] = @(FengSubInUse[moduleId].integerValue + 1);
                [FengSubLock unlock];
                BOOL extraEnded = FengEndSubInterpreter(extra);
                [FengSubLock lock];
                if (!extraEnded) {
                    // End 失败不丢 tstate：进 pending 下轮重试
                    NSValue *orphan = [NSValue valueWithPointer:extra];
                    if (![FengPendingEnd containsObject:orphan]) {
                        [FengPendingEnd addObject:orphan];
                    }
                }
            }
            [FengSubLock unlock];
        }
    }
    if (tstate == NULL) {
        [FengSubLock lock];
        [fallbackModules addObject:moduleId];
        [FengSubLock unlock];
        // 回退主解释器（显形：error 注明，但结果仍返回）
        NSString *failure = nil;
        NSString *result = FengPythonCall(bootstrap, payloadJSON, &failure);
        if (error) {
            *error = failure ?: [NSString stringWithFormat:
                @"子解释器不可用已回退主解释器：%@", createFailure ?: @"未知"];
        }
        return result;
    }
    PyEval_RestoreThread(tstate);  // 取得共享 GIL
    NSString *failure = nil;
    NSString *result = FengPythonCallLocked(payloadJSON, &failure);
    PyEval_SaveThread();           // 释放 GIL
    [FengSubLock lock];
    FengSubInUse[moduleId] = @(MAX(0, FengSubInUse[moduleId].integerValue - 1));
    [FengSubLock unlock];
    if (error) *error = failure;
    return result;
}
