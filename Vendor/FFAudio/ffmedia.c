// More of Cinestash Player's FFmpeg wrapper (see ffaudio.c): audio decoding by codec name,
// image subtitles (PGS, VobSub), reading other containers (AVI, MPEG-TS, …) and video decoding
// (software, or VideoToolbox where FFmpeg supports it). Loaded at runtime with dlopen.
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/imgutils.h>
#include <libavutil/log.h>
#include <libavutil/mem.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#endif

#define FFM_EXPORT __attribute__((visibility("default")))

static AVCodecContext *openDecoder(const char *name, const uint8_t *extra, int extraSize) {
    av_log_set_level(AV_LOG_QUIET);
    const AVCodec *codec = avcodec_find_decoder_by_name(name);
    if (!codec) return NULL;
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) return NULL;
    if (extra && extraSize > 0) {
        ctx->extradata = av_mallocz(extraSize + AV_INPUT_BUFFER_PADDING_SIZE);
        if (ctx->extradata) {
            memcpy(ctx->extradata, extra, extraSize);
            ctx->extradata_size = extraSize;
        }
    }
    return ctx;
}

// MARK: - Audio by codec name

typedef struct {
    AVCodecContext *ctx;
    AVPacket *pkt;
    AVFrame *frame;
} FFAC;

/// Opens an audio decoder such as "flac", "opus", "vorbis", "mp3", "pcm_s24le", "aac", "eac3".
/// Sample rate, channels, bits and block align are only needed by formats without a header (PCM).
FFM_EXPORT void *ffa_open_codec(const char *name, const uint8_t *extra, int extraSize,
                                int sampleRate, int channels, int bits, int blockAlign) {
    AVCodecContext *ctx = openDecoder(name, extra, extraSize);
    if (!ctx) return NULL;
    if (sampleRate > 0) ctx->sample_rate = sampleRate;
    if (channels > 0) av_channel_layout_default(&ctx->ch_layout, channels);
    if (bits > 0) ctx->bits_per_coded_sample = bits;
    if (blockAlign > 0) ctx->block_align = blockAlign;
    ctx->request_sample_fmt = AV_SAMPLE_FMT_FLT;
    if (avcodec_open2(ctx, ctx->codec, NULL) < 0) { avcodec_free_context(&ctx); return NULL; }
    FFAC *a = calloc(1, sizeof(FFAC));
    a->ctx = ctx;
    a->pkt = av_packet_alloc();
    a->frame = av_frame_alloc();
    return a;
}

static float sampleValue(const uint8_t *p, enum AVSampleFormat fmt) {
    switch (fmt) {
    case AV_SAMPLE_FMT_U8: return ((int)*p - 128) / 128.0f;
    case AV_SAMPLE_FMT_S16: return *(const int16_t *)p / 32768.0f;
    case AV_SAMPLE_FMT_S32: return (float)(*(const int32_t *)p / 2147483648.0);
    case AV_SAMPLE_FMT_FLT: return *(const float *)p;
    case AV_SAMPLE_FMT_DBL: return (float)*(const double *)p;
    default: return 0;
    }
}

/// Same output as ffa_decode: interleaved float, one layout per call.
FFM_EXPORT int ffa_decode_codec(void *handle, const uint8_t *data, int size, float *out, int cap,
                                int *channels, int *rate, uint64_t *mask) {
    FFAC *a = handle;
    *channels = 0; *rate = 0; *mask = 0;
    if (!a || !data || size <= 0) return 0;
    if (av_new_packet(a->pkt, size) < 0) return 0;
    memcpy(a->pkt->data, data, size);
    int written = 0;
    int r = avcodec_send_packet(a->ctx, a->pkt);
    av_packet_unref(a->pkt);
    if (r < 0 && r != AVERROR(EAGAIN)) return 0;
    while (avcodec_receive_frame(a->ctx, a->frame) == 0) {
        AVFrame *fr = a->frame;
        int ch = fr->ch_layout.nb_channels;
        if (*channels == 0 && ch > 0) {
            *channels = ch;
            *rate = fr->sample_rate;
            *mask = fr->ch_layout.order == AV_CHANNEL_ORDER_NATIVE ? fr->ch_layout.u.mask : 0;
        }
        if (ch <= 0 || ch != *channels || fr->sample_rate != *rate) { av_frame_unref(fr); continue; }
        int n = fr->nb_samples;
        if (written + n > cap) n = cap - written;
        enum AVSampleFormat fmt = fr->format;
        enum AVSampleFormat packed = av_get_packed_sample_fmt(fmt);
        int planar = av_sample_fmt_is_planar(fmt);
        int bps = av_get_bytes_per_sample(fmt);
        float *dst = out + (size_t)written * ch;
        for (int i = 0; i < n; i++)
            for (int c = 0; c < ch; c++) {
                const uint8_t *p = planar ? fr->extended_data[c] + (size_t)i * bps
                                          : fr->extended_data[0] + ((size_t)i * ch + c) * bps;
                *dst++ = sampleValue(p, packed);
            }
        written += n;
        av_frame_unref(fr);
    }
    return written;
}

