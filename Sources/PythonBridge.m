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

NSString * _Nullable FengPythonCall(NSString *bootstrap,
                                    NSString *payloadJSON,
                                    NSString * _Nullable * _Nullable error) {
    if (!FengPythonInitialize(bootstrap)) {
        if (error) *error = FengPythonInitError;
        return nil;
    }
    PyGILState_STATE gil = PyGILState_Ensure();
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
    PyGILState_Release(gil);
    if (error) *error = failure;
    return result;
}
