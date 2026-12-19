// RemuxKit C 桥实现（自写）：自定义 AVIO + 拆流 + fMP4 重封装
#include "MRDemuxer.h"
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/common.h>
#include <libavutil/mem.h>
#include <libavutil/intreadwrite.h>
#include <stdlib.h>
#include <stdio.h>
#include <errno.h>
#include <libavcodec/bsf.h>
#include <stdatomic.h>
#include <string.h>

struct MRSession {
    int open_ret;              // open_input/find_stream_info 的真实 rc，报错带出
    const char *open_stage;
    AVFormatContext *in[2];
    int stream_map[2][8];      // 输入流 -> 输出流，-1 跳过
    int selected[2][8];        // codec 白名单门选中的流（mr_open 定，pump 只映射这些）
    AVBSFContext *bsf[2][8];   // 每路输入流的 bsf（可为 NULL）
    atomic_int cancelled;      // 0 运行 / 1 用户取消 / 2 写失败
    int64_t base[2][8];        // 公共时间基准（各流 time_base 单位），保 A/V 起始偏移
    int64_t last_dts[16];      // 每输出流上次写出的 dts（输出 time_base），NOPTS=未写
    int64_t last_dur[16];      // 每输出流上次包时长，单调 bump 步长
    int64_t ts_shift[16];      // 每输出流累计平移：负 dts/时间戳重置拼接时整体后移
    // 泵包诊断（1.1.19）：首个失败的阶段/codec/包时间戳 + 累计产出，
    // mr_pump 失败时格式化进 err，Swift 拼错误文案截图定位
    const char *video_codec, *audio_codec;
    const char *cur_stage;     // 当前泵包阶段，write/filter 失败时取
    const char *fail_stage;
    int fail_rc;
    const char *fail_stream;   // "video"/"audio"/""
    double fail_pts, fail_dts; // 秒，NOPTS 时 -1
    int64_t packets_written;
    double out_seconds;        // 已写包的最大 pts（秒）
};

// pair 打包 [read_fn, opaque, seek_fn, &cancelled]
static int read_cb(void *opaque, uint8_t *buf, int size) {
    void **pair = (void **)opaque;
    if (atomic_load((atomic_int *)pair[3])) return AVERROR_EXIT;
    MRReadFn fn = (MRReadFn)pair[0];
    int n = fn(pair[1], buf, size);
    if (atomic_load((atomic_int *)pair[3])) return AVERROR_EXIT;
    // 防御：供字节侧回 -1 会被 FFmpeg 读成 AVERROR(EPERM) 盖住真因
    // （1.1.18 Emby 真机 open_input rc=-1 实锤），统一翻译成 EIO。
    if (n == -1) return AVERROR(EIO);
    return n == 0 ? AVERROR_EOF : n;
}
static int64_t seek_cb(void *opaque, int64_t offset, int whence) {
    void **pair = (void **)opaque;
    if (atomic_load((atomic_int *)pair[3])) return AVERROR_EXIT;
    MRSeekFn fn = (MRSeekFn)pair[2];
    if (!fn) return AVERROR(ENOSYS);
    // AVSEEK_SIZE 也透传：Swift 侧有 Content-Length 总长可回，
    // MKV/MP4 demuxer 靠它定位尾部 cues/moov
    int64_t r = fn(pair[1], offset, whence & ~AVSEEK_FORCE);
    return r == -1 ? AVERROR(ENOSYS) : r;   // 同 read：-1 不许冒充 EPERM
}
static int interrupt_cb(void *opaque) {
    return atomic_load((atomic_int *)opaque) != 0;
}

static AVFormatContext *open_one(MRSession *s, void *opaque, MRReadFn rf, MRSeekFn sf) {
    void **pair = malloc(sizeof(void *) * 4);
    if (!pair) return NULL;
    pair[0] = (void *)rf; pair[1] = opaque; pair[2] = (void *)sf;
    pair[3] = (void *)&s->cancelled;
    uint8_t *buf = av_malloc(65536);
    AVIOContext *avio = buf ? avio_alloc_context(buf, 65536, 0, pair, read_cb, NULL, sf ? seek_cb : NULL) : NULL;
    AVFormatContext *fmt = avformat_alloc_context();
    if (!avio || !fmt) {
        if (avio) { av_freep(&avio->buffer); avio_context_free(&avio); }
        else av_free(buf);
        avformat_free_context(fmt);
        free(pair);
        return NULL;
    }
    fmt->pb = avio;
    if (sf) avio->seekable = AVIO_SEEKABLE_NORMAL;   // Swift 只给真 Range seek 才注册 sf
    // GENPTS 补 FLV/AVI 缺失 pts；探针上限防慢源 open 阶段无限读（映匣同口径 4MB/2s）
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_GENPTS;
    fmt->probesize = 4 * 1024 * 1024;
    fmt->max_analyze_duration = 2 * AV_TIME_BASE;
    fmt->interrupt_callback.callback = interrupt_cb;
    fmt->interrupt_callback.opaque = &s->cancelled;
    int ret = avformat_open_input(&fmt, NULL, NULL, NULL);
    if (ret < 0) {
        s->open_ret = ret; s->open_stage = "open_input";
        // open_input 失败会释放 fmt 本体，自定义 pb 与 pair 归我们收
        av_freep(&avio->buffer);
        avio_context_free(&avio);
        free(pair);
        return NULL;
    }
    ret = avformat_find_stream_info(fmt, NULL);
    if (ret < 0) {
        s->open_ret = ret; s->open_stage = "find_stream_info";
        avformat_close_input(&fmt);
        av_freep(&avio->buffer);
        avio_context_free(&avio);
        free(pair);
        return NULL;
    }
    return fmt;
}