FFM_EXPORT void ffa_flush_codec(void *handle) { FFAC *a = handle; if (a) avcodec_flush_buffers(a->ctx); }

FFM_EXPORT void ffa_close_codec(void *handle) {
    FFAC *a = handle;
    if (!a) return;
    av_packet_free(&a->pkt);
    av_frame_free(&a->frame);
    avcodec_free_context(&a->ctx);
    free(a);
}

// MARK: - Image subtitles (PGS, VobSub, DVB)

typedef struct { int x, y, w, h; uint8_t *rgba; } FFSRect;

typedef struct {
    AVCodecContext *ctx;
    AVPacket *pkt;
    FFSRect rects[16];
    int count;
} FFS;

/// "pgssub", "dvdsub" or "dvbsub". For VobSub the extradata is the .idx text (palette, size).
FFM_EXPORT void *ffs_open(const char *name, const uint8_t *extra, int extraSize, int width, int height) {
    AVCodecContext *ctx = openDecoder(name, extra, extraSize);
    if (!ctx) return NULL;
    if (width > 0) { ctx->width = width; ctx->height = height; }
    if (avcodec_open2(ctx, ctx->codec, NULL) < 0) { avcodec_free_context(&ctx); return NULL; }
    FFS *s = calloc(1, sizeof(FFS));
    s->ctx = ctx;
    s->pkt = av_packet_alloc();
    return s;
}

static void clearRects(FFS *s) {
    for (int i = 0; i < s->count; i++) av_freep(&s->rects[i].rgba);
    s->count = 0;
}

/// Decodes one subtitle packet. Returns -1 when it doesn't change what's on screen, otherwise
/// the number of pictures now shown (0 = clear the screen). `startMs`/`endMs` are relative to the
/// packet's time; `endMs` is 0 when the picture stays until the next one.
FFM_EXPORT int ffs_decode(void *handle, const uint8_t *data, int size, int64_t ptsMs, uint32_t *startMs, uint32_t *endMs) {
    FFS *s = handle;
    if (!s || !data || size <= 0) return -1;
    if (av_new_packet(s->pkt, size) < 0) return -1;
    memcpy(s->pkt->data, data, size);
    s->pkt->pts = ptsMs;
    AVSubtitle sub;
    int got = 0;
    int r = avcodec_decode_subtitle2(s->ctx, &sub, &got, s->pkt);
    av_packet_unref(s->pkt);
    if (r < 0 || !got) return -1;
    clearRects(s);
    *startMs = sub.start_display_time;
    *endMs = (sub.end_display_time == UINT32_MAX || sub.end_display_time <= sub.start_display_time) ? 0 : sub.end_display_time;
    for (unsigned i = 0; i < sub.num_rects && s->count < 16; i++) {
        AVSubtitleRect *r = sub.rects[i];
        if (r->type != SUBTITLE_BITMAP || r->w <= 0 || r->h <= 0 || !r->data[0] || !r->data[1]) continue;
        const uint32_t *palette = (const uint32_t *)r->data[1];   // ARGB, one per colour index
        uint8_t *rgba = av_malloc((size_t)r->w * r->h * 4);
        if (!rgba) continue;
        for (int y = 0; y < r->h; y++) {
            const uint8_t *line = r->data[0] + (size_t)y * r->linesize[0];
            uint8_t *dst = rgba + (size_t)y * r->w * 4;
            for (int x = 0; x < r->w; x++) {
                uint32_t c = palette[line[x]];
                uint32_t alpha = c >> 24;
                // Premultiplied RGBA for Core Graphics.
                dst[0] = (uint8_t)((((c >> 16) & 0xFF) * alpha + 127) / 255);
                dst[1] = (uint8_t)((((c >> 8) & 0xFF) * alpha + 127) / 255);
                dst[2] = (uint8_t)(((c & 0xFF) * alpha + 127) / 255);
                dst[3] = (uint8_t)alpha;
                dst += 4;
            }
        }
        s->rects[s->count++] = (FFSRect){ r->x, r->y, r->w, r->h, rgba };
    }
    avsubtitle_free(&sub);
    return s->count;
}

