// RemuxKit C 桥（自写）：FFmpeg 8.1 拆流 + fMP4 重封装，字节由 Swift 供、读不看后缀
#ifndef MR_DEMUXER_H
#define MR_DEMUXER_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct MRSession MRSession;
// Swift 供字节：返回读到的字节数，0=EOF，负=错误；seek 返回新位置，负=不支持
// 取消契约：mr_cancel 只能打断 FFmpeg 内部等待，打不断 Swift 侧阻塞读；
// read_fn 等字节时须分片等待（建议 ≤500ms 一片）并查自家取消标志，取消后尽快回负
typedef int (*MRReadFn)(void *opaque, uint8_t *buf, int size);
typedef int64_t (*MRSeekFn)(void *opaque, int64_t offset, int whence);
// fMP4 分片吐出（init 段 is_init=1）
typedef void (*MRWriteFn)(void *opaque, const uint8_t *buf, int size, int is_init);

typedef struct {
    const char *video_codec;   // "h264"/"hevc"/...
    const char *audio_codec;
    int width, height;
    double duration;           // 秒，未知 0
    int is_live;
} MRInfo;

// 打开一路输入（直链/HLS自抓字节流/FLV）；audio_opaque 非空 = 分离音轨第二路
MRSession *mr_open(void *opaque, MRReadFn read_fn, MRSeekFn seek_fn,
                   void *audio_opaque, MRReadFn audio_read_fn, MRSeekFn audio_seek_fn,
                   MRInfo *info_out, char *err, int err_size);
// mr_open 阶段 session 未返回、不可取消，只靠 read_fn 分片超时；
// seek_fn 的 whence 是 POSIX SEEK_SET/CUR/END
// 开始重封装：阻塞泵包直到 EOF/取消；write_fn 收 fMP4。
// 失败（rc<0）时 err 带泵包诊断：阶段/codec/失败包 pts/dts/已写包数/产出时长/rc+av_strerror，
// Swift 拼进错误文案，真机截图一图定位（旧版只回 rc，泵包 -22 看不出卡在哪）。
int mr_pump(MRSession *s, void *write_opaque, MRWriteFn write_fn, char *err, int err_size);
void mr_cancel(MRSession *s);
// 契约：mr_close 必须在 mr_pump 返回后调用；写失败靠 Swift 侧调 mr_cancel 停泵
void mr_close(MRSession *s);

#ifdef __cplusplus
}
#endif
#endif