static void set_err(char *err, int err_size, const char *msg) {
    if (err && err_size > 0) snprintf(err, err_size, "%s", msg);
}

// 记录首个泵包失败（先到者赢，后续连锁错误不覆盖根因）。
// pkt 可为 NULL；pts/dts 按输入流 time_base 换算成秒带出。
static void record_fail(MRSession *s, const char *stage, int rc,
                        int k, int i, const AVPacket *pkt) {
    if (s->fail_stage || rc >= 0) return;
    s->fail_stage = stage ? stage : (s->cur_stage ? s->cur_stage : "pump");
    s->fail_rc = rc;
    s->fail_stream = "";
    s->fail_pts = s->fail_dts = -1;
    if (k >= 0 && k < 2 && s->in[k] && i >= 0 && i < (int)s->in[k]->nb_streams) {
        AVStream *is = s->in[k]->streams[i];
        enum AVMediaType type = is->codecpar->codec_type;
        s->fail_stream = type == AVMEDIA_TYPE_VIDEO ? "video"
                       : type == AVMEDIA_TYPE_AUDIO ? "audio" : "other";
        if (pkt) {
            if (pkt->pts != AV_NOPTS_VALUE)
                s->fail_pts = pkt->pts * av_q2d(is->time_base);
            if (pkt->dts != AV_NOPTS_VALUE)
                s->fail_dts = pkt->dts * av_q2d(is->time_base);
        }
    }
}

// mr_pump 返回前把诊断格式化进 err（成功/用户取消也带产出量，中途中断可定位）
static void format_pump_diag(MRSession *s, int rc, char *err, int err_size) {
    if (!err || err_size <= 0) return;
    // 首个失败的 fail_rc 优先：收尾合成 rc（-2 取消/-3 写读失败兜底）
    // 与 fail_stage 错配会误导定位，阶段与 rc 必须同源
    int diag_rc = s->fail_rc != 0 ? s->fail_rc : rc;
    char ebuf[96];
    av_strerror(diag_rc, ebuf, sizeof(ebuf));
    const char *stage = s->fail_stage ? s->fail_stage
                      : (diag_rc == -2 ? "cancelled" : (s->cur_stage ? s->cur_stage : "pump"));
    snprintf(err, err_size,
             "阶段=%s rc=%d (%s) codec=%s/%s 流=%s pts=%.3f dts=%.3f 已写包=%lld 产出=%.1fs",
             stage, diag_rc, ebuf,
             s->video_codec ? s->video_codec : "none",
             s->audio_codec ? s->audio_codec : "none",
             s->fail_stream && s->fail_stream[0] ? s->fail_stream : "-",
             s->fail_pts, s->fail_dts,
             (long long)s->packets_written, s->out_seconds);
}

// codec 白名单门（片A P0）：fMP4+AVPlayer 只认 H.264/HEVC 视频与
// AAC/AC3/EAC3/MP3/ALAC 音频。mr_open 选流时过门，不过门明确失败回退，
// 不映射进 pump 泵到 muxer -22 才死；多音轨只选第一条过门的。
static int video_codec_allowed(enum AVCodecID id) {
    return id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC;
}
static int audio_codec_allowed(enum AVCodecID id) {
    return id == AV_CODEC_ID_AAC || id == AV_CODEC_ID_AC3 || id == AV_CODEC_ID_EAC3
        || id == AV_CODEC_ID_MP3 || id == AV_CODEC_ID_ALAC;
}