/// Picture `i` from the last decode: position and size on the subtitle canvas, premultiplied RGBA.
FFM_EXPORT int ffs_rect(void *handle, int i, int *x, int *y, int *w, int *h, const uint8_t **rgba) {
    FFS *s = handle;
    if (!s || i < 0 || i >= s->count) return 0;
    *x = s->rects[i].x; *y = s->rects[i].y; *w = s->rects[i].w; *h = s->rects[i].h; *rgba = s->rects[i].rgba;
    return 1;
}

/// The canvas the pictures are placed on (PGS: the disc's video size). 0 when unknown.
FFM_EXPORT void ffs_canvas(void *handle, int *w, int *h) {
    FFS *s = handle;
    *w = s ? s->ctx->width : 0;
    *h = s ? s->ctx->height : 0;
}

FFM_EXPORT void ffs_flush(void *handle) { FFS *s = handle; if (s) { avcodec_flush_buffers(s->ctx); clearRects(s); } }

FFM_EXPORT void ffs_close(void *handle) {
    FFS *s = handle;
    if (!s) return;
    clearRects(s);
    av_packet_free(&s->pkt);
    avcodec_free_context(&s->ctx);
    free(s);
}

// MARK: - Containers

typedef int (*ffd_read_fn)(void *opaque, uint8_t *buf, int size);
typedef int64_t (*ffd_seek_fn)(void *opaque, int64_t offset, int whence);

typedef struct {
    AVFormatContext *fmt;
    AVIOContext *io;
    AVPacket *pkt;
    void *opaque;
    ffd_read_fn read;
    ffd_seek_fn seek;
} FFD;

static int ioRead(void *opaque, uint8_t *buf, int size) {
    FFD *d = opaque;
    int n = d->read(d->opaque, buf, size);
    if (n == 0) return AVERROR_EOF;
    return n < 0 ? AVERROR(EIO) : n;
}

static int64_t ioSeek(void *opaque, int64_t offset, int whence) {
    FFD *d = opaque;
    return d->seek(d->opaque, offset, whence);   // AVSEEK_SIZE (0x10000) asks for the size
}

static int64_t toMicro(int64_t t, AVRational tb) {
    return t == AV_NOPTS_VALUE ? INT64_MIN : av_rescale_q(t, tb, (AVRational){ 1, 1000000 });
}

/// Where the file's clock starts (MPEG-TS often starts at 1.4 s or later): times are given from 0.
static int64_t startOffset(FFD *d) {
    return d->fmt->start_time != AV_NOPTS_VALUE && d->fmt->start_time > 0 ? d->fmt->start_time : 0;
}

