#import "PythonBridge.h"
#include <Python/Python.h>
#include <stdlib.h>

static BOOL FengPythonReady = NO;
static NSString *FengPythonInitError = nil;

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

static BOOL FengPythonInitialize(NSString *bootstrap) {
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
    FengPythonReady = YES;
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
    PyGILState_STATE gil = PyGILState_Ensure();
    NSString *failure = nil;
    NSString *result = FengPythonCallLocked(payloadJSON, &failure);
    PyGILState_Release(gil);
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
static NSLock *FengSubLock = nil;
static const NSUInteger FengSubMax = 8;

static void FengSubInitRegistry(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        FengSubTStates = [NSMutableDictionary dictionary];
        FengSubInUse = [NSMutableDictionary dictionary];
        FengSubLRU = [NSMutableArray array];
        FengSubLock = [[NSLock alloc] init];
    });
}

// 调用方须持有 GIL 且当前为主解释器线程状态。成功返回子解释器 tstate
// （已 SaveThread 释放 GIL），失败返回 NULL 且已回到主解释器。
static PyThreadState *FengCreateSubInterpreter(NSString *bootstrap,
                                               NSString **failureOut) {
    PyThreadState *mainTState = PyThreadState_Get();
    PyThreadState *subTState = Py_NewInterpreter();
    if (subTState == NULL) {
        if (failureOut) *failureOut = @"子解释器创建失败（Py_NewInterpreter）";
        PyThreadState_Swap(mainTState);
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
        PyThreadState_Swap(mainTState);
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
        PyGILState_STATE gil = PyGILState_Ensure();
        tstate = FengCreateSubInterpreter(bootstrap, &createFailure);
        // 创建成功时 GIL 已由 SaveThread 释放；失败时当前是主解释器，
        // 须 Release 配对 Ensure。两种情况都不能无条件 Release：
        // 成功路径 GIL 不在本线程，Release 会误放别人的锁。
        if (tstate == NULL) PyGILState_Release(gil);
        if (tstate != NULL) {
            [FengSubLock lock];
            if (FengSubTStates[moduleId] == nil) {
                FengSubTStates[moduleId] = [NSValue valueWithPointer:tstate];
                FengSubInUse[moduleId] = @1;
                [FengSubLRU addObject:moduleId];
                // 超上限淘汰最久未用且不在用的子解释器
                while (FengSubTStates.count > FengSubMax) {
                    NSString *victim = nil;
                    for (NSString *candidate in FengSubLRU) {
                        if (FengSubInUse[candidate].integerValue == 0) {
                            victim = candidate;
                            break;
                        }
                    }
                    if (victim == nil) break;
                    PyThreadState *victimTState =
                        (PyThreadState *)FengSubTStates[victim].pointerValue;
                    [FengSubTStates removeObjectForKey:victim];
                    [FengSubInUse removeObjectForKey:victim];
                    [FengSubLRU removeObject:victim];
                    [FengSubLock unlock];
                    PyEval_RestoreThread(victimTState);
                    Py_EndInterpreter(victimTState);  // 释放 GIL
                    [FengSubLock lock];
                }
            } else {
                // 同源 Swift 侧串行，实际不会并发创建；防御性复用已有的，
                // 多余子解释器直接结束，不泄漏
                PyThreadState *extra = tstate;
                tstate = (PyThreadState *)FengSubTStates[moduleId].pointerValue;
                FengSubInUse[moduleId] = @(FengSubInUse[moduleId].integerValue + 1);
                [FengSubLock unlock];
                PyEval_RestoreThread(extra);
                Py_EndInterpreter(extra);
                [FengSubLock lock];
            }
            [FengSubLock unlock];
        }
    }
    if (tstate == NULL) {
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