MRSession *mr_open(void *opaque, MRReadFn rf, MRSeekFn sf,
                   void *a_opaque, MRReadFn a_rf, MRSeekFn a_sf,
                   MRInfo *info, char *err, int err_size) {
    if (!opaque || !rf || !info || (a_opaque && !a_rf)) { set_err(err, err_size, "bad args"); return NULL; }
    MRSession *s = calloc(1, sizeof(*s));
    if (!s) { set_err(err, err_size, "oom"); return NULL; }
    atomic_init(&s->cancelled, 0);
    s->fail_pts = s->fail_dts = -1;
    for (int k = 0; k < 2; k++)
        for (int i = 0; i < 8; i++) s->stream_map[k][i] = -1;
    for (int i = 0; i < 16; i++) s->last_dts[i] = AV_NOPTS_VALUE;
    s->in[0] = open_one(s, opaque, rf, sf);
    if (!s->in[0]) {
        char msg[160], ebuf[96];
        av_strerror(s->open_ret, ebuf, sizeof(ebuf));
        snprintf(msg, sizeof(msg), "阶段=open/%s rc=%d (%s)",
                 s->open_stage ? s->open_stage : "open_input", s->open_ret, ebuf);
        set_err(err, err_size, msg); free(s); return NULL;
    }
    if (a_opaque) {
        s->in[1] = open_one(s, a_opaque, a_rf, a_sf);
        if (!s->in[1]) {
            char msg[160], ebuf[96];
            av_strerror(s->open_ret, ebuf, sizeof(ebuf));
            snprintf(msg, sizeof(msg), "阶段=open/audio-%s rc=%d (%s)",
                     s->open_stage ? s->open_stage : "open_input", s->open_ret, ebuf);
            set_err(err, err_size, msg); mr_close(s); return NULL;
        }
    }
    memset(info, 0, sizeof(*info));
    // 选流过门：第一路选第一条过门视频；音频取分离路（有则）否则第一路，
    // 选第一条过门音频。有视频/音频流却无一过门 -> 明确报不支持的 codec。
    int n_in = s->in[1] ? 2 : 1;
    {
        int audio_k = n_in == 2 ? 1 : 0;
        const char *bad_video = NULL, *bad_audio = NULL;
        int have_video = 0, have_audio = 0;
        for (int i = 0; i < (int)s->in[0]->nb_streams && i < 8; i++) {
            AVCodecParameters *p = s->in[0]->streams[i]->codecpar;
            if (p->codec_type != AVMEDIA_TYPE_VIDEO) continue;
            have_video = 1;
            if (!bad_video) bad_video = avcodec_get_name(p->codec_id);
            if (!info->video_codec && video_codec_allowed(p->codec_id)) {
                s->selected[0][i] = 1;
                info->video_codec = avcodec_get_name(p->codec_id);
                s->video_codec = info->video_codec;
                info->width = p->width; info->height = p->height;
            }
        }
        for (int i = 0; i < (int)s->in[audio_k]->nb_streams && i < 8; i++) {
            AVCodecParameters *p = s->in[audio_k]->streams[i]->codecpar;
            if (p->codec_type != AVMEDIA_TYPE_AUDIO) continue;
            have_audio = 1;
            if (!bad_audio) bad_audio = avcodec_get_name(p->codec_id);
            if (!info->audio_codec && audio_codec_allowed(p->codec_id)) {
                s->selected[audio_k][i] = 1;
                info->audio_codec = avcodec_get_name(p->codec_id);
                s->audio_codec = info->audio_codec;
            }
        }
        if (!info->video_codec || (have_audio && !info->audio_codec)
            || (n_in == 2 && !have_audio)) {
            char msg[160];
            snprintf(msg, sizeof(msg), "阶段=open/codec unsupported codec video=%s audio=%s",
                     info->video_codec ? info->video_codec : (bad_video ? bad_video : "none"),
                     info->audio_codec ? info->audio_codec : (bad_audio ? bad_audio : "none"));
            (void)have_video;
            set_err(err, err_size, msg);
            mr_close(s);
            return NULL;
        }
    }
    if (s->in[0]->duration > 0) info->duration = s->in[0]->duration / (double)AV_TIME_BASE;
    else {
        // HLS/TS 输入 format duration 常为 AV_NOPTS，但流级 duration 可能有
        // （清单分片时长求和/TS 时间戳推算）；逐流取最大兜底，
        // 否则宿主总时长恒 0、进度条拉满（真机云初令 0:13/0:00 实锤）
        double best = 0;
        for (int k = 0; k < n_in; k++) {
            for (int i = 0; i < (int)s->in[k]->nb_streams; i++) {
                AVStream *st = s->in[k]->streams[i];
                if (st->duration > 0) {
                    double d = st->duration * av_q2d(st->time_base);
                    if (d > best) best = d;
                }
            }
        }
        info->duration = best;
        if (best <= 0) info->is_live = 1;
    }
    return s;
}

