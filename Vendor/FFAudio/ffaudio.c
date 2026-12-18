// A small wrapper around FFmpeg's TrueHD/MLP and DTS decoders for Cinestash Player.
// Built into FFAudio.framework by scripts/build-ffaudio.sh and loaded at runtime with dlopen,
// so the app has no link-time dependency on it. Output is interleaved 32-bit float PCM.
#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/log.h>
#include <libavutil/mem.h>
#include <libavutil/samplefmt.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define FFA_EXPORT __attribute__((visibility("default")))

typedef struct {
    AVCodecContext *ctx;
    AVCodecParserContext *parser;
    enum AVCodecID id;
    AVPacket *pkt;
    AVFrame *frame;
    uint8_t *buf;      // input copy with the padding FFmpeg expects
    int bufSize;
} FFA;

typedef struct {
    float *out;
    int cap;
    int written;
    int channels;
    int rate;
    uint64_t mask;
} Sink;

FFA_EXPORT int ffa_version(void) { return 1; }

FFA_EXPORT void *ffa_open(int kind, const uint8_t *extra, int extraSize) {
    av_log_set_level(AV_LOG_QUIET);
    enum AVCodecID id = kind == 1 ? AV_CODEC_ID_TRUEHD : kind == 2 ? AV_CODEC_ID_DTS : AV_CODEC_ID_MLP;
    const AVCodec *codec = avcodec_find_decoder(id);
    if (!codec) return NULL;
    FFA *f = calloc(1, sizeof(FFA));
    if (!f) return NULL;
    f->id = id;
    f->ctx = avcodec_alloc_context3(codec);
    if (!f->ctx) { free(f); return NULL; }
    if (extra && extraSize > 0) {
        f->ctx->extradata = av_mallocz(extraSize + AV_INPUT_BUFFER_PADDING_SIZE);
        if (f->ctx->extradata) {
            memcpy(f->ctx->extradata, extra, extraSize);
            f->ctx->extradata_size = extraSize;
        }
    }
    if (avcodec_open2(f->ctx, codec, NULL) < 0) {
        avcodec_free_context(&f->ctx);
        free(f);
        return NULL;
    }
    f->parser = av_parser_init(id);
    f->pkt = av_packet_alloc();
    f->frame = av_frame_alloc();
    return f;
}

static float sampleAt(const uint8_t *p, enum AVSampleFormat fmt) {
    switch (fmt) {
    case AV_SAMPLE_FMT_U8: return ((int)*p - 128) / 128.0f;
    case AV_SAMPLE_FMT_S16: return *(const int16_t *)p / 32768.0f;
    case AV_SAMPLE_FMT_S32: return (float)(*(const int32_t *)p / 2147483648.0);
    case AV_SAMPLE_FMT_FLT: return *(const float *)p;
    case AV_SAMPLE_FMT_DBL: return (float)*(const double *)p;
    default: return 0;
    }
}

static void drain(FFA *f, Sink *s) {
    while (avcodec_receive_frame(f->ctx, f->frame) == 0) {
        AVFrame *fr = f->frame;
        int ch = fr->ch_layout.nb_channels;
        uint64_t mask = fr->ch_layout.order == AV_CHANNEL_ORDER_NATIVE ? fr->ch_layout.u.mask : 0;
        if (s->channels == 0 && ch > 0) {
            s->channels = ch;
            s->rate = fr->sample_rate;
            s->mask = mask;
        }
        // One format per call: a change shows up on the next call.
        if (ch <= 0 || ch != s->channels || fr->sample_rate != s->rate) { av_frame_unref(fr); continue; }
        int n = fr->nb_samples;
        if (s->written + n > s->cap) n = s->cap - s->written;
        enum AVSampleFormat fmt = fr->format;
        enum AVSampleFormat packed = av_get_packed_sample_fmt(fmt);
        int planar = av_sample_fmt_is_planar(fmt);
        int bps = av_get_bytes_per_sample(fmt);
        float *dst = s->out + (size_t)s->written * ch;
        for (int i = 0; i < n; i++) {
            for (int c = 0; c < ch; c++) {
                const uint8_t *p = planar ? fr->extended_data[c] + (size_t)i * bps
                                          : fr->extended_data[0] + ((size_t)i * ch + c) * bps;
                *dst++ = sampleAt(p, packed);
            }
        }
        s->written += n;
        av_frame_unref(fr);
    }
}

static void sendPacket(FFA *f, const uint8_t *data, int size, Sink *s) {
    f->pkt->data = (uint8_t *)data;
    f->pkt->size = size;
    int r = avcodec_send_packet(f->ctx, f->pkt);
    if (r == AVERROR(EAGAIN)) {
        drain(f, s);
        avcodec_send_packet(f->ctx, f->pkt);
    }
    drain(f, s);
    f->pkt->data = NULL;
    f->pkt->size = 0;
}

/// Decodes one or more frames of the stream. Writes up to `cap` interleaved float sample
/// frames to `out` and returns how many; `channels`, `rate` and `mask` (WAVE channel bits,
/// 0 if unknown) describe them. Returns 0 while the decoder waits for a sync point.
FFA_EXPORT int ffa_decode(void *handle, const uint8_t *data, int size, float *out, int cap,
                          int *channels, int *rate, uint64_t *mask) {
    FFA *f = handle;
    Sink s = { out, cap, 0, 0, 0, 0 };
    if (!f || !data || size <= 0) return 0;
    if (f->bufSize < size + AV_INPUT_BUFFER_PADDING_SIZE) {
        av_free(f->buf);
        f->bufSize = size + AV_INPUT_BUFFER_PADDING_SIZE;
        f->buf = av_malloc(f->bufSize);
        if (!f->buf) { f->bufSize = 0; return 0; }
    }
    memcpy(f->buf, data, size);
    memset(f->buf + size, 0, AV_INPUT_BUFFER_PADDING_SIZE);
    const uint8_t *p = f->buf;
    int left = size;
    if (f->parser) {
        int idle = 0;
        while (left > 0) {
            uint8_t *packet = NULL;
            int packetSize = 0;
            int used = av_parser_parse2(f->parser, f->ctx, &packet, &packetSize, p, left,
                                        AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
            if (used < 0) break;
            p += used;
            left -= used;
            if (packetSize > 0) sendPacket(f, packet, packetSize, &s);
            // The parser returns 0 once when it first locks on to a sync word; only give up
            // if it keeps making no progress.
            if (used == 0 && packetSize == 0) {
                if (++idle > 4) break;
            } else {
                idle = 0;
            }
        }
    } else {
        sendPacket(f, p, left, &s);
    }
    *channels = s.channels;
    *rate = s.rate;
    *mask = s.mask;
    return s.written;
}

/// Forgets buffered data, e.g. after a seek.
FFA_EXPORT void ffa_flush(void *handle) {
    FFA *f = handle;
    if (!f) return;
    avcodec_flush_buffers(f->ctx);
    if (f->parser) {
        av_parser_close(f->parser);
        f->parser = av_parser_init(f->id);
    }
}

FFA_EXPORT void ffa_close(void *handle) {
    FFA *f = handle;
    if (!f) return;
    if (f->parser) av_parser_close(f->parser);
    av_packet_free(&f->pkt);
    av_frame_free(&f->frame);
    avcodec_free_context(&f->ctx);
    av_free(f->buf);
    free(f);
}