/// Opens a file through the given read/seek functions and reads its stream list.
FFM_EXPORT void *ffd_open(void *opaque, ffd_read_fn read, ffd_seek_fn seek, char *err, int errSize) {
    av_log_set_level(AV_LOG_QUIET);
    FFD *d = calloc(1, sizeof(FFD));
    d->opaque = opaque; d->read = read; d->seek = seek;
    const int bufferSize = 1 << 18;
    uint8_t *buffer = av_malloc(bufferSize);
    d->io = avio_alloc_context(buffer, bufferSize, 0, d, ioRead, NULL, ioSeek);
    d->fmt = avformat_alloc_context();
    d->fmt->pb = d->io;
    d->fmt->probesize = 20 << 20;
    d->fmt->max_analyze_duration = 10 * AV_TIME_BASE;
    int r = avformat_open_input(&d->fmt, NULL, NULL, NULL);
    if (r >= 0) r = avformat_find_stream_info(d->fmt, NULL);
    if (r < 0) {
        if (err && errSize > 0) av_strerror(r, err, errSize);
        if (d->fmt) avformat_close_input(&d->fmt);
        if (d->io) { av_freep(&d->io->buffer); avio_context_free(&d->io); }
        free(d);
        return NULL;
    }
    d->pkt = av_packet_alloc();
    return d;
}

FFM_EXPORT const char *ffd_format(void *handle) { FFD *d = handle; return d ? d->fmt->iformat->name : ""; }
FFM_EXPORT int ffd_streams(void *handle) { FFD *d = handle; return d ? (int)d->fmt->nb_streams : 0; }
FFM_EXPORT int64_t ffd_duration(void *handle) {
    FFD *d = handle;
    return d && d->fmt->duration != AV_NOPTS_VALUE ? d->fmt->duration : 0;   // microseconds
}

/// Describes stream `i`. kind: 0 video, 1 audio, 2 subtitle, -1 other.
FFM_EXPORT int ffd_stream(void *handle, int i, int *kind, char *codec, int codecSize, char *lang, int langSize,
                          int *width, int *height, int *rate, int *channels, int *bits, int *blockAlign,
                          const uint8_t **extra, int *extraSize, int *isDefault,
                          int *primaries, int *transfer, int *matrix, int64_t *frameUs) {
    FFD *d = handle;
    if (!d || i < 0 || i >= (int)d->fmt->nb_streams) return 0;
    AVStream *st = d->fmt->streams[i];
    AVCodecParameters *p = st->codecpar;
    *kind = p->codec_type == AVMEDIA_TYPE_VIDEO ? 0 : p->codec_type == AVMEDIA_TYPE_AUDIO ? 1
          : p->codec_type == AVMEDIA_TYPE_SUBTITLE ? 2 : -1;
    if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) *kind = -1;
    snprintf(codec, codecSize, "%s", avcodec_get_name(p->codec_id));
    AVDictionaryEntry *language = av_dict_get(st->metadata, "language", NULL, 0);
    snprintf(lang, langSize, "%s", language ? language->value : "und");
    *width = p->width; *height = p->height;
    *rate = p->sample_rate; *channels = p->ch_layout.nb_channels;
    *bits = p->bits_per_coded_sample; *blockAlign = p->block_align;
    *extra = p->extradata; *extraSize = p->extradata_size;
    *isDefault = (st->disposition & AV_DISPOSITION_DEFAULT) != 0;
    *primaries = p->color_primaries; *transfer = p->color_trc; *matrix = p->color_space;
    AVRational fr = st->avg_frame_rate.num > 0 ? st->avg_frame_rate : st->r_frame_rate;
    *frameUs = fr.num > 0 ? av_rescale(1000000, fr.den, fr.num) : 0;
    return 1;
}

/// Reads the next packet. Returns 0, 1 at the end, or a negative error. `data` stays valid until
/// the next call. Times are in microseconds (INT64_MIN when unknown).
FFM_EXPORT int ffd_read(void *handle, int *stream, int64_t *ptsUs, int64_t *dtsUs, int64_t *durUs, int *key,
                        const uint8_t **data, int *size) {
    FFD *d = handle;
    if (!d) return -1;
    av_packet_unref(d->pkt);
    int r = av_read_frame(d->fmt, d->pkt);
    if (r == AVERROR_EOF) return 1;
    if (r < 0) return r;
    AVRational tb = d->fmt->streams[d->pkt->stream_index]->time_base;
    *stream = d->pkt->stream_index;
    int64_t offset = startOffset(d);
    *ptsUs = toMicro(d->pkt->pts, tb);
    *dtsUs = toMicro(d->pkt->dts, tb);
    if (*ptsUs != INT64_MIN) *ptsUs -= offset;
    if (*dtsUs != INT64_MIN) *dtsUs -= offset;
    *durUs = d->pkt->duration > 0 ? toMicro(d->pkt->duration, tb) : 0;
    *key = (d->pkt->flags & AV_PKT_FLAG_KEY) != 0;
    *data = d->pkt->data;
    *size = d->pkt->size;
    return 0;
}