typedef struct {
    void *opaque; MRWriteFn fn; int in_init;
    int64_t box_left;      // 当前顶层 box 剩余字节（含未读完的头）
    uint8_t hdr[16]; int hdr_have, hdr_need, cur_is_moov;
} WriteCtx;
// in_init 在 moov box 完整写出后翻转：delay_moov 时 moov 随首批包才吐，
// 不能在 write_header 后就翻。按顶层 box 扫描，chunk 跨界靠状态机续上。
static int write_cb(void *opaque, const uint8_t *buf, int size) {
    WriteCtx *w = (WriteCtx *)opaque;
    w->fn(w->opaque, buf, size, w->in_init);
    if (!w->in_init) return size;
    int pos = 0;
    while (pos < size) {
        if (w->box_left == 0) {   // 读 box 头（8 字节，size==1 时 16）
            int want = (w->hdr_have < 8 ? 8 : w->hdr_need) - w->hdr_have;
            int take = FFMIN(want, size - pos);
            memcpy(w->hdr + w->hdr_have, buf + pos, take);
            w->hdr_have += take; pos += take;
            if (w->hdr_have < 8) break;
            uint32_t sz32 = AV_RB32(w->hdr);
            if (sz32 == 1 && w->hdr_have < 16) { w->hdr_need = 16; continue; }
            int64_t box_size = sz32 == 1 ? (int64_t)AV_RB64(w->hdr + 8) : sz32;
            w->cur_is_moov = !memcmp(w->hdr + 4, "moov", 4);
            w->box_left = box_size - w->hdr_have;
            w->hdr_have = 0; w->hdr_need = 8;
            if (w->box_left <= 0) {   // 空/坏 box 不卡状态机
                if (w->cur_is_moov) { w->in_init = 0; return size; }
                w->box_left = 0;
            }
        } else {
            int64_t take = FFMIN(w->box_left, (int64_t)(size - pos));
            w->box_left -= take; pos += (int)take;
            if (w->box_left == 0 && w->cur_is_moov) { w->in_init = 0; return size; }
        }
    }
    return size;
}

// 按源形态挂 bsf：TS 的 ADTS AAC 无 extradata -> aac_adtstoasc 补 AudioSpecificConfig；
// H.264/HEVC 无 extradata（参数集在带内）-> extract_extradata。已有 extradata 的直拷。
static int setup_stream(MRSession *s, int k, int i, AVStream *is, AVStream *os) {
    AVCodecParameters *p = is->codecpar;
    const char *name = NULL;
    if (p->extradata_size == 0) {
        if (p->codec_id == AV_CODEC_ID_AAC) name = "aac_adtstoasc";
        else if (p->codec_id == AV_CODEC_ID_H264 || p->codec_id == AV_CODEC_ID_HEVC)
            name = "extract_extradata";
    }
    if (!name) {
        int ret = avcodec_parameters_copy(os->codecpar, p);
        if (ret < 0) return ret;
    } else {
        const AVBitStreamFilter *f = av_bsf_get_by_name(name);
        if (!f) return AVERROR_BSF_NOT_FOUND;
        AVBSFContext *bsf = NULL;
        int ret = av_bsf_alloc(f, &bsf);
        if (ret < 0) return ret;
        ret = avcodec_parameters_copy(bsf->par_in, p);
        if (ret >= 0) {
            bsf->time_base_in = is->time_base;
            ret = av_bsf_init(bsf);
        }
        if (ret >= 0) ret = avcodec_parameters_copy(os->codecpar, bsf->par_out);
        if (ret < 0) { av_bsf_free(&bsf); return ret; }
        s->bsf[k][i] = bsf;
    }
    os->codecpar->codec_tag = (p->codec_id == AV_CODEC_ID_HEVC) ? MKTAG('h','v','c','1') : 0;
    return 0;
}

// 时间戳归一后写一包；pkt 内容被 muxer 消费后由调用方 unref
static int write_packet(MRSession *s, AVFormatContext *out, int k, int i, AVPacket *pkt) {
    AVStream *is = s->in[k]->streams[i];
    AVStream *os = out->streams[s->stream_map[k][i]];
    pkt->stream_index = os->index;
    int64_t start = s->base[k][i];
    if (pkt->pts != AV_NOPTS_VALUE)
        pkt->pts = av_rescale_q_rnd(pkt->pts - start, is->time_base, os->time_base,
                                    AV_ROUND_NEAR_INF | AV_ROUND_PASS_MINMAX);
    if (pkt->dts != AV_NOPTS_VALUE)
        pkt->dts = av_rescale_q_rnd(pkt->dts - start, is->time_base, os->time_base,
                                    AV_ROUND_NEAR_INF | AV_ROUND_PASS_MINMAX);
    pkt->duration = av_rescale_q(pkt->duration, is->time_base, os->time_base);
    // 单调化：NOPTS 互填（都缺则接上次 dts+时长合成）；负 dts 与时间戳重置
    // （HLS discontinuity/拼接）不截 0，整流累计平移，后续包同移保 A/V 偏移。
    // 截 0 会把多个负 dts 压成同一个 0，mov mux 非单调直接 EINVAL(rc=-22)。
    int oi = os->index;
    if (oi < 0 || oi >= 16) return AVERROR(EINVAL);
    if (pkt->pts == AV_NOPTS_VALUE && pkt->dts != AV_NOPTS_VALUE) pkt->pts = pkt->dts;
    if (pkt->dts == AV_NOPTS_VALUE && pkt->pts != AV_NOPTS_VALUE) pkt->dts = pkt->pts;
    if (pkt->dts == AV_NOPTS_VALUE) {
        pkt->dts = s->last_dts[oi] == AV_NOPTS_VALUE ? 0
                   : s->last_dts[oi] + FFMAX(s->last_dur[oi], 1);
        pkt->pts = pkt->dts;
    } else {
        pkt->pts += s->ts_shift[oi];
        pkt->dts += s->ts_shift[oi];
        // 单调下限：首包不低于 0；已有历史包时不低于 last+step。
        // 负 dts 若只平移到 0，last_dts>0 时仍回退（discontinuity 重置），
        // 必须与非负回退共用同一下限，整流累计平移才成立。
        int64_t floor_dts = 0;
        if (s->last_dts[oi] != AV_NOPTS_VALUE)
            floor_dts = FFMAX(floor_dts, s->last_dts[oi] + FFMAX(s->last_dur[oi], 1));
        int64_t delta = pkt->dts < floor_dts ? floor_dts - pkt->dts : 0;
        if (delta > 0) {
            s->ts_shift[oi] += delta;
            pkt->pts += delta;
            pkt->dts += delta;
        }
    }
    if (pkt->pts < pkt->dts) pkt->pts = pkt->dts;
    s->last_dts[oi] = pkt->dts;
    if (pkt->duration > 0) s->last_dur[oi] = pkt->duration;
    pkt->pos = -1;
    // mux 消费 pkt 前先记诊断量：失败包 pts/dts（输出 time_base 秒）+ 产出进度
    double pts_sec = pkt->pts * av_q2d(os->time_base);
    double dts_sec = pkt->dts * av_q2d(os->time_base);
    int ret = av_interleaved_write_frame(out, pkt);
    if (ret < 0) {
        if (!s->fail_stage) {
            s->fail_stage = (s->cur_stage && !strcmp(s->cur_stage, "pump")) ? "pump-write"
                          : (s->cur_stage ? s->cur_stage : "pump-write");
            s->fail_rc = ret;
            s->fail_stream = is->codecpar->codec_type == AVMEDIA_TYPE_VIDEO ? "video" : "audio";
            s->fail_pts = pts_sec;
            s->fail_dts = dts_sec;
        }
        return ret;
    }
    s->packets_written++;
    if (pts_sec > s->out_seconds) s->out_seconds = pts_sec;
    return ret;
}

// 状态只允许 0->1（取消）或 0->2（写/读失败），先到者赢
static void set_state(MRSession *s, int v) {
    int expected = 0;
    atomic_compare_exchange_strong(&s->cancelled, &expected, v);
}

// priming 队列：write_header 前预读的包（已过 bsf），header 后按序写出
typedef struct { int k, i; AVPacket *pkt; } Queued;
typedef struct { Queued *v; int n, cap; int64_t bytes; } Queue;
#define MR_QUEUE_MAX_BYTES (64 * 1024 * 1024)  // priming 队列字节硬上限

static int queue_push(Queue *q, int k, int i, AVPacket *pkt) {
    if (q->bytes + pkt->size > MR_QUEUE_MAX_BYTES) return AVERROR(ENOMEM);
    if (q->n == q->cap) {
        int cap = q->cap ? q->cap * 2 : 64;
        Queued *v = realloc(q->v, sizeof(Queued) * cap);
        if (!v) return AVERROR(ENOMEM);
        q->v = v; q->cap = cap;
    }
    AVPacket *copy = av_packet_alloc();
    if (!copy) return AVERROR(ENOMEM);
    av_packet_move_ref(copy, pkt);
    q->v[q->n].k = k; q->v[q->n].i = i; q->v[q->n].pkt = copy;
    q->n++;
    q->bytes += copy->size;
    return 0;
}
static void queue_free(Queue *q) {
    for (int j = 0; j < q->n; j++) av_packet_free(&q->v[j].pkt);
    free(q->v);
    q->v = NULL; q->n = q->cap = 0; q->bytes = 0;
}

// bsf 首包以 NEW_EXTRADATA side data 吐参数集/ASC，捕获进输出流 codecpar，
// 否则 empty_moov 的 init 段里 avcC/hvcC/esds 是空的，AVPlayer 建不了 format description
static int capture_extradata(AVStream *os, AVPacket *pkt) {
    size_t size = 0;
    uint8_t *data = av_packet_get_side_data(pkt, AV_PKT_DATA_NEW_EXTRADATA, &size);
    if (!data || size == 0) return 0;
    uint8_t *copy = av_mallocz(size + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!copy) return AVERROR(ENOMEM);
    memcpy(copy, data, size);
    av_freep(&os->codecpar->extradata);
    os->codecpar->extradata = copy;
    os->codecpar->extradata_size = (int)size;
    return 1;
}