/// Jumps to the keyframe at or before `us` (microseconds).
FFM_EXPORT int ffd_seek(void *handle, int64_t us) {
    FFD *d = handle;
    if (!d) return -1;
    us += startOffset(d);
    int r = avformat_seek_file(d->fmt, -1, INT64_MIN, us, us, 0);
    if (r < 0) r = av_seek_frame(d->fmt, -1, us, AVSEEK_FLAG_BACKWARD);
    return r < 0 ? r : 0;
}

FFM_EXPORT void ffd_close(void *handle) {
    FFD *d = handle;
    if (!d) return;
    av_packet_free(&d->pkt);
    avformat_close_input(&d->fmt);
    if (d->io) { av_freep(&d->io->buffer); avio_context_free(&d->io); }
    free(d);
}

// MARK: - Video

typedef struct {
    AVCodecContext *ctx;
    AVPacket *pkt;
    AVFrame *frame;
    AVFrame *held;        // the frame handed out by ffv_frame, until ffv_copy
    struct SwsContext *sws;
    int hardware;
} FFV;

#ifdef __APPLE__
static enum AVPixelFormat pickFormat(AVCodecContext *ctx, const enum AVPixelFormat *formats) {
    for (const enum AVPixelFormat *f = formats; *f != AV_PIX_FMT_NONE; f++)
        if (*f == AV_PIX_FMT_VIDEOTOOLBOX) return *f;
    return formats[0];
}
#endif

/// Opens a video decoder ("mpeg2video", "vc1", "wmv3", "vp9", "mpeg4", "h264", "hevc"…).
/// With `hardware` set, VideoToolbox is used where FFmpeg supports it for this codec.
FFM_EXPORT void *ffv_open(const char *name, const uint8_t *extra, int extraSize, int width, int height,
                          const char *fourCC, int hardware) {
    AVCodecContext *ctx = openDecoder(name, extra, extraSize);
    if (!ctx) return NULL;
    ctx->width = width; ctx->height = height;
    if (fourCC && strlen(fourCC) == 4) ctx->codec_tag = MKTAG(fourCC[0], fourCC[1], fourCC[2], fourCC[3]);
    ctx->thread_count = 0;   // one per core
    int hw = 0;
#ifdef __APPLE__
    if (hardware) {
        AVBufferRef *device = NULL;
        if (av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0) {
            ctx->hw_device_ctx = device;
            ctx->get_format = pickFormat;
            hw = 1;
        }
    }
#endif
    if (avcodec_open2(ctx, ctx->codec, NULL) < 0) { avcodec_free_context(&ctx); return NULL; }
    FFV *v = calloc(1, sizeof(FFV));
    v->ctx = ctx;
    v->pkt = av_packet_alloc();
    v->frame = av_frame_alloc();
    v->held = av_frame_alloc();
    v->hardware = hw;
    return v;
}

/// Sends a compressed frame. Times in microseconds (INT64_MIN when unknown). Returns 0 or an error;
/// AVERROR(EAGAIN) means take out decoded frames first and send it again.
FFM_EXPORT int ffv_send(void *handle, const uint8_t *data, int size, int64_t ptsUs, int64_t dtsUs, int key) {
    FFV *v = handle;
    if (!v) return -1;
    if (data && size > 0) {
        if (av_new_packet(v->pkt, size) < 0) return -1;
        memcpy(v->pkt->data, data, size);
    }
    v->pkt->pts = ptsUs == INT64_MIN ? AV_NOPTS_VALUE : ptsUs;
    v->pkt->dts = dtsUs == INT64_MIN ? AV_NOPTS_VALUE : dtsUs;
    v->pkt->time_base = (AVRational){ 1, 1000000 };
    if (key) v->pkt->flags |= AV_PKT_FLAG_KEY;
    v->ctx->pkt_timebase = (AVRational){ 1, 1000000 };
    int r = avcodec_send_packet(v->ctx, (data && size > 0) ? v->pkt : NULL);
    av_packet_unref(v->pkt);
    return r == AVERROR(EAGAIN) ? r : (r < 0 && r != AVERROR_EOF ? r : 0);
}