// 把一包过 bsf（或直通）；pkt 所有权被消费。q 非空=入队（priming），空=直接写
static int filter_packet(MRSession *s, AVFormatContext *out, int k, int i,
                         AVPacket *pkt, AVPacket *outpkt, Queue *q) {
    AVBSFContext *bsf = s->bsf[k][i];
    if (!bsf) {
        int ret = q ? queue_push(q, k, i, pkt) : write_packet(s, out, k, i, pkt);
        if (ret < 0) record_fail(s, NULL, ret, k, i, pkt);
        av_packet_unref(pkt);
        return ret;
    }
    int ret = av_bsf_send_packet(bsf, pkt);   // 成功则 pkt 已被 bsf 消费
    if (ret < 0) { record_fail(s, NULL, ret, k, i, pkt); av_packet_unref(pkt); return ret; }
    while ((ret = av_bsf_receive_packet(bsf, outpkt)) == 0) {
        AVStream *os = out->streams[s->stream_map[k][i]];
        if (os->codecpar->extradata_size == 0) {
            int c = capture_extradata(os, outpkt);
            if (c < 0) { record_fail(s, NULL, c, k, i, outpkt); av_packet_unref(outpkt); return c; }
        }
        ret = q ? queue_push(q, k, i, outpkt) : write_packet(s, out, k, i, outpkt);
        if (ret < 0) record_fail(s, NULL, ret, k, i, outpkt);
        av_packet_unref(outpkt);
        if (ret < 0) return ret;
    }
    if (ret != AVERROR(EAGAIN) && ret != AVERROR_EOF) record_fail(s, NULL, ret, k, i, NULL);
    return ret == AVERROR(EAGAIN) || ret == AVERROR_EOF ? 0 : ret;
}

// 输入 EOF 时冲刷该路全部 bsf 的尾包
static int flush_bsfs(MRSession *s, AVFormatContext *out, int k, AVPacket *outpkt, Queue *q) {
    for (int i = 0; i < 8; i++) {
        if (!s->bsf[k][i] || s->stream_map[k][i] < 0) continue;
        int ret = av_bsf_send_packet(s->bsf[k][i], NULL);
        if (ret < 0 && ret != AVERROR_EOF) { record_fail(s, NULL, ret, k, i, NULL); return ret; }
        while ((ret = av_bsf_receive_packet(s->bsf[k][i], outpkt)) == 0) {
            AVStream *os = out->streams[s->stream_map[k][i]];
            if (os->codecpar->extradata_size == 0) capture_extradata(os, outpkt);
            ret = q ? queue_push(q, k, i, outpkt) : write_packet(s, out, k, i, outpkt);
            if (ret < 0) record_fail(s, NULL, ret, k, i, outpkt);
            av_packet_unref(outpkt);
            if (ret < 0) return ret;
        }
        if (ret != AVERROR_EOF && ret != AVERROR(EAGAIN)) {
            record_fail(s, NULL, ret, k, i, NULL);
            return ret;
        }
    }
    return 0;
}

int mr_pump(MRSession *s, void *write_opaque, MRWriteFn write_fn, char *err, int err_size) {
    if (!s || !write_fn) { set_err(err, err_size, "阶段=pump rc=-1 (bad args)"); return -1; }
    s->cur_stage = "pump-setup";
    AVFormatContext *out = NULL;
    AVPacket *pkt = NULL, *outpkt = NULL;
    Queue q = {0};
    AVPacket *held[2] = { NULL, NULL };  // 分离输入时间戳调度各持一包
    int have_held[2] = { 0, 0 };
    int ret = avformat_alloc_output_context2(&out, NULL, "mp4", NULL);
    if (ret < 0 || !out) {
        int rc = ret < 0 ? ret : AVERROR(EINVAL);
        record_fail(s, "pump-setup", rc, -1, -1, NULL);
        format_pump_diag(s, rc, err, err_size);
        return rc;
    }
    WriteCtx w = { write_opaque, write_fn, 1 };
    uint8_t *buf = av_malloc(65536);
    out->pb = buf ? avio_alloc_context(buf, 65536, 1, &w, NULL, write_cb, NULL) : NULL;
    if (!out->pb) { av_free(buf); ret = AVERROR(ENOMEM); goto done; }
    out->flags |= AVFMT_FLAG_CUSTOM_IO;
    int n_in = s->in[1] ? 2 : 1;
    for (int k = 0; k < n_in; k++) {
        for (int i = 0; i < (int)s->in[k]->nb_streams && i < 8; i++) {
            // 只映射 mr_open 白名单门选中的流（一条视频+一条音频）
            if (!s->selected[k][i]) continue;
            AVStream *os = avformat_new_stream(out, NULL);
            if (!os) { ret = AVERROR(ENOMEM); goto done; }
            s->stream_map[k][i] = os->index;
            ret = setup_stream(s, k, i, s->in[k]->streams[i], os);
            if (ret < 0) { record_fail(s, "pump-setup", ret, k, i, NULL); goto done; }
        }
    }
    // 公共基准：各映射流 start_time 的最小值（统一到 AV_TIME_BASE 比较），
    // 每流减同一基准而非各自 start_time，音视频起始偏移/分离音轨延迟不被抹掉
    {
        int64_t min_base = INT64_MAX;
        for (int k = 0; k < n_in; k++)
            for (int i = 0; i < (int)s->in[k]->nb_streams && i < 8; i++) {
                if (s->stream_map[k][i] < 0) continue;
                AVStream *is = s->in[k]->streams[i];
                if (is->start_time == AV_NOPTS_VALUE) continue;
                int64_t v = av_rescale_q(is->start_time, is->time_base, AV_TIME_BASE_Q);
                if (v < min_base) min_base = v;
            }
        if (min_base == INT64_MAX) min_base = 0;
        for (int k = 0; k < n_in; k++)
            for (int i = 0; i < (int)s->in[k]->nb_streams && i < 8; i++)
                s->base[k][i] = av_rescale_q(min_base, AV_TIME_BASE_Q,
                                             s->in[k]->streams[i]->time_base);
    }
    pkt = av_packet_alloc();
    outpkt = av_packet_alloc();
    if (!pkt || !outpkt) { ret = AVERROR(ENOMEM); goto done; }
    int active[2] = {1, n_in == 2};
    // priming：挂了 bsf 且 extradata 仍空的流，先预读到捕获参数集/ASC 再写 header；
    // 预读包入队不丢。捕获不到（EOF/超上限）就 fail-fast，不发坏 init
    ret = 0;
    s->cur_stage = "priming";
    int priming_reads = 0;
    while (!atomic_load(&s->cancelled) && (active[0] || active[1]) &&
           q.n < 512 && priming_reads < 4096) {
        int need = 0;
        for (int k = 0; k < n_in; k++)
            for (int i = 0; i < 8; i++)
                if (s->bsf[k][i] && s->stream_map[k][i] >= 0 &&
                    out->streams[s->stream_map[k][i]]->codecpar->extradata_size == 0)
                    need = 1;
        if (!need) break;
        for (int k = 0; k < n_in && !atomic_load(&s->cancelled); k++) {
            if (!active[k]) continue;
            priming_reads++;
            int r = av_read_frame(s->in[k], pkt);
            if (r < 0) {
                active[k] = 0;
                if (r == AVERROR_EOF) {
                    r = flush_bsfs(s, out, k, outpkt, &q);
                    if (r < 0) { record_fail(s, "priming-flush", r, k, -1, NULL); set_state(s, 2); ret = r; }
                } else if (!atomic_load(&s->cancelled)) {
                    record_fail(s, "priming-read", r, k, -1, NULL);
                    set_state(s, 2); ret = r;
                }
                continue;
            }
            int i = pkt->stream_index;
            if (i < 8 && s->stream_map[k][i] >= 0) {
                s->cur_stage = "priming-filter";
                r = filter_packet(s, out, k, i, pkt, outpkt, &q);
                if (r < 0) { record_fail(s, "priming-filter", r, k, i, NULL); set_state(s, 2); ret = r; }
            } else {
                av_packet_unref(pkt);
            }
        }
    }
    if (!atomic_load(&s->cancelled)) {
        for (int k = 0; k < n_in; k++)
            for (int i = 0; i < 8; i++)
                if (s->bsf[k][i] && s->stream_map[k][i] >= 0 &&
                    out->streams[s->stream_map[k][i]]->codecpar->extradata_size == 0) {
                    record_fail(s, "priming-extradata", AVERROR_INVALIDDATA, k, i, NULL);
                    set_state(s, 2);
                    ret = AVERROR_INVALIDDATA;
                }
    }
    if (atomic_load(&s->cancelled) != 0) goto done;   // 取消期不发可能坏的 init
    // AC3/EAC3 无 extradata，empty_moov 在解析到首包前写不出 dac3/dec3，
    // write_header 直接 EINVAL；delay_moov 让 moov 延到首包解析后写。
    // Swift 侧按 box 类型切分（ftyp/moov 进 init），moov 晚到不影响组装。
    int need_delay_moov = 0;
    for (int k = 0; k < n_in; k++)
        for (int i = 0; i < 8; i++) {
            if (s->stream_map[k][i] < 0) continue;
            enum AVCodecID id = s->in[k]->streams[i]->codecpar->codec_id;
            if (id == AV_CODEC_ID_AC3 || id == AV_CODEC_ID_EAC3) need_delay_moov = 1;
        }
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "movflags", need_delay_moov
                ? "frag_keyframe+empty_moov+default_base_moof+delay_moov"
                : "frag_keyframe+empty_moov+default_base_moof", 0);
    av_dict_set(&opts, "frag_duration", "2000000", 0);
    s->cur_stage = "write_header";
    ret = avformat_write_header(out, &opts);
    av_dict_free(&opts);
    if (ret < 0) { record_fail(s, "write_header", ret, -1, -1, NULL); goto done; }
    avio_flush(out->pb);   // in_init 由 write_cb 扫描 moov 写完后翻转
    // 先写 priming 队列，再续泵
    s->cur_stage = "priming-write";
    for (int j = 0; j < q.n && !atomic_load(&s->cancelled); j++) {
        ret = write_packet(s, out, q.v[j].k, q.v[j].i, q.v[j].pkt);
        if (ret < 0) { record_fail(s, "priming-write", ret, q.v[j].k, q.v[j].i, NULL); set_state(s, 2); break; }
    }
    avio_flush(out->pb);
    queue_free(&q);
    if (atomic_load(&s->cancelled) == 2) goto done;
    ret = 0;
    // 分离音视频按时间戳调度（片A P0 分离队列无界）：旧版两路各读一包轮转，
    // 包时长不同（视频40ms/音频20ms）时一路时间戳越跑越前，
    // av_interleaved_write_frame 内部队列整集囤包。现每路各持一包，
    // 永远先写时间戳小的一路，两路时间差有界、交织队列有界。
    {
        s->cur_stage = "pump";
        int eof_pending[2] = { 0, 0 }, flushed[2] = { 0, 0 };
        held[0] = av_packet_alloc();
        held[1] = av_packet_alloc();
        if (!held[0] || !held[1]) { ret = AVERROR(ENOMEM); set_state(s, 2); }
        while (!atomic_load(&s->cancelled)
               && (active[0] || active[1] || have_held[0] || have_held[1])) {
            // 补包：每路持有一包选中流的包为止（未选流丢弃续读）
            for (int k = 0; k < n_in && !atomic_load(&s->cancelled); k++) {
                while (active[k] && !have_held[k] && !atomic_load(&s->cancelled)) {
                    int r = av_read_frame(s->in[k], held[k]);
                    if (r < 0) {
                        active[k] = 0;
                        if (r == AVERROR_EOF) eof_pending[k] = 1;
                        else if (!atomic_load(&s->cancelled)) {
                            // 中途读失败（供字节断/源站断流）：阶段与已产出量带出
                            record_fail(s, "pump-read", r, k, -1, NULL);
                            set_state(s, 2); ret = r;  // 读错误不吞成 EOF
                        }
                        break;
                    }
                    int i = held[k]->stream_index;
                    if (i < 8 && s->stream_map[k][i] >= 0) have_held[k] = 1;
                    else av_packet_unref(held[k]);
                }
                if (!have_held[k] && eof_pending[k] && !flushed[k]) {
                    flushed[k] = 1;
                    int r = flush_bsfs(s, out, k, outpkt, NULL);
                    if (r < 0) { record_fail(s, "pump-flush", r, k, -1, NULL); set_state(s, 2); ret = r; }
                }
            }
            if (atomic_load(&s->cancelled)) break;
            if (!have_held[0] && !have_held[1]) break;
            int pick = 0;
            if (n_in == 2 && have_held[0] && have_held[1]) {
                int64_t t[2];
                for (int k = 0; k < 2; k++) {
                    AVPacket *hp = held[k];
                    int64_t ts = hp->dts != AV_NOPTS_VALUE ? hp->dts : hp->pts;
                    t[k] = ts == AV_NOPTS_VALUE ? INT64_MIN
                        : av_rescale_q(ts, s->in[k]->streams[hp->stream_index]->time_base,
                                       AV_TIME_BASE_Q);
                }
                pick = t[1] < t[0] ? 1 : 0;
            } else if (!have_held[0]) pick = 1;
            int i = held[pick]->stream_index;
            int r = filter_packet(s, out, pick, i, held[pick], outpkt, NULL);
            have_held[pick] = 0;
            if (r < 0) { record_fail(s, "pump-filter", r, pick, i, NULL); set_state(s, 2); ret = r; break; }
        }
    }
    if (atomic_load(&s->cancelled) != 2) av_write_trailer(out);