/// Takes out the next decoded picture, if any (returns 1). A VideoToolbox picture comes back in
/// `pixelBuffer` (retained: the caller releases it). Otherwise call ffv_copy to get the pixels as
/// NV12 (8-bit) or P010 (`tenBit`).
FFM_EXPORT int ffv_frame(void *handle, int64_t *ptsUs, int *width, int *height, int *tenBit, void **pixelBuffer,
                         int *primaries, int *transfer, int *matrix, int *fullRange) {
    FFV *v = handle;
    *pixelBuffer = NULL;
    if (!v) return 0;
    av_frame_unref(v->held);
    if (avcodec_receive_frame(v->ctx, v->frame) != 0) return 0;
    av_frame_move_ref(v->held, v->frame);
    AVFrame *f = v->held;
    int64_t t = f->best_effort_timestamp != AV_NOPTS_VALUE ? f->best_effort_timestamp : f->pts;
    *ptsUs = t == AV_NOPTS_VALUE ? INT64_MIN : t;
    *width = f->width; *height = f->height;
    *primaries = f->color_primaries; *transfer = f->color_trc; *matrix = f->colorspace;
    *fullRange = f->color_range == AVCOL_RANGE_JPEG;
#ifdef __APPLE__
    if (f->format == AV_PIX_FMT_VIDEOTOOLBOX && f->data[3]) {
        *pixelBuffer = (void *)CFRetain((CFTypeRef)f->data[3]);
        *tenBit = 0;
        av_frame_unref(v->held);
        return 1;
    }
#endif
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(f->format);
    *tenBit = desc && desc->comp[0].depth > 8;
    return 1;
}

/// Writes the held software picture into NV12 / P010 planes (e.g. a locked CVPixelBuffer).
FFM_EXPORT int ffv_copy(void *handle, uint8_t *y, int yStride, uint8_t *uv, int uvStride, int tenBit) {
    FFV *v = handle;
    if (!v || !v->held->data[0]) return -1;
    AVFrame *f = v->held;
    enum AVPixelFormat target = tenBit ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12;
    v->sws = sws_getCachedContext(v->sws, f->width, f->height, f->format, f->width, f->height, target,
                                  SWS_BILINEAR, NULL, NULL, NULL);
    if (!v->sws) return -1;
    uint8_t *dst[4] = { y, uv, NULL, NULL };
    int strides[4] = { yStride, uvStride, 0, 0 };
    sws_scale(v->sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, dst, strides);
    av_frame_unref(v->held);
    return 0;
}

/// Cuts the decoding work when it can't keep up. 0: everything. 1: leave out frames no other frame
/// needs. 2: also skip the smoothing filter (a little blockier, much faster).
FFM_EXPORT void ffv_effort(void *handle, int level) {
    FFV *v = handle;
    if (!v) return;
    v->ctx->skip_frame = level >= 1 ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
    v->ctx->skip_loop_filter = level >= 2 ? AVDISCARD_ALL : level >= 1 ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
}

FFM_EXPORT int ffv_is_hardware(void *handle) { FFV *v = handle; return v ? v->hardware : 0; }

FFM_EXPORT void ffv_flush(void *handle) {
    FFV *v = handle;
    if (!v) return;
    av_frame_unref(v->held);
    avcodec_flush_buffers(v->ctx);
}

FFM_EXPORT void ffv_close(void *handle) {
    FFV *v = handle;
    if (!v) return;
    av_packet_free(&v->pkt);
    av_frame_free(&v->frame);
    av_frame_free(&v->held);
    sws_freeContext(v->sws);
    avcodec_free_context(&v->ctx);
    free(v);
}