done:
    queue_free(&q);
    av_packet_free(&held[0]);
    av_packet_free(&held[1]);
    av_packet_free(&pkt);
    av_packet_free(&outpkt);
    for (int k = 0; k < 2; k++)
        for (int i = 0; i < 8; i++) av_bsf_free(&s->bsf[k][i]);
    if (out) {
        if (out->pb) { av_freep(&out->pb->buffer); avio_context_free(&out->pb); }
        avformat_free_context(out);
    }
    {
        int rc;
        if (atomic_load(&s->cancelled) == 2) rc = ret < 0 ? ret : -3;
        else if (atomic_load(&s->cancelled) == 1) rc = -2;
        else rc = ret;
        if (rc < 0 && !s->fail_stage && rc != -2)
            record_fail(s, NULL, rc, -1, -1, NULL);
        format_pump_diag(s, rc, err, err_size);
        return rc;
    }
}

void mr_cancel(MRSession *s) {
    if (s) set_state(s, 1);
}
void mr_close(MRSession *s) {
    if (!s) return;
    for (int k = 0; k < 2; k++) {
        for (int i = 0; i < 8; i++) av_bsf_free(&s->bsf[k][i]);
        if (s->in[k]) {
            AVIOContext *pb = s->in[k]->pb;
            void *pair = pb ? pb->opaque : NULL;
            avformat_close_input(&s->in[k]);   // 先关 demuxer，再收 pb/pair
            if (pb) { av_freep(&pb->buffer); avio_context_free(&pb); }
            free(pair);
        }
    }
    free(s);
}
